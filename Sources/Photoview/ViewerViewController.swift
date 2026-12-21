import AppKit
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

final class ViewerViewController: NSViewController, GalleryHost {

    let gallery = ThumbnailGalleryCoordinator()

    private let session = FolderSessionController()
    var folder: FolderModel { session.folder }
    let loader = ImageLoader.shared

    let imageView = ZoomableImageView()
    private let viewerLUT = ViewerLUTCoordinator()
    private var lutSourceURL: URL?
    private var lutSourceRevision = UUID()
    let filmstrip = FilmstripView()
    private let hudView = ViewerMessageHUD()
    private var lutHUDObservation: NSKeyValueObservation?
    /// 拉直 / 旋转没保存时底部那一条
    let rotationBar = RotationBar()
    /// 正在拉直时记着进来之前的角度（取消时回到它）；nil = 没在拉直
    private var rotationPromptOpen = false
    /// 设置里定了「覆盖原图」或「另存一份」时，转完停一下就自动保存（连按 R 只存最后一次）
    private var rotationAutoSave: DispatchWorkItem?
    /// 自动保存失败过的文件：不再自动重试，改回显示「旋转还没保存」让人手动处理
    private var rotationAutoSaveFailed: URL?
    /// 刚覆盖保存、还在重新载入的文件：视图里的旋转状态要等载入完才清掉，这期间别再存一次
    private var rotationJustSaved: URL?
    private var savedRotationStamp: FolderWatcher.Stamp?
    /// 正在后台写盘的保存对应的照片；非 nil 时翻页要等它写完，也不开始新的编辑
    private var savingURL: URL?
    /// 加边框中（见 Border.swift）
    var border: BorderSession?
    /// 摄影质检层：直方图 / 过曝死黑 / 焦点峰值 / 对焦框（见 ViewerInspect.swift）
    let inspect = ViewerInspectState()
    /// 保存写盘期间用户想翻页：等写完再翻（只留最后一个想做的）
    private var afterSave: (() -> Void)?
    /// 提示里的一个操作按钮（比如导出后的「在 Finder 中显示」），只在 flash 带了操作时显示
    private let hudActionButton = NSButton()
    private var hudAction: (() -> Void)?
    private var hudNameLabel: NSTextField { hudView.message }
    private let hudDimsLabel = NSTextField(labelWithString: "")
    private let hudExifLabel1 = NSTextField(labelWithString: "")
    private let hudExifLabel2 = NSTextField(labelWithString: "")
    let exifPanel = InfoPanelView()
    private var exifClearPending = false
    /// The pending full-panel read. Only the request for the current URL may fill the panel.
    private let exifRequest = InfoRequestSlot()
    var loadPanelInfo = ExifReader.loadPanelInfo
    /// 后缀与真实格式不符时的轻提示胶囊（如 .jpg 实际为 PNG）
    let mismatchBanner = FormatMismatchBannerView()
    private(set) var currentMismatch: FormatMismatch.Info?
    private var dismissedMismatchURLs = Set<URL>()
    private(set) var mismatchSheet: FormatMismatchWindowController?
    var repairWriting: Bool { mismatchSheet?.running == true }
    private var mismatchScan: UUID?
    #if DEBUG
    var beforeMismatchScan: (() -> Void)?
    #endif
    private let mismatchQueue = DispatchQueue(label: "com.xmasdong.photoview.mismatch", qos: .utility)
    let emptyState = NSStackView()
    let emptyHint = NSTextField(labelWithString: "")
    private let toolbarView = ViewerActionBar()
    /// 右上角：照片信息、置顶、分享（和「照片」「预览」一样：信息按钮和它打开的面板在同一个角，分享在最右），
    /// 跟工具条一起出现和淡出
    private lazy var cornerBar = ViewerCornerBar(target: self)
    var helpContext: ContextHelp {
        if compareView != nil { return .compare }
        #if !FLIPIC_PRO
        if beforeAfterComparison.isActive { return .beforeAfter }
        #endif
        if let cleanup {
            // Cleanup disables the corresponding menu items, but the canvas still
            // handles plain navigation and display keys. Mark and rating writes are blocked.
            let browsing: [ShortcutAction] = folder.current == nil ? [] : [.prev, .next, .filmstrip, .info]
            var lines = ContextHelp.keys(browsing.filter { Shortcuts.combo(for: $0)?.isMenuCombo == false } + [.cleanup])
            if cleanup.canUndo && !(view.window?.firstResponder is NSText) { lines.append("⌘Z   " + L10n.t("menu.undo", "撤销")) }
            return .commands(lines)
        }
        if isStraightening { return .crop }
        if slideshowActive { return .slideshow(library: false) }
        if showingFolderSearch, view.window?.firstResponder is NSTextView { return .search }
        if currentIsVideo { return .video(library: false) }
        if folder.current == nil { return .empty }
        var actions: [ShortcutAction] = [.mark]
        if liveMovie != nil { actions.append(.playLive) }
        if canZoomToEye { actions.append(.zoomEye) }
        if folder.count >= 2 { actions.append(.compare) }
        #if !FLIPIC_PRO
        if canOpenBeforeAfterComparison { actions.append(.beforeAfter) }
        #endif
        let multiple = filmstrip.collectionView.selectionIndexPaths.count >= 2
        if multiple { actions.append(.edit) }
        if exportCommands(targetCount: exportableTargetCount()).isEnabled(.export) { actions.append(.exportAs) }
        return .browse(actions, multiple: multiple, canRate: !isProcessing)
    }
    private var infoPanelObservation: NSKeyValueObservation?
    /// 左上角文件名，紧挨窗口的红黄绿按钮，和工具条一起出现和淡出；
    /// 衬一块和右上角同样的半透明底，亮色照片上也看得清
    private let fileNameBar = ViewerFilenameHUD()
    private let positionBar = ViewerFilenameHUD()
    private lazy var positionTextWidth = positionBar.label.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
    private let titleGroup = NSStackView()
    private var folderSearchOpen: Bool { photoSearchController?.isMounted == true }
    private var showingFolderSearch: Bool { folderSearchOpen && peekSaved == nil && mainViewerActive && cleanup == nil }
    /// 实况照片：文件名下面的「实况」标签，鼠标移上去在照片上播放同名的 .MOV
    private let liveBadge = LiveBadge()
    private var liveMovie: URL?
    private var liveShare: LiveShare?
    private var liveView: PHLivePhotoView?
    private var pendingPairZoom: ZoomableImageView.ViewState?
    #if FLIPIC_PRO
    /// 翻页时要照搬到下一张的放大倍数和位置（Pro）
    var pendingPageZoom: ZoomableImageView.ViewState?
    /// 按内容查找的搜索框和这个文件夹的索引（Pro）
    var contentSearch: ContentSearchUI?
    /// 按文件名清单挑图的弹出层（Pro）
    var activeNameMatchSheet: NameMatchSheet?
    /// 胶片滤镜：显示这一环、面板、徽标、工具条按钮（Pro）
    lazy var filmDisplay = FilmDisplay(viewer: self)
    let filmUI = FilmUIRefs()
    /// 贴合预览（空格）中，包括刚进入还没返回的那一刻
    var isPeekingNow: Bool { peekSaved != nil }
    /// 左上角独立「工作台」跳转胶囊：放在红绿灯与文件名之间，与右上角当前图操作区隔开
    private let workbenchBar = NSVisualEffectView()
    private var workbenchLeading: NSLayoutConstraint?
    private var fileNameAfterWorkbench: NSLayoutConstraint?
    #endif
    private var fileNameLeading: NSLayoutConstraint!
    private var titleBeforeCorner: NSLayoutConstraint!
    private var liveBadgeLeading: NSLayoutConstraint!
    private var liveBadgeTop: NSLayoutConstraint!
    private var liveBadgeBelowSearch: NSLayoutConstraint!
    private var floatingInfoTop: NSLayoutConstraint!
    private var dockedInfoTop: NSLayoutConstraint!
    private var topLeftCenterY: [NSLayoutConstraint] = []
    private var slideshowButton: NSButton?
    /// 「磨砂玻璃」背景：系统材质，透出窗口后面的内容再模糊
    private let glassView = NSVisualEffectView()
    /// 叠在磨砂上的细颗粒，看起来才像毛玻璃；全屏时没东西可透，全靠它出质感
    private let grainView = NSView()
    private let glassDim = NSView()

    /// 128 点见方的随机颗粒，按屏幕像素生成（Retina 下不发糊），平铺使用
    private static let grainColor: CGColor = {
        let px = 256
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 2, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .calibratedWhite, bytesPerRow: px * 2, bitsPerPixel: 16),
              let data = rep.bitmapData else { return NSColor.clear.cgColor }
        var rng = SystemRandomNumberGenerator()
        for i in 0..<(px * px) {
            // 一半偏亮一半偏暗，透明度各不相同；预乘 alpha
            let a = UInt8.random(in: 0...40, using: &rng)
            let light = Bool.random(using: &rng)
            data[i * 2] = light ? a : 0
            data[i * 2 + 1] = a
        }
        rep.size = NSSize(width: 128, height: 128)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return NSColor(patternImage: image).cgColor
    }()
    private var pagingControls: ViewerPagingControls!
    private var prevArrowContainer: NSView { pagingControls.previous.container }
    private var nextArrowContainer: NSView { pagingControls.next.container }
    var filmstripHeight: NSLayoutConstraint!
    /// 平时图片停在缩略图栏上方；幻灯片放映时图片铺到底，缩略图栏浮在上面，跟着控件一起自动隐藏
    private var imageAboveFilmstrip: NSLayoutConstraint!
    private var imageToBottom: NSLayoutConstraint!
    private var imageTrailing: NSLayoutConstraint!
    private let infoLayout = ViewerInfoPanelCoordinator()
    var infoDocked: Bool { infoLayout.isDocked }
    /// 测试用
    var nextArrowContainerForTest: NSView { nextArrowContainer }
    var toolbarForTest: NSView { toolbarView }
    #if DEBUG
    /// Read-only state and narrow entry points for the real-window self-tests and screenshot modes
    /// in `ViewerViewController+Diagnostics.swift`. The controller's own state stays private.
    var diagnostics: ViewerDiagnostics { ViewerDiagnostics(self) }
    #endif
    /// 从访达打开的这张格式不是默认用 Flipic 打开时，照片区底部那条提示（见 DefaultPrompt.swift）
    var defaultPromptBar: NSView?
    var defaultPromptType: UTType?
    /// 等着出现的格式：贴合预览、放映、全屏时先不出，回到普通窗口再出
    var defaultPromptPending: UTType?
    var defaultPromptWork: DispatchWorkItem?
    /// 提示条放在底部工具条上方，工具条出来时不重叠
    var bottomToolbarClearance: CGFloat { 8 + max(toolbarView.fittingSize.height, 44) + 8 }
    var isPeekingWindow: Bool { peekSaved != nil }
    /// 提示条出现 / 收起后，星级按它重新摆
    func relayoutRatingBadge() {
        if !ratingBadge.isHidden { ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown) }
    }
    /// 工具条出来时星级让到它上方；提示条也在那里时再让出提示条的高度
    private var defaultPromptLift: CGFloat {
        if let b = defaultPromptBar, !b.isHidden {
            return (b.frame.height > 0 ? b.frame.height : b.fittingSize.height) + 8
        }
        return 0
    }
    private var generation = 0
    private let slideshow = ViewerPeekSlideshowCoordinator()
    var isProcessing = false {
        didSet { if oldValue != isProcessing { refreshExportControl() } }
    }
    private var batchRenameRunning = false
    private var flashItem: DispatchWorkItem?
    private var isFlashing = false
    private var singleExport: SinglePhotoExportPanel? {
        didSet { refreshExportControl() }
    }
    private var isConfirmingBatchExport = false {
        didSet { refreshExportControl() }
    }
    var exportAccessory: ExportAccessory? { singleExport?.accessory }
    var exportEstimateLabel: NSTextField? { exportAccessory?.estimateLabel }
    var exportSavePanel: NSSavePanel? { singleExport?.panel }

    private var warmup: BlockOperation?
    /// 当前文件夹是否位于外接慢速存储（机械硬盘 / 存储卡 / 网络卷）：切单通道顺序读、延迟后台预热
    private var currentFolderSlow = false
    /// 慢速盘打开文件夹时，等首图清晰上屏再启动缩略图预热和拍摄时间扫描，不抢 USB 带宽
    private var pendingSlowBackground: DispatchWorkItem?
    var prefetchedURLs = Set<URL>()
    var lastNavDirection = 1
    private var fullRequested = false
    private var fullResolutionOperation: Operation?
    private var pendingFolderOpen: DispatchWorkItem?
    private var pendingFolderSelection: Set<URL>?
    private(set) var folderGeneration = 0 {
        didSet {
            if mismatchScan != nil { mismatchScan = nil; isProcessing = false }
            resetSelectionReview()
            session.resetScans()
            warmup?.cancel()
            warmup = nil
            pendingSlowBackground?.cancel()
            pendingSlowBackground = nil
            fullResolutionOperation?.cancel()
            fullResolutionOperation = nil
        }
    }
    private var photoSearchController: EpiczPhotoSearchController?
    private var photoSearchGeneration = 0
    private var photoSearchSelection: (current: URL?, picked: [URL], count: Int)?
    private var deferredPhotoSearchResults: [URL]?
    private static let photosOverwritten = Notification.Name("FlipicPhotosOverwritten")
    private var watchedDirectory: RawFileSafety.FileIdentity?
    private var watchedMount: FolderMount?
    private(set) var volumeOffline = false
    private var recoveryGeneration = 0
    private var offlineOverlay: NSView?

    @objc private func volumeLost(_ note: Notification) {
        guard let root = note.object as? URL, let mount = watchedMount else { return }
        let uuid = note.userInfo?["volumeUUID"] as? String
        guard root.standardizedFileURL.path == mount.root.path || (uuid != nil && uuid == mount.directory.volumeUUID) else { return }
        recoveryGeneration &+= 1
        guard !volumeOffline else { return }
        volumeOffline = true
        folderGeneration &+= 1
        generation &+= 1
        session.cancelRendering()
        session.resetScans()
        folderWatcher.stop()
        pendingSlowBackground?.cancel()
        rotationAutoSave?.cancel()
        recoveryScan?.cancel()
        warmup?.cancel()
        liveTextWork?.cancel()
        exifRequest.invalidate()
        gallery.invalidate()
        closeCleanupForTransition()
        stopSlideshow()
        video.clear(notify: false)
        let shield = OfflineFolderView(frame: view.bounds)
        shield.autoresizingMask = [.width, .height]
        view.addSubview(shield)
        view.window?.makeFirstResponder(shield)
        offlineOverlay = shield
    }

    @objc private func volumeFound(_ note: Notification) {
        guard volumeOffline, let root = note.object as? URL, let mount = watchedMount else { return }
        let revision = recoveryGeneration
        let current = folder.current?.url.lastPathComponent
        let selected = Set(stripPicked.map(\.lastPathComponent))
        let index = folder.index
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let directory = mount.resolve(on: root) else { return }
            let candidate = FolderModel(photoSearchIndex: .shared)
            let picks = Set(selected.map { directory.appendingPathComponent($0) })
            guard candidate.open(url: directory, preferring: picks), !candidate.listingFailed,
                  let info = Volumes.cachedInfo(for: directory), mount.resolve(on: root) != nil else {
                candidate.closePhotoSearchIndexSource()
                return
            }
            let target = current.flatMap { candidate.index(of: directory.appendingPathComponent($0)) }
            candidate.jump(to: target ?? min(index, candidate.items.count - 1))
            DispatchQueue.main.async {
                guard let self, self.volumeOffline, self.recoveryGeneration == revision,
                      Volumes.current(info.mountCacheID), !self.repairWriting else {
                    candidate.closePhotoSearchIndexSource()
                    return
                }
                guard let url = candidate.current?.url else { return }
                self.open(url: url, preferring: picks, prepared: candidate)
                let selection = picks.compactMap { candidate.index(of: $0) }
                if selection.count > 1 { self.selectFilmstripItems(selection) }
            }
        }
    }

    private func resetMount() {
        recoveryGeneration &+= 1
        watchedMount = nil
        volumeOffline = false
        offlineOverlay?.removeFromSuperview()
        offlineOverlay = nil
    }
    private var recoveryScan: DispatchWorkItem?
    private var lastRecovery: UUID?

    @objc private func trashRestored(_ note: Notification) {
        guard let recovery = note.object as? Trash.Recovery, lastRecovery != recovery.id,
              recovery.affects(watchedDirectory) else { return }
        lastRecovery = recovery.id
        scheduleRecoveryScan()
    }

    private func scheduleRecoveryScan() {
        guard recoveryScan == nil else { return }
        let generation = folderGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryScan = nil
            guard generation == self.folderGeneration, let url = self.folder.folderURL,
                  let identity = RawFileSafety.FileIdentity(at: url, directory: true),
                  self.watchedDirectory?.isSameFile(as: identity) == true else { return }
            if Trash.busy || self.repairWriting || self.cleanup?.checking == true || self.cleanup?.mutation.isBusy == true {
                self.scheduleRecoveryScan()
            } else { self.requestFolderScan() }
        }
        recoveryScan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    /// 别的软件（Photoshop 等）存了文件夹里的照片，自动换成新的
    private lazy var folderWatcher = FolderWatcher { [weak self] paths in
        if self?.recoveryScan != nil || Trash.busy { self?.scheduleRecoveryScan(); return }
        // Companion-only edits can leave every displayed photo's stamp unchanged.
        if paths?.contains(where: { ["xmp", "mov"].contains(($0 as NSString).pathExtension.lowercased()) }) != false {
            self?.cleanup?.invalidate()
        }
        self?.requestFolderScan(eventPaths: paths)
    }
    /// 翻到视频时的播放器和底部控制条
    private(set) lazy var video = VideoPlayback(imageView: imageView)
    var currentIsVideo: Bool { folder.current.map { Video.isVideo($0.url) } ?? false }
    /// 打开的是文件夹且用户还没翻页：拍摄时间读完重排后回到新的第一张
    private var showFirstAfterResort = false
    /// 按住空格预览：进入前的窗口与界面状态，退出时原样恢复；非 nil 即正在预览
    private var peekSaved: (frame: NSRect, minSize: NSSize, filmstripHidden: Bool, infoHidden: Bool)?
    private(set) var cleanup: CleanupWindowController? {
        didSet { refreshExportControl() }
    }
    /// 照片上的实况文本（系统支持时才有）；停在一张照片上半秒后才分析，连翻时不分析
    private(set) var liveText: LiveTextController?
    private var liveTextWork: DispatchWorkItem?
    private var liveTextStepAt: CFAbsoluteTime = 0
    /// 已经开始分析的是第几次换图（generation）：预览换成原图时不再分析一遍
    private var liveTextGen = -1

    var decodeQueue: OperationQueue { session.decodeQueue }
    private var prefetchQueue: OperationQueue { session.prefetchQueue }
    private var draftQueue: OperationQueue { session.draftQueue }
    private var thumbQueue: OperationQueue { session.thumbQueue }
    var debugThumbOpCount: Int { thumbQueue.operations.filter { !$0.isCancelled }.count }
    #if DEBUG
    var debugRequestThumb: ((URL, @escaping (CGImage?) -> Void) -> Void)?
    #endif

    /// 缓存策略：缩略图预热限 100 张；预览窗口随浏览方向滑动；窗口外显式淘汰。
    /// 全分辨率图只在放大到预览不够清晰时才解码（ImageLoader 里只留 2 张）
    private enum CachePolicy {
        static let warmupLimit = 100
        static let slowWarmupLimit = 30
        static let previewAhead = 5      // 浏览方向前方多备几张
        static let previewBehind = 2     // 后方留少量，往回翻也快
        static let evictPreviewOutside = 8
        static let draftAhead = 3        // 快速连翻时浏览方向前方先备草图的张数
        static let draftKeepAhead = 9    // 内存吃紧时草图留到前方第几张（弱机上要从前方第 3~6 张开始备）
        static let pressureNear = 2      // 内存吃紧时预览只留前后各 2 张
    }

    /// 当前照片屏幕上已经是什么：还没换过来 / 胶片条缩略图 / 草图 / 清晰图（预览或原图），只升不降
    private enum Shown: Int { case none, thumb, draft, sharp }
    private var shown = Shown.none
    #if DEBUG
    var soakAdopted: (() -> Void)?
    var soakQueues: [OperationQueue] { [decodeQueue, prefetchQueue, draftQueue, thumbQueue] }
    #endif
    /// 测试用：屏幕上已经是清晰图
    var debugShownSharp: Bool { shown == .sharp }
    private var shownResetToFit = false
    /// 快速连翻：翻页比清晰预览解得还快时只出草图，停下来再解清晰图，再按浏览方向预取邻居
    private var rapidPaging = false
    private var fastStep = false
    private var lastStepAt: CFAbsoluteTime = 0
    private var stepInterval: CFTimeInterval = 1
    /// 翻页间隔的滑动平均和最近几次：按键事件常常两三个挤在一起到，单看上一次间隔不准
    private var stepIntervalAvg: CFTimeInterval = 1
    private var recentIntervals: [CFTimeInterval] = []
    private var settleTimer: DispatchSourceTimer?
    /// 正在解的草图（按 URL）：连翻时每一步都会重排，正在解的不再重复排
    private var draftOps: [URL: Operation] = [:]
    /// 屏幕尺寸预览实测的解码耗时（滑动平均）：快机 75ms 左右，弱机 150ms 以上
    private var sharpCost: CFTimeInterval = 0.09
    /// 草图实测的解码耗时（滑动平均）：4500 万像素 JPEG 快机 35ms 左右，弱机 80ms 以上
    private var draftCost: CFTimeInterval = 0.05

    private static let filmstripID = NSUserInterfaceItemIdentifier("thumb")

    // MARK: - 布局

    override func loadView() {
        let dropView = DropView(frame: NSRect(x: 0, y: 0, width: 1280, height: 860))
        dropView.wantsLayer = true
        dropView.layer?.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1).cgColor
        dropView.onDrop = { [weak self] urls in
            guard let url = urls.first else { return }
            self?.open(url: url)
        }
        dropView.onMouseMoved = { [weak self] p in self?.pointerMoved(to: p) }
        dropView.onMouseExited = { [weak self] in self?.controlVisibility.pointerExited() }
        view = dropView

        glassView.material = .hudWindow
        glassView.blendingMode = .behindWindow
        glassView.state = .active
        glassView.appearance = NSAppearance(named: .darkAqua)
        glassView.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(glassView)
        // 系统材质偏灰，压一层半透明黑，像深色烟熏玻璃
        glassDim.wantsLayer = true
        glassDim.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.38).cgColor
        glassDim.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(glassDim)
        grainView.wantsLayer = true
        grainView.layer?.backgroundColor = Self.grainColor
        grainView.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(grainView)
        for v in [glassView, glassDim, grainView] {
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: dropView.leadingAnchor),
                v.trailingAnchor.constraint(equalTo: dropView.trailingAnchor),
                v.topAnchor.constraint(equalTo: dropView.topAnchor),
                v.bottomAnchor.constraint(equalTo: dropView.bottomAnchor),
            ])
        }

        imageView.allowsBackdrop = true
        imageView.allowsFill = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.onZoomChange = { [weak self] _ in self?.updateHUD() }
        imageView.onNeedsDetail = { [weak self] in self?.loadFullResolution() }
        imageView.onNavigate = { [weak self] delta in self?.navigate(delta) }
        imageView.onMouseWheelNavigate = { [weak self] delta in self?.navigate(delta, bounceAtBoundary: false) }
        imageView.onFirst = { [weak self] in self?.goTo(0) }
        imageView.onLast = { [weak self] in self?.goTo(max(self?.folder.count ?? 1, 1) - 1) }
        imageView.onToggleInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        imageView.onToggleFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        imageView.onToggleGallery = { [weak self] in self?.toggleThumbnailGallery(nil) }
        imageView.onToggleFullscreen = { [weak self] in
            guard let window = self?.view.window else { return }
            self?.imageView.endPeek()
            window.toggleFullScreen(window)
        }
        imageView.onTrash = { [weak self] in self?.trashCurrent(nil) }
        imageView.onSlideshow = { [weak self] in self?.toggleSlideshow(nil) }
        imageView.onRename = { [weak self] in self?.renameCurrent(nil) }
        imageView.onKeyIntercept = { [weak self] event in
            guard let self else { return false }
            if let panel = self.gallery.panel { panel.handle(event); return true }
            if self.slideshowActive, ViewerPeekSlideshowCoordinator.isPauseKey(event) {
                if ViewerPeekSlideshowCoordinator.canTogglePause(event, in: self.imageView) { self.toggleSlideshowPause() }
                return true
            }
            if let action = Shortcuts.action(for: event), action == .rotateCW || action == .rotateCCW,
               !self.canRotateCanvas { return true }
            #if !FLIPIC_PRO
            if event.isARepeat, Shortcuts.action(for: event) == .beforeAfter { return true }
            #endif
            return self.handleStraightenKey(event) || self.handleBorderKey(event) || self.handleVideoKey(event)
        }
        imageView.onCommand = { [weak self] action in self?.perform(action) }
        imageView.onLUTSourceChange = { [weak self] in self?.refreshLUTPreview() }
        imageView.onLUTPreviewChange = { [weak self] in self?.refreshInspectOverlays() }
        imageView.onKeyUp = { [weak self] event in
            guard let self else { return false }
            if self.slideshowActive, ViewerPeekSlideshowCoordinator.isPauseKey(event) { return true }
            #if FLIPIC_PRO
            return self.filmKeyUp(event)
            #else
            return false
            #endif
        }
        imageView.onFirstFrame = { [weak self] size in
            self?.folder.setCurrentPixelSize(size)
            self?.updateHUD()
        }
        // 滚轮、侧键、拖动、按键都不叫出控件：只有鼠标移到边上才出来（pointerMoved）
        imageView.onPeekBegin = { [weak self] in self?.beginPeek() ?? false }
        imageView.onPeekEnd = { [weak self] in self?.endPeek() }
        imageView.onEscape = { [weak self] in
            guard let self, let window = self.view.window else { return }
            if self.showingFolderSearch, self.photoSearchController?.handleEscape() == true { return }
            if self.imageView.isPeeking {
                if self.peekFromOpen && Self.escCloses {
                    window.performClose(nil)   // 当快速查看用：打开就是贴合预览，Esc 直接回访达
                    return
                }
                self.imageView.endPeek()
                return
            }
            #if FLIPIC_PRO
            // 胶片面板开着时，Esc 先关它
            if self.closeFilmPanelOnEscape() { return }
            // 按内容查找的搜索框开着时，Esc 先清除并关掉它（照片信息面板开着时先关面板）
            if self.exifPanel.isHidden, self.closeContentSearchOnEscape() { return }
            #endif
            if self.filmstrip.collectionView.selectionIndexPaths.count > 1 {
                self.collapseFilmstripSelection()
            } else if !self.exifPanel.isHidden {
                self.hideExifPanel()   // 右上角的照片信息面板开着时，Esc 先关它
            } else {
                Self.finishBrowsingEscape(in: window, imageView: self.imageView)
            }
        }
        imageView.menu = buildContextMenu()
        view.addSubview(imageView)
        imageView.onRotate = { [weak self] in
            self?.liveText?.reset()
            self?.scheduleLiveText(restart: true)
            self?.refreshInspectOverlays()
        }
        if TextRecognition.liveTextSupported {
            liveText = LiveTextController(imageView: imageView)
            imageView.onImageFrameChange = { [weak self] in self?.liveText?.imageFrameChanged() }
            imageView.onMouseDown = { [weak self] in self?.liveText?.clearSelection() }
            imageView.ignoresDoubleClick = { [weak self] p in self?.liveText?.hasInteractiveItem(at: p) ?? false }
        }

        NotificationCenter.default.addObserver(self, selector: #selector(windowWillEnterFullScreen(_:)),
                                               name: NSWindow.willEnterFullScreenNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidExitFullScreen(_:)),
                                               name: NSWindow.didExitFullScreenNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidEnterFullScreen(_:)),
                                               name: NSWindow.didEnterFullScreenNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(exportSheetChanged(_:)),
                                               name: NSWindow.willBeginSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(exportSheetChanged(_:)),
                                               name: NSWindow.didEndSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsDidChange(_:)),
                                               name: SettingsWindowController.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshShortcutTips),
                                               name: Shortcuts.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(defaultViewerDidChange(_:)),
                                               name: DefaultViewer.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(photosDidOverwrite(_:)),
                                               name: Self.photosOverwritten, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(trashRestored(_:)), name: Trash.didRestore, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumeLost(_:)), name: VolumeRecovery.lost, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumeFound(_:)), name: VolumeRecovery.found, object: nil)
        // 从 Photoshop 切回来时再对一遍，监听漏掉的（网络盘、外接盘）也能换上
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)

        filmstrip.translatesAutoresizingMaskIntoConstraints = false
        filmstrip.collectionView.dataSource = self
        filmstrip.collectionView.delegate = self
        filmstrip.collectionView.register(FilmstripItem.self, forItemWithIdentifier: Self.filmstripID)
        filmstrip.onWheelNavigate = { [weak self] delta in
            guard let self else { return }
            if delta > 0 { self.navigateForward(nil) } else { self.navigateBackward(nil) }
        }
        filmstrip.onScrollSettled = { [weak self] in self?.loadVisibleFilmstripThumbs() }
        filmstrip.onTimelineNavigate = { [weak self] index in self?.goTo(index) }
        filmstrip.collectionView.onClick = { [weak self] i, mods in self?.filmstripClicked(i, mods) }
        filmstrip.collectionView.keyboardCanvas = imageView
        filmstrip.collectionView.keyboardPosition = { [weak self] in
            guard let self, self.mainViewerActive, !self.gallery.active, self.cleanup == nil, !self.isPeeking,
                  !self.slideshowActive, !self.isProcessing, !self.photoSearchProtectsCurrentEdit,
                  !self.rotationPromptOpen, self.folder.current != nil else { return nil }
            return self.folder.index
        }
        filmstrip.collectionView.keyboardName = { [weak self] in self?.folder.current?.url.lastPathComponent }
        filmstrip.collectionView.onBlankClick = { [weak self] in
            guard let self, self.filmstrip.collectionView.selectionIndexPaths.count > 1 else { return }
            self.collapseFilmstripSelection()
        }
        filmstrip.collectionView.dragURLs = { [weak self] i in self?.filmstripDragURLs(from: i) ?? [] }
        filmstrip.collectionView.onContextMenu = { [weak self] i in self?.filmstripContextMenu(for: i) }
        filmstrip.collectionView.onSelectAll = { [weak self] in self?.selectAll(nil) }
        view.addSubview(filmstrip)

        let lutHUD = imageView.installLUTPreviewHUD { [weak self] in
            self?.closeLUTPreview()
        }
        lutHUD.topAnchor.constraint(equalTo: view.topAnchor, constant: 44).isActive = true
        buildHUD(below: lutHUD)
        buildExifPanel()
        buildEmptyState()
        buildToolbar()
        buildArrows()
        buildRatingBadge()
        #if FLIPIC_PRO
        buildFilmUI()
        #endif
        ratingBadgeBottom = ratingBadge.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: ratingBadgeOffset(controls: false))
        refreshShortcutTips()

        filmstripHeight = filmstrip.heightAnchor.constraint(equalToConstant: FilmstripView.stripHeight)
        imageAboveFilmstrip = imageView.bottomAnchor.constraint(equalTo: filmstrip.topAnchor)
        imageToBottom = imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        // 照片信息贴在右边时，照片区让出面板的宽度
        imageTrailing = imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        // 浮动：卡片在右上角，叠在照片上
        floatingInfoTop = exifPanel.topAnchor.constraint(equalTo: view.topAnchor, constant: 46)
        infoLayout.floating = [
            floatingInfoTop,
            exifPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            // 「全部」里内容比窗口高：面板最多到缩略图栏上方，里面滚动
            exifPanel.bottomAnchor.constraint(lessThanOrEqualTo: filmstrip.topAnchor, constant: -12),
        ]
        // 贴边：从窗口顶到缩略图栏，靠右，不挡照片
        dockedInfoTop = exifPanel.topAnchor.constraint(equalTo: view.topAnchor)
        infoLayout.docked = [
            dockedInfoTop,
            exifPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            exifPanel.bottomAnchor.constraint(equalTo: filmstrip.topAnchor),
        ]

        NSLayoutConstraint.activate([
            filmstrip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            filmstrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            filmstrip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            filmstripHeight,

            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageTrailing,
            imageAboveFilmstrip,

            ratingBadge.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            ratingBadgeBottom,

            toolbarView.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            toolbarView.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: -8),
            video.bar.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            video.bar.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: -8),

            emptyState.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
        ] + infoLayout.floating)
        setupRotationBar()
        setupInspectOverlay()
    }

    // 左右两侧的翻页大箭头
    private func buildArrows() {
        pagingControls = ViewerPagingControls(target: self, previous: #selector(navigateBackward(_:)),
                                              next: #selector(navigateForward(_:)), in: view, canvas: imageView)
    }

    // MARK: - 控件自动隐藏

    /// 看照片时控件什么时候出来。按键（翻页、评分、标记……）从来不叫出控件，只看鼠标
    enum ToolbarMode: String {
        /// 鼠标移到照片区的边上，那一边的控件才出来（默认）
        case edges
        /// 鼠标一动，全部控件都出来（老样子）
        case mouseMove
        /// 底部工具条和右上角按钮不出来；文件名、两侧箭头照旧按边上的区域出来
        case never
    }

    static var toolbarMode: ToolbarMode {
        get {
            if let s = UserDefaults.standard.string(forKey: "toolbarMode"), let m = ToolbarMode(rawValue: s) { return m }
            // 老设置：关掉过「移动鼠标时显示底部工具条」的，算「不显示」
            return UserDefaults.standard.bool(forKey: "toolbarHidden") ? .never : .edges
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "toolbarMode")
            // 老版本只认这个键，退回老版本时设置也不乱
            UserDefaults.standard.set(newValue == .never, forKey: "toolbarHidden")
        }
    }

    typealias ControlZone = ViewerControlVisibility.Zone

    private lazy var controlVisibility = ViewerControlVisibility(
        targets: { [weak self] in self?.zoneTargets($0) ?? [] },
        requiredZones: { [weak self] in self?.showingFolderSearch == true ? [.top] : [] },
        keepsHoveredControls: { [weak self] in self?.peekSaved == nil && self?.compareView == nil },
        livePointer: { [weak self] in
            guard let view = self?.view, let window = view.window, window.isKeyWindow else { return nil }
            return view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        }
    ) { [weak self] showing, hiding in
        guard let self else { return }
        if showing.contains(.top) { self.placeFileName() }
        self.animateZones(showing, visible: true)
        self.animateZones(hiding, visible: false)
    }

    /// 这一组现在由哪些控件组成
    private func zoneTargets(_ z: ControlZone) -> [NSView] {
        switch z {
        case .bottom:
            var t: [NSView] = []
            // 看视频时照片工具栏换成视频控制条
            if Self.showToolbar && !video.isActive { t.append(toolbarView) }
            if video.isActive { t.append(video.bar) }
            if filmstripFloating && filmstripHeight.constant > 0 { t.append(filmstrip) }
            return t
        case .top:
            var t: [NSView] = []
            if Self.showToolbar || folderSearchOpen { t.append(cornerBar) }
            #if FLIPIC_PRO
            if Self.showToolbar && WorkbenchFeature.isEnabled { t.append(workbenchBar) }
            #endif
            t.append(titleGroup)
            if liveMovie != nil { t.append(liveBadge) }
            return t
        case .left: return [prevArrowContainer]
        case .right: return [nextArrowContainer]
        }
    }

    /// 测试用：每组固定的那几个控件（底部工具条 / 右上角按钮和文件名 / 左箭头 / 右箭头）
    func zoneViewsForTest(_ z: ControlZone) -> [NSView] {
        switch z {
        case .bottom: return [toolbarView]
        case .top:
            #if FLIPIC_PRO
            return WorkbenchFeature.isEnabled ? [cornerBar, titleGroup, workbenchBar] : [cornerBar, titleGroup]
            #else
            return [cornerBar, titleGroup]
            #endif
        case .left: return [prevArrowContainer]
        case .right: return [nextArrowContainer]
        }
    }

    var shownZones: Set<ControlZone> { controlVisibility.shownZones }
    #if DEBUG
    // --zonetest owns this window until the test process exits.
    func useSyntheticZonePointer() {
        (view as? DropView)?.onMouseMoved = nil
        (view as? DropView)?.onMouseExited = nil
        controlVisibility.useSyntheticPointer()
    }
    #endif
    /// 底部工具条（或视频控制条）出来了：星级要让到它上面
    private var bottomShown: Bool { shownZones.contains(.bottom) }

    /// 鼠标在窗口里移动（p 是 view 坐标）。滚轮、触控板轻扫、按键都不走这里
    func pointerMoved(to p: CGPoint, buttons: Int = NSEvent.pressedMouseButtons) {
        guard !gallery.active else { return }
        guard peekSaved == nil, compareView == nil, folder.current != nil else { return }
        controlVisibility.pointerMoved(to: p, in: imageView.frame, buttons: buttons)
    }

    /// 全部控件出来，3 秒后收起。自测截图前用它
    func pokeControls() {
        guard peekSaved == nil, compareView == nil else { return }
        controlVisibility.showTemporarily()
    }

    func cancelControlsHide() { controlVisibility.cancelHide() }

    /// 全部出来 / 全部收起（进出预览、对比等用）
    func setControlsVisible(_ visible: Bool) { controlVisibility.setVisible(visible) }

    private func animateZones(_ zones: Set<ControlZone>, visible: Bool) {
        guard !zones.isEmpty else { return }
        ViewerControlVisibility.animate(zones.flatMap(zoneTargets), visible: visible, canReveal: folder.current != nil, alongside: {
            if zones.contains(.bottom) { ratingBadgeBottom?.animator().constant = ratingBadgeOffset(controls: visible) }
        }, completion: { [weak self] in self?.updateInspectLayout() })
        updateInspectLayout()
    }

    /// 控件按现在该不该出来直接摆好（不叫出任何一组）：开了 / 关了照片、换了设置、开始放映时用
    private func syncControls() {
        refreshModeControls()
        let present = folder.current != nil
        fileNameBar.isHidden = !Self.showFileName || !present
        for t in [toolbarView, titleGroup, prevArrowContainer, nextArrowContainer] as [NSView] {
            t.isHidden = true; t.alphaValue = 0
        }
        let showCorner = showingFolderSearch || (present && Self.showToolbar && shownZones.contains(.top))
        cornerBar.isHidden = !showCorner
        cornerBar.alphaValue = showCorner ? 1 : 0
        cornerBar.setSearchVisible(showingFolderSearch)
        #if FLIPIC_PRO
        workbenchBar.isHidden = true; workbenchBar.alphaValue = 0
        #endif
        if liveMovie == nil { liveBadge.isHidden = true }
        for z in ControlZone.allCases {
            for t in zoneTargets(z) where t !== cornerBar {
                let on = present && shownZones.contains(z)
                t.isHidden = !on
                t.alphaValue = on ? 1 : 0
            }
        }
        ratingBadgeBottom?.constant = ratingBadgeOffset(controls: bottomShown)
    }

    func updateControlsPresence(exportableCount: Int? = nil) {
        if folder.current == nil {
            controlVisibility.reset(to: folderSearchOpen ? [.top] : [])
        }
        syncControls()
        refreshExportControl(targetCount: exportableCount)
    }

    // MARK: - 空格预览：窗口贴合图片比例（同访达空格预览）

    /// 返回是否进入了预览：全屏或没有图片时不进入
    private func beginPeek() -> Bool {
        guard let window = view.window, peekSaved == nil, folder.current != nil,
              !window.styleMask.contains(.fullScreen) else { return false }
        if holdTransition(.peek, resume: { $0.imageView.enterPeek() }) { return false }
        peekSaved = (window.frame, window.minSize, filmstrip.isHidden, exifPanel.isHidden)
        updateInspectLayout()
        refreshDefaultPrompt()
        setControlsVisible(false)
        hudView.isHidden = true
        hideExifPanel()
        filmstrip.isHidden = true
        ratingBadge.isHidden = true
        markBadge.isHidden = true
        #if FLIPIC_PRO
        updateFilmVisibility()
        #endif
        filmstripHeight.constant = 0
        imageView.fit()
        wrapWindowToImage()
        return true
    }

    private func endPeek() {
        guard let window = view.window, let saved = peekSaved else { return }
        peekFromOpen = false
        peekSaved = nil
        window.minSize = saved.minSize
        if peekEndingForFullScreen {
            // 点绿灯进全屏：窗口大小交给全屏，退出全屏后再回到预览前的普通大小
            frameAfterFullScreen = saved.frame
        } else {
            window.setFrame(saved.frame, display: true, animate: true)
        }
        filmstrip.isHidden = saved.filmstripHidden
        filmstripHeight.constant = saved.filmstripHidden ? 0 : FilmstripView.stripHeight
        exifPanel.isHidden = saved.infoHidden
        if !saved.infoHidden { updateExifPanel() }
        if showingFolderSearch { controlVisibility.setZones(shownZones.union([.top])) }
        updateHUD()
        updateRatingLabel()
        imageView.fit()
        updateInspectLayout()
        refreshDefaultPrompt()
    }

    /// 窗口按图片比例重新取形：以原图 100% 的点尺寸为上限，超出屏幕可见区 90% 则等比缩小。
    /// 刚进入预览时中心对准进入前的窗口；翻页时按设置对准当前窗口（用户拖过去的位置）或进入前的窗口
    private func wrapWindowToImage(keepingCurrent: Bool = false) {
        guard let window = view.window, let saved = peekSaved, !window.styleMask.contains(.fullScreen) else { return }
        let anchor = keepingCurrent ? window.frame : saved.frame
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? window.screen ?? NSScreen.main else { return }
        ViewerPeekSlideshowCoordinator.fitPreviewWindow(window, pixels: imageView.pixelSize, anchor: anchor, screen: screen, animate: true)
    }

    // MARK: - 顶部：左上文件名、右上置顶和分享

    static var showFileName: Bool {
        get { UserDefaults.standard.object(forKey: "showFileName") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showFileName") }
    }

    private func buildTopCorners() {
        cornerBar.isHidden = true
        cornerBar.search.target = self
        cornerBar.search.action = #selector(showPhotoSearch(_:))
        shortcutTips.append((cornerBar.search, ShortcutAction.photoSearch.title, .photoSearch))
        cornerBar.rating.target = self
        cornerBar.rating.action = #selector(showFolderRatingMenu(_:))
        cornerBar.rating.menu = buildFolderRatingMenu()
        view.addSubview(cornerBar)
        updateSortButtonTip()
        // 信息面板开着时 i 按钮高亮，和置顶的图钉一样；面板在很多地方开关，直接观察它的显示状态
        infoPanelObservation = exifPanel.observe(\.isHidden, options: [.initial, .new]) { [weak self] panel, _ in
            self?.cornerBar.showInfo(!panel.isHidden)
            self?.updateInfoDock()
        }

        fileNameBar.identifier = NSUserInterfaceItemIdentifier("folder.filenameHUD")
        positionBar.label.identifier = NSUserInterfaceItemIdentifier("folder.position")
        positionBar.label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        positionBar.label.alignment = .center
        positionBar.label.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleGroup.detachesHiddenViews = true
        titleGroup.orientation = .horizontal
        titleGroup.alignment = .centerY
        titleGroup.spacing = 4
        titleGroup.translatesAutoresizingMaskIntoConstraints = false
        titleGroup.isHidden = true
        positionTextWidth.isActive = true
        titleGroup.addArrangedSubview(positionBar)
        titleGroup.addArrangedSubview(fileNameBar)
        view.addSubview(titleGroup)
        fileNameLeading = titleGroup.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 78)
        liveBadge.isHidden = true
        liveBadge.onHover = { [weak self] inside in inside ? self?.playLivePhoto(nil) : self?.stopLivePhoto() }
        liveBadge.onClick = { [weak self] in self?.playLivePhoto(nil) }
        view.addSubview(liveBadge)
        liveBadgeLeading = liveBadge.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 78)
        liveBadgeTop = liveBadge.topAnchor.constraint(equalTo: titleGroup.bottomAnchor, constant: 6)
        liveBadgeBelowSearch = liveBadge.topAnchor.constraint(equalTo: view.topAnchor, constant: ViewerTitleLayout.floatingSearchBottom + 6)
        cornerBar.installSearchOverlay(in: view) { [weak self] in self?.placeFileName() }

        let fileNameCenterY = titleGroup.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 14)
        topLeftCenterY = [fileNameCenterY]

        titleBeforeCorner = titleGroup.trailingAnchor.constraint(lessThanOrEqualTo: cornerBar.leadingAnchor, constant: -12)
        var constraints: [NSLayoutConstraint] = ViewerTitleLayout.cornerConstraints(for: cornerBar, in: view) + [
            fileNameCenterY, titleBeforeCorner,
            titleGroup.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -ViewerTitleLayout.trailingInset),
            liveBadgeLeading, liveBadgeTop,
        ]
        #if FLIPIC_PRO
        if WorkbenchFeature.isEnabled {
            workbenchBar.material = .hudWindow
            workbenchBar.blendingMode = .withinWindow
            workbenchBar.state = .active
            workbenchBar.wantsLayer = true
            workbenchBar.layer?.cornerRadius = 7
            workbenchBar.layer?.cornerCurve = .continuous
            workbenchBar.layer?.masksToBounds = true
            workbenchBar.layer?.borderWidth = 0.5
            workbenchBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            workbenchBar.translatesAutoresizingMaskIntoConstraints = false
            workbenchBar.isHidden = true
            let wbBtn = WorkbenchJumpButton()
            wbBtn.target = self
            wbBtn.action = #selector(openWorkbench(_:))
            let wbTip = L10n.t("menu.workbench", "工作台")
            wbBtn.toolTip = Shortcuts.tooltip(wbTip, .workbench)
            shortcutTips.append((wbBtn, wbTip, .workbench))
            wbBtn.translatesAutoresizingMaskIntoConstraints = false
            workbenchBar.addSubview(wbBtn)
            view.addSubview(workbenchBar)

            let wbLeading = workbenchBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 78)
            let wbCenterY = workbenchBar.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 14)
            let fnAfter = titleGroup.leadingAnchor.constraint(equalTo: workbenchBar.trailingAnchor, constant: 8)
            workbenchLeading = wbLeading
            fileNameAfterWorkbench = fnAfter
            topLeftCenterY.append(wbCenterY)
            constraints += [
                wbBtn.topAnchor.constraint(equalTo: workbenchBar.topAnchor),
                wbBtn.bottomAnchor.constraint(equalTo: workbenchBar.bottomAnchor),
                wbBtn.leadingAnchor.constraint(equalTo: workbenchBar.leadingAnchor),
                wbBtn.trailingAnchor.constraint(equalTo: workbenchBar.trailingAnchor),
                wbLeading,
                wbCenterY,
                workbenchBar.heightAnchor.constraint(equalToConstant: 22),
            ]
            if Self.showToolbar {
                constraints.append(fnAfter)
            } else {
                constraints.append(fileNameLeading)
            }
        } else {
            constraints.append(fileNameLeading)
        }
        #else
        constraints.append(fileNameLeading)
        #endif
        NSLayoutConstraint.activate(constraints)
    }

    private func updateTitlePosition() {
        let position = folder.current == nil ? "" : L10n.f("photoLibrary.position", "%d / %d", folder.index + 1, folder.count)
        if positionBar.label.stringValue != position {
            positionBar.label.stringValue = position
        }
        let count = max(folder.count, photoSearchSelection?.count ?? 0)
        let widest = L10n.f("photoLibrary.position", "%d / %d", count, count)
        positionTextWidth.constant = count == 0 ? 0 : positionBar.textWidth(for: widest)
        fileNameBar.label.toolTip = folder.current?.url.lastPathComponent
    }

    /// 工作台胶囊与文件名紧跟在红绿灯右侧并精确垂直居中对齐；全屏时贴左边
    private func placeFileName(searchContent: NSView? = nil, animated: Bool = false) {
        guard fileNameLeading != nil else { return }
        let (lead, cy) = ViewerTitleLayout.leadingPosition(in: view)
        fileNameLeading.constant = lead
        liveBadgeLeading.constant = lead
        var metadataLeading = lead
        #if FLIPIC_PRO
        workbenchLeading?.constant = lead
        let showWB = Self.showToolbar && WorkbenchFeature.isEnabled
        if showWB {
            metadataLeading += workbenchBar.fittingSize.width + 8
            fileNameLeading.isActive = false
            fileNameAfterWorkbench?.isActive = true
        } else {
            fileNameAfterWorkbench?.isActive = false
            fileNameLeading.isActive = true
        }
        #endif
        if let controller = photoSearchController, let content = searchContent ?? controller.mountedContent, peekSaved == nil {
            let nameWidth = Self.showFileName ? ViewerTitleLayout.filenameBudget + titleGroup.spacing : 0
            let countWidth = positionTextWidth.constant + 2 * ViewerFilenameHUD.padding
            let inline = view.bounds.width - ViewerTitleLayout.trailingInset - cornerBar.fixedControlsWidth
                - metadataLeading - nameWidth - countWidth - 12
            let matchCapacity = folder.totalCount
            let layout = cornerBar.searchLayout(for: controller.bar, inlineSpace: inline, windowWidth: view.bounds.width,
                                               matchCapacity: matchCapacity)
            let changed = controller.bar.fitLibraryToolbar(width: layout.width, floating: layout.floating, matchCapacity: matchCapacity)
            cornerBar.setSearchContent(content, width: layout.width, floating: layout.floating, animated: animated)
            if changed || animated { view.window?.recalculateKeyViewLoop() }
        }
        let showSearch = (searchContent != nil || showingFolderSearch) && peekSaved == nil
        cornerBar.setSearchVisible(showSearch)
        let floats = peekSaved == nil && cornerBar.isFloatingSearchVisible
        if liveBadgeBelowSearch.isActive != floats {
            (floats ? liveBadgeTop : liveBadgeBelowSearch).isActive = false
            (floats ? liveBadgeBelowSearch : liveBadgeTop).isActive = true
        }
        let searchClearance = ViewerTitleLayout.floatingSearchBottom + 6
        floatingInfoTop?.constant = floats ? searchClearance : 46
        dockedInfoTop?.constant = floats ? max(0, searchClearance - InfoPanelView.dockedTitleInset) : 0
        titleBeforeCorner.isActive = peekSaved == nil
        for c in topLeftCenterY { c.constant = cy }
    }

    // MARK: - 实况照片

    /// 换了照片：停掉正在放的，查这张有没有带实况标记的同名 .MOV，有就显示「实况」标签
    private func updateLivePhoto(for url: URL) {
        liveShare?.cancel()
        stopLivePhoto()
        liveMovie = nil
        liveBadge.isHidden = true
        LivePhoto.check(url) { [weak self] mov in
            guard let self, self.folder.current?.url == url else { return }
            self.liveMovie = mov
            self.liveBadge.isHidden = mov == nil || !self.shownZones.contains(.top) || self.peekSaved != nil
            self.liveBadge.alphaValue = self.liveBadge.isHidden ? 0 : 1
        }
    }

    /// 在照片上播一遍实况（适应窗口时播，放大着就先回到整张）；不是实况照片时提示一下
    @objc func playLivePhoto(_ sender: Any?) {
        guard let item = folder.current, compareView == nil else { return }
        guard let mov = liveMovie else {
            if sender != nil || NSApp.currentEvent?.type == .keyDown { flash(L10n.t("live.none", "这张不是实况照片"), seconds: 1.2) }
            return
        }
        if !imageView.viewState.fit { zoomFit(nil) }
        let scale = view.window?.backingScaleFactor ?? 2
        let size = CGSize(width: imageView.bounds.width * scale, height: imageView.bounds.height * scale)
        LivePhoto.load(photo: item.url, movie: mov, targetSize: size) { [weak self] live in
            guard let self, let live, self.folder.current?.url == item.url else { return }
            let v = self.liveView ?? {
                let v = PHLivePhotoView()
                v.delegate = self
                v.contentMode = .aspectFit
                self.view.addSubview(v, positioned: .above, relativeTo: self.imageView)
                self.liveView = v
                return v
            }()
            v.frame = self.imageView.frame
            v.livePhoto = live
            // 系统控件自己也画一个 LIVE 角标，和左上角的「实况」重复，藏掉
            v.livePhotoBadgeView?.isHidden = true
            v.isHidden = false
            v.startPlayback(with: .full)
        }
    }

    func stopLivePhoto() {
        guard let v = liveView else { return }
        v.stopPlayback()
        v.isHidden = true
    }

    // MARK: - 悬浮工具条

    private func buildToolbar() {
        toolbarView.isHidden = true
        let stack = toolbarView.stack
        ratingLabel.font = .systemFont(ofSize: 13, weight: .medium)
        ratingLabel.textColor = NSColor(calibratedRed: 1.0, green: 0.8, blue: 0.25, alpha: 1)
        ratingLabel.isHidden = true
        stack.insertArrangedSubview(ratingLabel, at: 0)
        stack.setCustomSpacing(10, after: ratingLabel)
        toolbarView.installBrowse(target: self, prefix: "folder.browse",
                                  geometry: ViewerBarAction.geometry(left: #selector(rotateCCW(_:)), right: #selector(rotateCW(_:)), crop: #selector(straighten(_:))),
                                  sourceActions: [ViewerBarAction("transfer", "folder.badge.plus", L10n.t("menu.exportFolder", "导出到文件夹…"), #selector(exportToFolder(_:))),
                                                  ViewerBarAction("rename", "pencil", L10n.t("menu.rename", "重命名…"), #selector(renameCurrent(_:))),
                                                  ViewerBarAction("trash", "trash", L10n.t("menu.trash", "移到废纸篓"), #selector(trashCurrent(_:)))])
        for button in toolbarView.browseButtons {
            guard let selector = button.action else { continue }
            switch selector {
            case #selector(toggleSlideshow(_:)): slideshowButton = button
            case #selector(zoomFit(_:)): button.toolTip = L10n.t("tip.fit", "适应窗口（0 / 双击）")
            case #selector(exportToFolder(_:)): button.toolTip = L10n.t("tip.exportFolder", "把当前显示的照片复制或移动到文件夹（⇧⌘E）")
            case #selector(exportAs(_:)): continue
            default: break
            }
            if let action = Self.shortcutAction(for: selector), let tip = button.toolTip { shortcutTips.append((button, tip, action)) }
        }
        view.addSubview(toolbarView)
        view.addSubview(video.bar)
        video.onMessage = { [weak self] m in self?.flash(m, seconds: 3) }
        video.onActiveChange = { [weak self] in self?.videoActiveChanged() }
        buildTopCorners()
    }

    private func updateSlideshowButton() {
        refreshModeControls()
        guard let button = slideshowButton else { return }
        ViewerActionBar.updateSlideshowControl(button, active: slideshowActive)
    }

    private func buildHUD(below lutHUD: ViewerLUTPreviewHUD) {
        let firstRow = hudView.install(in: view)
        let secondRow = hudView.topAnchor.constraint(equalTo: lutHUD.bottomAnchor, constant: 8)
        lutHUDObservation = lutHUD.observe(\.isHidden, options: [.new]) { preview, _ in
            let row = preview.isHidden ? firstRow : secondRow
            guard !row.isActive else { return }
            NSLayoutConstraint.deactivate([firstRow, secondRow])
            row.isActive = true
        }
        let hudStack = hudView.stack
        let labels: [(NSTextField, NSFont, NSColor)] = [
            (hudDimsLabel, .monospacedDigitSystemFont(ofSize: 12, weight: .regular), .labelColor),
            (hudExifLabel1, .monospacedDigitSystemFont(ofSize: 12, weight: .regular), .secondaryLabelColor),
            (hudExifLabel2, .monospacedDigitSystemFont(ofSize: 12, weight: .regular), .secondaryLabelColor),
        ]
        hudActionButton.isBordered = false
        hudActionButton.bezelStyle = .inline
        hudActionButton.controlSize = .small
        hudActionButton.target = self
        hudActionButton.action = #selector(hudActionClicked)
        hudActionButton.isHidden = true
        hudActionButton.translatesAutoresizingMaskIntoConstraints = false
        for (label, f, c) in labels {
            label.font = f
            label.textColor = c
            // 单行 + 中段截断：长文件名显示为「前缀…扩展名」，卡片尺寸恒定不撑开
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.cell?.truncatesLastVisibleLine = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.translatesAutoresizingMaskIntoConstraints = false
            hudStack.addArrangedSubview(label)
        }
        hudStack.addArrangedSubview(hudActionButton)
    }

    private func buildExifPanel() {
        exifPanel.isHidden = true
        exifPanel.onReleaseFocus = { [weak self] in
            guard let self, let window = self.view.window, let text = window.firstResponder as? InfoTextView,
                  text.isDescendant(of: self.exifPanel), window.attachedSheet == nil, !self.gallery.active else { return }
            let target = self.zoomTarget
            guard target.window === window, !target.isHiddenOrHasHiddenAncestor,
                  self.mainViewerActive || self.compareView?.panes.contains(where: {
                      $0.isActive && $0.imageView === target && self.folder.items.indices.contains($0.photoIndex)
                  }) == true else { return }
            window.makeFirstResponder(target)
        }
        exifPanel.onFixExtension = { [weak self] info in
            self?.fixExtension(info)
        }
        view.addSubview(exifPanel)

        mismatchBanner.isHidden = true
        mismatchBanner.onFixOne = { [weak self] in self?.fixCurrentExtension(nil) }
        mismatchBanner.onFixFolder = { [weak self] in self?.fixMismatchedExtensions(nil) }
        mismatchBanner.onDismiss = { [weak self] in
            guard let self, let url = self.currentMismatch?.url else { return }
            self.dismissedMismatchURLs.insert(url)
            self.updateMismatchBannerVisibility()
        }
        view.addSubview(mismatchBanner)
        NSLayoutConstraint.activate([
            mismatchBanner.topAnchor.constraint(equalTo: view.topAnchor, constant: 44),
            mismatchBanner.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            mismatchBanner.leadingAnchor.constraint(greaterThanOrEqualTo: imageView.leadingAnchor, constant: 16),
            mismatchBanner.trailingAnchor.constraint(lessThanOrEqualTo: imageView.trailingAnchor, constant: -16),
        ])
    }

    private func buildEmptyState() {
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 12
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: AppInfo.name)
        title.font = .systemFont(ofSize: 30, weight: .semibold)
        title.textColor = .tertiaryLabelColor
        emptyHint.stringValue = L10n.t("ui.emptyHint", "把文件夹或图片拖进这个窗口，或点击「打开…」")
        emptyHint.font = .systemFont(ofSize: 13)
        emptyHint.textColor = .secondaryLabelColor
        let button = NSButton(title: L10n.t("ui.openButton", "打开…"), target: self, action: #selector(openFolderPanel(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .large

        emptyState.addArrangedSubview(title)
        emptyState.addArrangedSubview(emptyHint)
        let library = NSButton(title: L10n.t("library.open", "打开系统照片图库"), target: NSApp.delegate,
                               action: #selector(AppDelegate.openSystemPhotoLibrary(_:)))
        library.bezelStyle = .rounded
        library.controlSize = .large
        emptyState.addArrangedSubview(NSStackView(views: [button, library]))
        let starts = NSStackView()
        #if !FLIPIC_PRO
        let desk = NSButton(title: ShortcutAction.workbench.title, target: NSApp.delegate, action: #selector(AppDelegate.showProjectDesk(_:)))
        desk.toolTip = ContextHelp.projectSteps
        starts.addArrangedSubview(desk)
        #endif
        starts.addArrangedSubview(NSButton(title: ContextHelp.guide, target: NSApp.delegate, action: #selector(AppDelegate.showGuide(_:))))
        for case let item as NSButton in starts.arrangedSubviews { item.controlSize = .large }
        emptyState.addArrangedSubview(starts)
        recentList.orientation = .vertical
        recentList.alignment = .centerX
        recentList.spacing = 2
        emptyState.addArrangedSubview(recentList)
        emptyState.setCustomSpacing(24, after: starts)
        view.addSubview(emptyState)
        refreshRecentList()
        NotificationCenter.default.addObserver(self, selector: #selector(recentsChanged(_:)),
                                               name: Recents.didChange, object: nil)
    }

    @objc private func recentsChanged(_ note: Notification) {
        refreshRecentList()
    }


    /// 开始页「打开…」下面列最近打开过的 5 个文件夹，点一下直接打开
    private let recentList = NSStackView()

    private func refreshRecentList() {
        recentList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let urls = Recents.folders.prefix(5)
        guard !urls.isEmpty else { return }
        let head = NSTextField(labelWithString: L10n.t("ui.recent", "最近打开"))
        head.font = .systemFont(ofSize: 11, weight: .semibold)
        head.textColor = .tertiaryLabelColor
        recentList.addArrangedSubview(head)
        for u in urls {
            let b = NSButton(title: u.lastPathComponent, target: self, action: #selector(openRecentFolder(_:)))
            b.isBordered = false
            b.contentTintColor = .secondaryLabelColor
            b.font = .systemFont(ofSize: 13)
            b.toolTip = u.path
            b.identifier = NSUserInterfaceItemIdentifier(u.path)
            b.lineBreakMode = .byTruncatingMiddle
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
            recentList.addArrangedSubview(b)
        }
    }

    @objc private func openRecentFolder(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        open(url: URL(fileURLWithPath: path, isDirectory: true))
    }

    // MARK: - 打开与加载

    /// 从访达打开单张照片时，窗口直接贴合照片比例（同空格预览）；打开文件夹还是普通窗口。默认关，设置里打开
    /// 贴合预览里翻上一张、下一张时，窗口留在用户拖到的位置（以当前窗口中心对齐）；关掉则回到进入预览前的中心。默认打开
    /// 翻过最后一张回到第一张（反之亦然）；默认关：到头了停住，轻轻回弹一下。幻灯片不受影响，照样循环
    static var wrapAround: Bool {
        get { UserDefaults.standard.bool(forKey: "wrapAround") }
        set { UserDefaults.standard.set(newValue, forKey: "wrapAround") }
    }

    static var peekKeepsPosition: Bool {
        get { UserDefaults.standard.object(forKey: "peekKeepsPosition") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "peekKeepsPosition") }
    }

    static var openInPeek: Bool {
        get { UserDefaults.standard.bool(forKey: "openInPeek") }
        set { UserDefaults.standard.set(newValue, forKey: "openInPeek") }
    }
    private var peekOnFirstImage = false
    /// 这次贴合预览是打开照片时自动进的：开着「按 Esc 关闭窗口」时，Esc 直接关窗口
    private var peekFromOpen = false
    /// 这个窗口是直接打开照片（从访达双击等）而不是打开文件夹：⌘W 一次就关窗口，跟 Esc 一样
    private var openedFile = false

    var isEmpty: Bool { folder.count == 0 && photoSearchSelection == nil }
    var debugFilmstripHeight: CGFloat { filmstrip.frame.height }

    private var canMountPhotoSearch: Bool {
        folder.folderURL != nil && mainViewerActive && cleanup == nil && !gallery.active && frozenSelection == nil && !isProcessing
    }

    @objc func showPhotoSearch(_ sender: Any?) {
        mountPhotoSearch()
    }

    var canSelectByFilename: Bool {
        canMountPhotoSearch && !photoSearchProtectsCurrentEdit && !rotationPromptOpen && folder.count > 0
    }

    @objc func selectByFilename(_ sender: Any?) {
        guard canSelectByFilename, let window = view.window, window.attachedSheet == nil else { return }
        FilenameSelectionSheet().present(in: window, snapshot: { [weak self, weak window] in
            guard let self, let window, self.canSelectByFilename, self.view.window === window else { return nil }
            return self.folder.items.map { FilenameSelectionSheet.Photo(url: $0.url, partner: self.folder.pairPartner(of: $0.url)) }
        }, select: { [weak self] indices in
            self?.selectFilmstripItems(indices)
        })
    }

    @discardableResult
    func mountPhotoSearch(engine: EpiczPhotoSearch? = nil) -> EpiczPhotoSearchController? {
        guard canMountPhotoSearch else { return nil }
        imageView.endPeek()
        let controller = photoSearchController ?? EpiczPhotoSearchController(
            engine: engine,
            onResults: { [weak self] in self?.applyPhotoSearchResults($0) },
            onClear: { [weak self] in self?.restorePhotoSearchSelection() },
            onNoResults: {},
            onError: { [weak self] _ in
                self?.flash(L10n.t("photoSearch.error", "无法搜索照片"))
            }
        )
        photoSearchController = controller
        let opening = !controller.isMounted
        controller.onStop = { [weak self] in
            guard let self else { return nil }
            self.deferredPhotoSearchResults = nil
            return self.photoSearchSelection == nil ? nil : self.folder.count
        }
        controller.onClose = { [weak self] in
            guard let self else { return }
            cornerBar.setSearchContent(nil, animated: true)
            placeFileName()
            syncControls()
            updateMarkedOnlyPill()
            view.window?.makeFirstResponder(imageView)
            controlVisibility.scheduleHide(.top, after: 1)
        }
        cornerBar.showBrowsingControls(Self.showToolbar)
        controller.mount { content in
            placeFileName(searchContent: content, animated: opening)
            controlVisibility.setZones(shownZones.union([.top]))
            syncControls()
        }
        refreshPhotoSearchScope()
        updateMarkedOnlyPill()
        return controller
    }

    private func refreshPhotoSearchScope(invalidate: Bool = false, preservingQuery: Bool = false) {
        guard let controller = photoSearchController, controller.isMounted else { return }
        if invalidate { photoSearchGeneration &+= 1 }
        controller.setCandidates(folder.photoSearchCandidates, folderID: folder.folderURL,
                                 generation: photoSearchGeneration, indexSource: folder.photoSearchIndexSource,
                                 preservingQuery: preservingQuery)
    }

    private func closePhotoSearchForTransition(keeping current: URL? = nil) {
        deferredPhotoSearchResults = nil
        frozenSelection = nil
        guard let controller = photoSearchController else { return }
        if let selection = photoSearchSelection {
            folder.setPhotoSearchMatches(nil, keeping: current ?? selection.current)
            photoSearchSelection = nil
        }
        controller.close()
        controller.setCandidates([], folderID: nil, generation: photoSearchGeneration)
    }

    private func applyPhotoSearchResults(_ urls: [URL]) {
        guard photoSearchController?.isMounted == true, folder.folderURL != nil, mainViewerActive, cleanup == nil else { return }
        let current = folder.current?.url
        if photoSearchProtectsCurrentEdit, let current, !urls.contains(current),
           folder.pairPartner(of: current).map(urls.contains) != true {
            deferredPhotoSearchResults = urls
            return
        }
        deferredPhotoSearchResults = nil
        let picked = stripPicked
        if photoSearchSelection == nil { photoSearchSelection = (current, picked, folder.count) }
        let unchanged = folder.count == urls.count && folder.items.elementsEqual(urls) { $0.url == $1 }
        if let delta = photoSearchController?.publicationDelta {
            folder.applySearchPublication(urls, delta: delta, keeping: current)
        } else {
            folder.setPhotoSearchMatches(urls, keeping: current)
        }
        if unchanged { return }
        reloadPhotoSearchProjection(previous: current, picked: picked)
    }

    private var photoSearchProtectsCurrentEdit: Bool {
        imageView.hasPendingRotation || imageView.isCropping || isStraightening || savingURL != nil || border != nil
    }

    private func resumePhotoSearchProjection() {
        guard deferredPhotoSearchResults != nil, !photoSearchProtectsCurrentEdit else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let urls = self.deferredPhotoSearchResults else { return }
            self.applyPhotoSearchResults(urls)
        }
    }

    private func restorePhotoSearchSelection() {
        deferredPhotoSearchResults = nil
        guard let selection = photoSearchSelection else { return }
        photoSearchSelection = nil
        let previous = folder.current?.url
        folder.setPhotoSearchMatches(nil, keeping: photoSearchProtectsCurrentEdit ? previous : selection.current)
        reloadPhotoSearchProjection(previous: previous, picked: selection.picked)
    }

    @objc private func photosDidOverwrite(_ note: Notification) {
        guard let urls = note.object as? [URL], let directory = folder.folderURL else { return }
        let changed = Set(urls.map(\.standardizedFileURL).filter { $0.deletingLastPathComponent().path == directory.path })
        guard !changed.isEmpty else { return }
        // 更新各窗口中原图和配对文件的版本，再让可见格子查缓存，避免迟到的旧解码重新命中。
        folder.noteOwnWrites(Array(changed))
        discardChangedSelection(changed)
        refreshGallery()
        prefetchedURLs.subtract(changed)
        loadVisibleFilmstripThumbs()
        guard let search = photoSearchController, search.isMounted, search.status != .idle else { return }
        let affectsSearch = folder.photoSearchCandidates.contains { url in
            changed.contains(url.standardizedFileURL)
                || folder.pairPartner(of: url).map { changed.contains($0.standardizedFileURL) } == true
        }
        if affectsSearch { refreshPhotoSearchScope(invalidate: true) }
    }

    private func reloadPhotoSearchProjection(previous: URL?, picked: [URL]) {
        defer { refreshGallery() }
        prefetchedURLs.removeAll()
        filmstrip.collectionView.reloadData()
        refreshFilmstripTimeline()
        if let current = folder.current?.url {
            emptyState.isHidden = true
            if current != previous { showImage(resetToFit: true) }
            else {
                syncFilmstripSelection()
                updateSmartCache()
            }
            if !picked.isEmpty {
                let indices = Set(picked.compactMap(folder.index(of:))).union([folder.index])
                filmstrip.collectionView.selectionIndexPaths = Set(indices.map { IndexPath(item: $0, section: 0) })
            }
            filmstrip.scrollTo(index: folder.index)
        } else {
            generation &+= 1
            endRapidPaging()
            decodeQueue.cancelAllOperations()
            draftQueue.cancelAllOperations()
            stopLivePhoto()
            liveMovie = nil
            video.clear()
            imageView.set(image: nil, resetToFit: true, isNew: true)
            filmstrip.collectionView.selectionIndexPaths = []
            exifPanel.clear(isVideo: false)
            scheduleLiveText(restart: true)
            emptyHint.stringValue = photoSearchSelection != nil
                ? L10n.t("photoSearch.noResults", "未找到匹配的照片")
                : L10n.t("ui.noMore", "文件夹里没有更多图片了")
            emptyState.isHidden = false
        }
        updateControlsPresence()
        updateMarkedOnlyPill()
        updateHUD()
    }

    /// 从工作台回来：这张就在当前列表里时直接翻过去，不重新读文件夹
    func show(photo url: URL) {
        guard mismatchSheet == nil else { return }
        let path = url.standardizedFileURL.path
        if let i = folder.items.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
            gallery.invalidate()
            exitCompare()
            if i != folder.index { goTo(i) }
        } else {
            open(url: url)
        }
    }

    /// 从访达多选几张一起打开（同一个文件夹）：打开第一张，并在缩略图栏里选中这几张，← → 只在它们之间翻
    func open(urls: [URL], prepared: FolderModel? = nil, prepareAsync: Bool = false) {
        guard mismatchSheet == nil else { return }
        guard let first = urls.first else { return }
        let want = Set(urls.map(\.standardizedFileURL))
        if prepareAsync, prepared == nil {
            pendingFolderSelection = want
            open(url: first, preferring: want, prepared: prepared, prepareAsync: prepareAsync)
            return
        }
        open(url: first, preferring: want, prepared: prepared, prepareAsync: prepareAsync)
        guard !gallery.active else { return }
        let idx = Set(want.compactMap { folder.index(of: $0) }).sorted()
        guard idx.count > 1 else { return }
        selectFilmstripItems(idx)
    }

    private func selectFilmstripItems(_ idx: [Int]) {
        resetSelectionReview()
        if !idx.contains(folder.index), let i = idx.first { goTo(i) }
        keepStripSelection = true
        filmstrip.collectionView.selectionIndexPaths = Set(idx.map { IndexPath(item: $0, section: 0) })
        keepStripSelection = false
        stripAnchor = nil
        updateRatingLabel()
        refreshExportControl()
        if idx.count > 1 { flash(L10n.f("msg.openedPicked", "已选中打开的 %d 张，← → 只在这几张里翻", idx.count), seconds: 2.5) }
    }

    static func prepareFolder(_ url: URL, preferring explicit: Set<URL>) -> FolderModel? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        let candidate = FolderModel(photoSearchIndex: .shared)
        guard candidate.open(url: url, preferring: explicit) else {
            candidate.closePhotoSearchIndexSource()
            return nil
        }
        return candidate
    }

    func open(url: URL, preferring explicit: Set<URL> = [], prepared: FolderModel? = nil,
              prepareAsync: Bool = false) {
        guard mismatchSheet == nil else { return }
        if ViewerWindowController.isPhotosPackage(url) {
            (view.window?.windowController as? ViewerWindowController)?.explainLibraryPackage()
            return
        }
        if prepareAsync, prepared == nil {
            pendingFolderOpen?.cancel()
            var work: DispatchWorkItem!
            work = DispatchWorkItem { [weak self] in
                let candidate = Self.prepareFolder(url, preferring: explicit)
                DispatchQueue.main.async {
                    guard let self, !work.isCancelled, self.pendingFolderOpen === work else {
                        candidate?.closePhotoSearchIndexSource()
                        return
                    }
                    self.pendingFolderOpen = nil
                    guard let candidate else { NSSound.beep(); return }
                    self.open(url: url, preferring: explicit, prepared: candidate)
                    if let selection = self.pendingFolderSelection {
                        self.pendingFolderSelection = nil
                        let indices = selection.compactMap { candidate.index(of: $0) }
                        if indices.count > 1 { self.selectFilmstripItems(indices) }
                    }
                }
            }
            pendingFolderOpen = work
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
            return
        }
        pendingFolderOpen?.cancel()
        pendingFolderOpen = nil
        pendingFolderSelection = nil
        // Stage a replacement before touching the live projection or closing its search session.
        var replacement = prepared
        if gallery.active {
            replacement = Self.prepareFolder(url, preferring: explicit)
            guard replacement != nil else { NSSound.beep(); return }
        }
        exifRequest.invalidate()
        exifPanel.endFolderSession()
        gallery.invalidate()
        closeCleanupForTransition()
        closePhotoSearchForTransition()
        exitCompare()
        #if FLIPIC_PRO
        contentSearchFolderWillChange()
        #endif
        prefetchedURLs.removeAll()
        generation += 1
        session.cancelRendering()
        endRapidPaging()
        #if FLIPIC_PRO
        filmDisplay.reset()
        filmUI.panel?.forgetThumbs()
        #endif
        folderGeneration += 1
        ratingCache.removeAll()
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        showFirstAfterResort = isDir.boolValue
        openedFile = !isDir.boolValue
        peekOnFirstImage = !isDir.boolValue && Self.openInPeek && !CommandLine.arguments.contains(where: { $0.hasPrefix("--") && !["--peekopentest", "--press-esc", "--press-next"].contains($0) })
        let slow = Volumes.isSlowStorage(url)
        currentFolderSlow = slow
        // 外接慢速机械盘最怕多线程抢磁头寻道：切单通道顺序读反而快 2–4 倍；内置 SSD 照旧并发拉满
        session.configure(slow: slow)
        // 外接慢盘双击单张图时，在列目录之前就先把这张图投进高优先级单车道，目录列完时图已在缓存里或快解好了
        if !isDir.boolValue, slow {
            let target = url.standardizedFileURL
            ExtDiskCache.shared.forgetRegistration(for: target)
            let px = previewPixelTarget
            prefetchQueue.addOperation { [loader] in
                _ = DiskIO.run(for: target, priority: .interactive) {
                    loader.preview(for: target, maxPixel: px, thumbnailStamp: FolderWatcher.stamp(of: target))
                }
            }
        }
        let ok: Bool
        if let replacement { session.install(replacement); ok = true }
        else { ok = folder.open(url: url, preferring: explicit) }
        if !ok && folder.listingFailed { return }
        resetMount()
        if ok { ExtDiskCache.shared.register(items: folder.allItems) }
        updateSortButtonTip()
        emptyState.isHidden = ok
        updateControlsPresence()
        if !ok {
            imageView.set(image: nil, resetToFit: true, isNew: true)
            refreshInspectOverlays()
            emptyHint.stringValue = L10n.t("ui.noImages", "这里没有可识别的图片文件")
        }
        filmstrip.collectionView.reloadData()
        refreshFilmstripTimeline()
        filmstrip.scrollTo(index: folder.index)
        recoveryScan?.cancel()
        recoveryScan = nil
        watchedDirectory = folder.folderURL.flatMap { RawFileSafety.FileIdentity(at: $0, directory: true) }
        watchedMount = folder.folderURL.flatMap { FolderMount(folder: $0, identity: watchedDirectory) }
        folderWatcher.watch(folder.folderURL)
        if ok, let dir = folder.folderURL { Recents.note(dir) }
        if ok {
            view.window?.makeFirstResponder(imageView)
            showImage(resetToFit: true)
            if slow && shown != .sharp {
                // 慢速盘首图还在解码：把后台缩略图预热和 EXIF 扫描延迟到首图清晰上屏后（或最多 1.5s 兜底），把全部 USB 带宽留给首图
                let gen = folderGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.folderGeneration == gen else { return }
                    self.pendingSlowBackground = nil
                    self.startFolderWarmup()
                    self.loadCaptureDatesIfNeeded()
                }
                pendingSlowBackground = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            } else {
                startFolderWarmup()
                loadCaptureDatesIfNeeded()
            }
            showCleanupHintIfNeeded()
            scheduleDefaultPrompt(for: isDir.boolValue ? nil : url)
            #if FLIPIC_PRO
            // 用过按内容查找的：闲下来后在后台先把这个文件夹分析好
            contentSearchFolderDidOpen()
            #endif
        } else {
            updateHUD()
        }
    }

    var previewPixelTarget: CGFloat {
        let scale = view.window?.backingScaleFactor ?? 2
        let b = view.bounds
        return min(max(max(b.width, b.height) * scale, 1024), 8192)
    }

    /// 加载管线：缓存命中直出 → 降采样预览秒开 → 放大到预览不够清晰时才解全分辨率。
    /// 未命中时先把手头最好的低清图（草图、胶片条缩略图）放上去，每按一下画面都跟着换，清晰图到了原位替换。
    /// 快速连翻（翻页比清晰预览解得快）时只解草图，停下来才解清晰图。
    /// 主线程只做缓存查询，文件 I/O 与解码全部在限流队列里
    func showImage(resetToFit: Bool, pairZoom: ZoomableImageView.ViewState? = nil, filmstripAlreadySelected: Bool = false) {
        guard !volumeOffline else { return }
        invalidateLUTSource()
        #if !FLIPIC_PRO
        eyeZoom.reset()
        beforeAfterComparison.close()
        #endif
        generation += 1
        imageView.stopAnimation()
        pendingPairZoom = pairZoom
        let gen = generation
        fullRequested = false
        shown = .none
        Straighten.releaseWarm()
        shownResetToFit = resetToFit
        let fast = fastStep
        fastStep = false
        scheduleLiveText(restart: true)
        guard let item = folder.current else { return }
        let url = item.url
        // 换图（或写回后重新载入）：裁剪、拉直和没保存的旋转都跟着新图清零，底部那条收起
        if imageView.isCropping { imageView.endCrop(apply: false) }
        rotationBar.showPending(false)
        // 「窗口」菜单里按文件名区分多个窗口（标题栏本身是隐藏的）；左上角也显示
        view.window?.title = url.lastPathComponent
        fileNameBar.label.stringValue = url.lastPathComponent
        updateLivePhoto(for: url)
        video.show(mainViewerActive && cleanup == nil ? url : nil)
        if currentIsVideo { suspendCanvasTools() }
        decodeQueue.cancelAllOperations()
        draftQueue.cancelAllOperations()
        updateHUD(); updateExifPanel()
        if !filmstripAlreadySelected { syncFilmstripSelection() }
        loadRating(for: url)
        updateMarkedOnlyPill()
        checkFormatMismatch(for: url, gen: gen)
        #if FLIPIC_PRO
        if beforeAfter != nil {
            endRapidPaging()
            updateSmartCache()
            reloadBeforeAfter()
            return
        }
        #endif

        let fitPx = previewPixelTarget
        let info = loader.cachedInfo(for: url)
        let sharpHit = info == nil ? nil : loader.cachedFull(for: url) ?? loader.cachedPreview(for: url, maxPixel: fitPx, stamp: item.thumbnailStamp)
        // 翻得快、清晰图又没备好，进入快速连翻；进去以后直到停下来都按快速连翻走
        if fast, sharpHit == nil || rapidPaging {
            rapidPaging = true
        } else if !fast {
            endRapidPaging()
        }

        if let info, let hit = sharpHit {
            fullRequested = loader.cachedFull(for: url) != nil
            shown = .sharp
            adopt(hit, logicalSize: info.pixelSize, resetToFit: resetToFit, isNew: true)
            if info.isAnimated && !gallery.active { imageView.startAnimatedPlayback(url: url) }
            if rapidPaging {
                updateSmartCache(prefetch: false)
                scheduleDrafts(includeCurrent: false)
                scheduleSettle()
            } else {
                updateSmartCache()
            }
            return
        }

        // 未命中：草图或胶片条缩略图先顶上去（按原图尺寸摆，清晰图来了不跳）
        if let info, !info.isAnimated {
            if let d = loader.cachedDraft(for: url, stamp: item.thumbnailStamp) {
                showDraft(d, level: .draft, info: info)
            } else if let t = loader.cachedThumb(for: url, stamp: item.thumbnailStamp) {
                showDraft(t, level: .thumb, info: info)
            }
        }
        if rapidPaging {
            updateSmartCache(prefetch: false)
            scheduleDrafts(includeCurrent: shown != .draft)
            scheduleSettle()
            return
        }
        // 正常翻页：草图和清晰图同时开解，草图先到先上；原图本来就不大时清晰图本身就快，不另出草图
        if shown == .none, info.map({ max($0.pixelSize.width, $0.pixelSize.height) > fitPx * 1.6 }) ?? true {
            enqueueDraft(item)
        }
        let op = enqueueSharp(url: url, gen: gen)
        updateSmartCache(after: op)
    }

    /// navigate / goTo 调用：记下这一步离上一步多久，判断是不是在快速连翻
    private func notePagingStep() {
        let now = CFAbsoluteTimeGetCurrent()
        stepInterval = now - lastStepAt
        lastStepAt = now
        // 停顿过（超过半秒）就重新开始算平均
        if stepInterval > 0.5 {
            stepIntervalAvg = 1
        } else {
            stepIntervalAvg = stepIntervalAvg > 0.5 ? stepInterval : stepIntervalAvg * 0.7 + stepInterval * 0.3
        }
        recentIntervals = Array((recentIntervals + [stepInterval]).suffix(4))
        // 比清晰预览解得还快（最多 150ms 一张）才算；默认按键重复（约 80~120ms）在快机上照常逐张出清晰图
        fastStep = stepInterval < min(0.15, max(sharpCost * 1.25, 0.06))
        #if FLIPIC_PRO
        // 按内容查找的后台分析给翻页让路
        ContentIndex.notePaging()
        #endif
    }

    private func endRapidPaging() {
        rapidPaging = false
        settleTimer?.cancel()
        settleTimer = nil
    }

    /// 主看图界面在用（不在并排对比、修图前后对比里）
    var mainViewerActive: Bool {
        #if FLIPIC_PRO
        if beforeAfter != nil { return false }
        #else
        if beforeAfterComparison.isActive { return false }
        #endif
        return compareView == nil
    }

    /// 屏幕尺寸的清晰预览，解完换到屏幕上（已有草图时原位替换）；
    /// 慢盘上走最高优先级 interactive 插队单车道，先 preview（单次打开同时写入 infoCache），不再多开一遍文件读 info
    @discardableResult
    private func enqueueSharp(url: URL, gen: Int) -> Operation {
        let loader = self.loader
        let fitPx = previewPixelTarget
        let stamp = folder.current?.thumbnailStamp
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            guard self?.generation == gen, op?.isCancelled == false else { return }
            let cached = loader.cachedPreview(for: url, maxPixel: fitPx, stamp: stamp) != nil
            let t0 = CFAbsoluteTimeGetCurrent()
            let res: (CGImage, ImageInfo)? = DiskIO.run(for: url, priority: .interactive,
                                                        isCancelled: { [weak self, weak op] in self?.generation != gen || op?.isCancelled == true }) {
                guard let pv = loader.preview(for: url, maxPixel: fitPx, thumbnailStamp: stamp),
                      let info = loader.cachedInfo(for: url) ?? loader.info(for: url) else { return nil }
                return (pv, info)
            }
            let cost = CFAbsoluteTimeGetCurrent() - t0
            BenchProbe.log("sharp decoded \(url.lastPathComponent) \(Int(cost * 1000))ms")
            DispatchQueue.main.async {
                guard let self, self.generation == gen, let (pv, info) = res else { return }
                if !cached { self.sharpCost = self.sharpCost * 0.7 + cost * 0.3 }
                self.showSharp(pv, info: info, url: url)
            }
        }
        decodeQueue.addOperation(op)
        return op
    }

    private func showSharp(_ image: CGImage, info: ImageInfo, url: URL) {
        guard shown != .sharp else { return }
        let first = shown == .none
        shown = .sharp
        adopt(image, logicalSize: info.pixelSize, resetToFit: first && shownResetToFit, isNew: first)
        // 动图：ImageIO 在主队列按帧时长驱动播放
        if info.isAnimated && !gallery.active { imageView.startAnimatedPlayback(url: url) }
    }

    /// 低清图上屏：第一次算换了新图（重置旋转、按住的缩放照常恢复），之后的更清楚的版本原位替换
    private func showDraft(_ image: CGImage, level: Shown, info: ImageInfo) {
        guard level.rawValue > shown.rawValue else { return }
        let first = shown == .none
        shown = level
        adopt(image, logicalSize: info.pixelSize, resetToFit: first && shownResetToFit, isNew: first, draft: true)
    }

    /// 解一张草图；解完时如果正好停在这张、屏幕上还没有更好的，就放上去
    private func enqueueDraft(_ photo: ImageItem) {
        let url = photo.url
        draftOps = draftOps.filter { $0.value.isExecuting || (!$0.value.isFinished && !$0.value.isCancelled) }
        if draftOps[url] != nil { return }
        let loader = self.loader
        let fitPx = previewPixelTarget
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let res: ((image: CGImage, sharp: Bool), ImageInfo) = DiskIO.run(for: url, priority: .interactive,
                                                                                   isCancelled: { [weak op] in op?.isCancelled == true }, {
                guard let d = loader.draft(for: url, previewPixel: fitPx, thumbnailStamp: photo.thumbnailStamp), let info = loader.cachedInfo(for: url) else { return nil }
                return (d, info)
            }) else { return }
            let (d, info) = res
            let cost = CFAbsoluteTimeGetCurrent() - t0
            BenchProbe.log("draft \(url.lastPathComponent) \(Int(cost * 1000))ms")
            DispatchQueue.main.async {
                guard let self else { return }
                if cost > 0.003, !d.sharp { self.draftCost = self.draftCost * 0.7 + cost * 0.3 }
                guard self.folder.current?.url == url, self.folder.current?.thumbnailStamp == photo.thumbnailStamp,
                      self.mainViewerActive else { return }
                if d.sharp {
                    self.showSharp(d.image, info: info, url: url)
                } else {
                    self.showDraft(d.image, level: .draft, info: info)
                }
            }
        }
        draftOps[url] = op
        draftQueue.addOperation(op)
    }

    /// 快速连翻：解浏览方向前方几张的草图；上一步排着没开始的已在 showImage 里取消。
    /// 从解完时才会翻到的那张开始：草图要 40ms、30ms 翻一张时从后面第 2 张起，弱机上草图 90ms 就从第 3、4 张起，
    /// 解当前这张等解完早翻过去了。翻得比草图慢时当前这张（还没有草图的话）排第一个
    private func scheduleDrafts(includeCurrent: Bool) {
        let i = folder.index, n = folder.count
        guard folder.items.indices.contains(i) else { return }
        let fitPx = previewPixelTarget
        let pace = max(stepIntervalAvg, 0.01)
        let lead = min(max(Int((draftCost / pace).rounded(.up)), 1), 6)
        var photos: [ImageItem] = includeCurrent && draftCost < pace ? [folder.items[i]] : []
        let dir = lastNavDirection >= 0 ? 1 : -1
        for step in lead..<(lead + CachePolicy.draftAhead) {
            let j = i + dir * step
            if !Self.wrapAround, !folder.items.indices.contains(j) { break }
            let photo = folder.items[((j % n) + n) % n]
            if photos.contains(where: { $0.url == photo.url }) ||
                loader.cachedDraft(for: photo.url, stamp: photo.thumbnailStamp) != nil ||
                loader.cachedPreview(for: photo.url, maxPixel: fitPx, stamp: photo.thumbnailStamp) != nil { continue }
            photos.append(photo)
        }
        for photo in photos { enqueueDraft(photo) }
    }

    /// 停下来（一段时间没有下一步）：先解当前这张的清晰图，解完再按浏览方向预取邻居。
    /// 等多久跟着翻页节奏走：按键重复 30ms 时等 65ms 左右，最多 150ms；刚隔了一段长的就按它多等一点
    private func scheduleSettle() {
        settleTimer?.cancel()
        let gen = generation
        // 严格定时：普通 asyncAfter 在窗口不在最前、或系统省电时会被合并推迟上百毫秒
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            BenchProbe.log("settle")
            self.endRapidPaging()
            guard self.mainViewerActive, let url = self.folder.current?.url else { return }
            if self.shown == .sharp {
                self.updateSmartCache()
            } else {
                self.updateSmartCache(after: self.enqueueSharp(url: url, gen: gen))
            }
        }
        settleTimer = timer
        let wait = min(max(stepIntervalAvg * 2.2, (recentIntervals.max() ?? 0) * 1.15, 0.06), 0.15)
        BenchProbe.log(String(format: "settle in %.0fms lead=%.0fms/%.0fms", wait * 1000, draftCost * 1000, stepIntervalAvg * 1000))
        timer.schedule(deadline: .now() + wait, leeway: .milliseconds(2))
        timer.resume()
    }

    @objc private func appDidBecomeActive(_ note: Notification) { requestFolderScan() }

    /// 翻到视频或离开视频：照片工具栏和视频控制条换位置，可见状态跟着当前的控件显隐走
    private func videoActiveChanged() {
        // 开始播放：还没解完的前后预取先撤掉，别和视频抢盘（翻页时会重新排）
        if video.isPlaying { prefetchQueue.cancelAllOperations() }
        let showTools = bottomShown && Self.showToolbar
        toolbarView.isHidden = video.isActive || !showTools
        toolbarView.alphaValue = toolbarView.isHidden ? 0 : 1
        video.bar.isHidden = !video.isActive || !bottomShown
        video.bar.alphaValue = video.bar.isHidden ? 0 : 1
    }

    /// 看视频时：回车播放 / 暂停，⇧← ⇧→ 快退快进 5 秒；旋转、放大到眼睛、识别文字这些只对照片有用的键不响应
    private func handleVideoKey(_ event: NSEvent) -> Bool {
        guard currentIsVideo, mainViewerActive else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // where 只约束 case 里最后一个模式，按键和修饰键分开判断
        let code = event.keyCode
        if (code == 36 || code == 76), mods.isEmpty {
            if !event.isARepeat { video.toggle() }
            return true
        }
        if (code == 123 || code == 124), mods == .shift {
            video.seek(by: code == 123 ? -5 : 5)
            return true
        }
        switch Shortcuts.action(for: event) {
        case .rotateCW, .rotateCCW, .straighten, .border, .zoomEye, .copyText, .saveRotation: return true
        default: return false
        }
    }

    #if DEBUG
    var debugBeforeFolderScan: (() -> Void)?
    var debugAfterFolderScan: (() -> Void)?
    var debugBeforeRenameScanApply: (() -> Void)?
    private var debugWorkers = 0
    var debugScanningFolder: Bool { debugWorkers > 0 }
    private(set) var debugScanApplyMS = 0.0
    func debugStopFolderWatcher() { folderWatcher.stop() }
    #endif

    // Explicit file operations may need the updated list before returning. Invalidate an older worker.
    func folderDidChange(removing: Bool = false) {
        guard let url = folder.folderURL else { return }
        let changes = session.scanImmediately(in: url)
        applyFolderScan(changes, confirmed: removing ? changes.missing : [])
    }

    // A burst during a scan requires just one more full enumeration, even if paths were dropped.
    func requestFolderScan(eventPaths: [String]? = nil, retry: Bool = true) {
        guard !volumeOffline else { return }
        guard let url = folder.folderURL else { return }
        guard let (number, confirmed) = session.beginScan() else { return }
        let generation = folderGeneration, revision = folder.membershipRevision
        let items = folder.allItems
        let writes = FolderWatcher.ownWriteRevision(in: url)
        #if DEBUG
        debugWorkers += 1
        let before = debugBeforeFolderScan, after = debugAfterFolderScan
        #endif
        DispatchQueue.global(qos: .utility).async { [weak self] in
            #if DEBUG
            before?()
            #endif
            let changes = FolderModel.scan(folderURL: url, knownItems: items, eventPaths: eventPaths)
            #if DEBUG
            after?()
            #endif
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                #if DEBUG
                self.debugWorkers -= 1
                #endif
                guard self.folderGeneration == generation else { return }
                let current = self.folder.folderURL == url && self.folder.membershipRevision == revision &&
                    FolderWatcher.ownWriteRevision(in: url) == writes
                switch self.session.finishScan(number, confirmed: confirmed, current: current) {
                case .retry: self.requestFolderScan(); return
                case .discard: return
                case .apply: break
                }
                #if DEBUG
                let start = ProcessInfo.processInfo.systemUptime
                #endif
                self.applyFolderScan(changes, confirmed: confirmed)
                if changes.listingFailed && retry {
                    self.session.pendingScanRetry?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, self.folderGeneration == generation, self.folder.folderURL == url else { return }
                        self.requestFolderScan(retry: false)
                    }
                    self.session.pendingScanRetry = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
                }
                #if DEBUG
                self.debugScanApplyMS = (ProcessInfo.processInfo.systemUptime - start) * 1000
                #endif
            }
        }
    }

    private func evictScannedFile(_ url: URL, volume: VolumeInfo?) {
        loader.evictFromMemory(url: url)
        if currentFolderSlow { ExtDiskCache.shared.invalidateRegistration(for: url, volume: volume) }
        else { ExtDiskCache.shared.forgetRegistration(for: url) }
        prefetchedURLs.remove(url)
    }

    private func applyFolderScan(_ changes: FolderModel.DiskChanges, confirmed: Set<URL>) {
        if repairWriting { return }
        if recoveryScan != nil || Trash.busy { scheduleRecoveryScan(); return }
        if changes.sidecars != nil { session.awaitingRemovalConfirmation = changes.missing }
        defer {
            if gallery.active && (!changes.stamps.isEmpty || !changes.added.isEmpty || !changes.folded.isEmpty ||
                                  !changes.missing.isDisjoint(with: confirmed)) { refreshGallery() }
        }
        if changes.listingFailed || !changes.added.isEmpty || !changes.missing.isEmpty ||
            !changes.changed.isEmpty || !changes.folded.isEmpty || !changes.replacements.isEmpty {
            cleanup?.invalidate()
        }
        // Evict using the previous registration, then publish the new version before any UI reload.
        for url in changes.changed { evictScannedFile(url, volume: changes.volume) }
        if !changes.replacements.isEmpty {
            ratingRevision &+= 1
            for url in changes.replacements.keys { ratingCache[url] = nil }
        }
        invalidatePendingMarks(for: Set(changes.changed))
        folder.applyStamps(changes.stamps, replacements: changes.replacements)
        if !changes.stamps.isEmpty { discardChangedSelection(Set(changes.stamps.keys)) }
        if !changes.stamps.isEmpty {
            ExtDiskCache.shared.register(stamps: changes.stamps.map { ($0.key, $0.value) }, volumeKey: changes.volume?.previewCacheKey)
        }
        syncFolderWithDisk(changes, confirmed: confirmed)
        reloadChangedFiles(changes.changed)
    }

    /// 别处新放进来的照片加进列表和缩略图栏，删掉、改名走的拿掉；当前这张还在就停在它上面。
    /// 并排对比、清理模式里先不动，回到看图时（切回来、下次有变化）再对
    private func syncFolderWithDisk(_ r: FolderModel.DiskChanges, confirmed: Set<URL>) {
        #if FLIPIC_PRO
        guard mainViewerActive, cleanup == nil || cleanup?.stale == true else { return }
        #else
        guard compareView == nil, cleanup == nil || cleanup?.stale == true else { return }
        #endif
        guard r.sidecars != nil || !r.changed.isEmpty else { return }
        if r.sidecars != nil {
            session.pendingScanRetry?.cancel()
            session.pendingRemovalCheck?.cancel()
            // Confirm only the files that were already missing when the delay started.
            let missing = r.missing.subtracting(confirmed)
            if !missing.isEmpty {
                let generation = folderGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.folderGeneration == generation else { return }
                    self.session.removalCandidates = missing
                    self.requestFolderScan()
                }
                session.pendingRemovalCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            }
        }
        let removed = r.folded.union(r.missing.intersection(confirmed))
        let replaced = r.replaced
        guard !r.added.isEmpty || !removed.isEmpty || !replaced.isEmpty else {
            folder.applyMembership(r, removing: [])
            return
        }
        let before = folder.current?.url
        let wasEmpty = folder.count == 0
        let picked = Set(stripPicked).subtracting(replaced)
        let anchor = stripAnchor.flatMap { folder.items.indices.contains($0) ? folder.items[$0].url : nil }
        let viewport = filmstrip.leadingVisibleItem().flatMap { position -> (URL, CGFloat)? in
            guard folder.items.indices.contains(position.index) else { return nil }
            return (folder.items[position.index].url, position.offset)
        }
        if !r.added.isEmpty { ExtDiskCache.shared.register(items: r.added, volumeKey: r.volume?.previewCacheKey) }
        folder.applyMembership(r, removing: removed)
        let invalid = removed.union(replaced)
        if var saved = photoSearchSelection {
            saved.picked.removeAll(where: invalid.contains)
            if let current = saved.current, invalid.contains(current) { saved.current = saved.picked.first }
            photoSearchSelection = saved
        }
        refreshPhotoSearchScope(invalidate: !replaced.isEmpty, preservingQuery: true)
        let selection = selectionPaths(for: picked.subtracting(removed))
        if let first = selection.min(), !selection.contains(IndexPath(item: folder.index, section: 0)) {
            folder.jump(to: first.item)
        }
        for u in removed { evictScannedFile(u, volume: r.volume) }
        filmstrip.collectionView.reloadData()
        refreshFilmstripTimeline()
        if folder.count == 0 {
            #if !FLIPIC_PRO
            beforeAfterComparison.close()
            #endif
            imageView.set(image: nil, resetToFit: true, isNew: true)
            emptyState.isHidden = false
            emptyHint.stringValue = L10n.t("ui.noMore", "文件夹里没有更多图片了")
            updateControlsPresence()
            updateHUD()
        } else if wasEmpty || folder.current?.url != before {
            emptyState.isHidden = true
            updateControlsPresence()
            showImage(resetToFit: true)
            filmstrip.scrollTo(index: folder.index)
        } else {
            updateMarkedOnlyPill()
            updateHUD()
        }
        let cv = filmstrip.collectionView
        cv.selectionIndexPaths = selection.isEmpty && folder.current != nil && !needsReselection
            ? [IndexPath(item: folder.index, section: 0)] : selection
        stripAnchor = anchor.flatMap { invalid.contains($0) ? nil : folder.index(of: $0) }
        if let (url, offset) = viewport, let index = folder.index(of: url), !invalid.contains(url) {
            cv.layoutSubtreeIfNeeded()
            if let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
                filmstrip.cancelCentering()
                filmstrip.restoreViewport(frame.minX + offset, for: folder.index)
            }
        }
        updateRatingLabel()
        refreshExportControl()
    }

    private func selectionPaths(for urls: Set<URL>) -> Set<IndexPath> {
        guard !urls.isEmpty else { return [] }
        return Set(folder.items.enumerated().compactMap { index, item in
            let matches = urls.contains(item.url) || folder.pairPartner(of: item.url).map(urls.contains) == true
            return matches ? IndexPath(item: index, section: 0) : nil
        })
    }

    /// 文件夹里有照片被别的软件改过：清掉旧缓存、刷新缩略图；正在看的这张原地换成新的，缩放和位置不动
    private func reloadChangedFiles(_ changed: [URL]) {
        guard !changed.isEmpty else { return }
        refreshPhotoSearchScope(invalidate: true)
        #if FLIPIC_PRO
        for u in changed { FilmCache.shared.invalidate(path: u.standardizedFileURL.path) }
        #endif
        let changedURLs = Set(changed)
        // reloadItems can clear a multi-selection. Rebind visible cells by version instead.
        loadVisibleFilmstripThumbs()
        guard let url = folder.current?.url, changedURLs.contains(url) else { return }
        guard mainViewerActive else { showImage(resetToFit: false); return }
        invalidateLUTSource()
        // 直接解全分辨率：放大着看的时候不用再等一轮
        generation += 1
        let gen = generation
        fullRequested = true
        let loader = self.loader
        let op = BlockOperation()
        fullResolutionOperation?.cancel()
        fullResolutionOperation = op
        op.addExecutionBlock { [weak self, weak op] in
            guard self?.generation == gen, op?.isCancelled == false else { return }
            let result: (info: ImageInfo, full: CGImage?)? = DiskIO.run(
                for: url, priority: .interactive,
                isCancelled: { [weak self, weak op] in self?.generation != gen || op?.isCancelled == true }) {
                    guard let info = loader.info(for: url), op?.isCancelled == false else { return nil }
                    return (info, info.isAnimated ? nil : loader.fullImage(for: url))
            }
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.fullResolutionOperation === op else { return }
                guard let result, let full = result.full else {
                    self.fullResolutionOperation = nil
                    self.showImage(resetToFit: false)
                    return
                }
                // 动图走原来的播放流程
                self.shown = .sharp
                self.adopt(full, logicalSize: result.info.pixelSize, resetToFit: false, isNew: false)
                self.updateExifPanel()
                self.loadRating(for: url)
                self.fullResolutionOperation = nil
            }
        }
        decodeQueue.addOperation(op)
    }

    /// 由视图在放大超过预览分辨率时触发：后台解码全分辨率并原位替换
    private func loadFullResolution() {
        guard !fullRequested, let url = folder.current?.url else { return }
        fullRequested = true
        let gen = generation
        let loader = self.loader
        let op = BlockOperation()
        fullResolutionOperation?.cancel()
        fullResolutionOperation = op
        op.addExecutionBlock { [weak self, weak op] in
            guard self?.generation == gen, op?.isCancelled == false else { return }
            let result: (info: ImageInfo, full: CGImage?)? = DiskIO.run(
                for: url, priority: .interactive,
                isCancelled: { [weak self, weak op] in self?.generation != gen || op?.isCancelled == true }) {
                    guard let info = loader.info(for: url), op?.isCancelled == false else { return nil }
                    return (info, loader.fullImage(for: url))
            }
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.fullResolutionOperation === op else { return }
                guard let result, let full = result.full else {
                    self.fullResolutionOperation = nil
                    return
                }
                self.shown = .sharp
                self.adopt(full, logicalSize: result.info.pixelSize, resetToFit: false, isNew: false)
                self.fullResolutionOperation = nil
            }
        }
        decodeQueue.addOperation(op)
    }

    private func adopt(_ image: CGImage, logicalSize: CGSize, resetToFit: Bool, isNew: Bool, draft: Bool = false) {
        #if FLIPIC_PRO
        // 胶片滤镜开着：套过的图才上屏（缓存、当场渲、或后台渲完再上），见 FilmDisplay
        if filmDisplay.intercept(image, logicalSize: logicalSize, resetToFit: resetToFit, isNew: isNew, draft: draft) { return }
        #endif
        adoptDisplay(image, logicalSize: logicalSize, resetToFit: resetToFit, isNew: isNew, draft: draft)
    }

    /// 要显示的图（套没套胶片都一样）上屏：逻辑尺寸、缩放、预览窗口、信息都在这里跟上
    func adoptDisplay(_ image: CGImage, logicalSize: CGSize, resetToFit: Bool, isNew: Bool, draft: Bool = false) {
        folder.setCurrentPixelSize(logicalSize)
        lutSourceURL = folder.current?.url
        imageView.set(image: image, logicalSize: logicalSize, resetToFit: resetToFit, isNew: isNew, draft: draft)
        refreshModeControls()
        if isNew {
            BenchProbe.adopted()
            #if DEBUG
            soakAdopted?()
            #endif
            resumePhotoSearchProjection()
        } else if !draft { BenchProbe.fullWidth = image.width }
        if !draft { BenchProbe.sharpShown() }
        if !draft {
            scheduleLiveText()
            if let work = pendingSlowBackground {
                work.cancel()
                pendingSlowBackground = nil
                DispatchQueue.main.async { [weak self] in
                    self?.startFolderWarmup()
                    self?.loadCaptureDatesIfNeeded()
                }
            }
        }
        if !draft || isNew { refreshInspectOverlays() }
        #if FLIPIC_PRO
        // 贴合预览里窗口随照片变形，放大倍数是相对旧窗口算的，搬到新窗口上会一次比一次小；预览中翻页一律回到适应窗口
        if isNew { if peekSaved == nil { restoreZoomAfterPaging() } else { pendingPageZoom = nil } }
        #endif
        if isNew, peekSaved != nil { wrapWindowToImage(keepingCurrent: Self.peekKeepsPosition) }
        if isNew, let state = pendingPairZoom {
            pendingPairZoom = nil
            imageView.applyViewState(state)
        }
        if isNew, peekOnFirstImage {
            peekOnFirstImage = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.peekSaved == nil else { return }
                self.imageView.enterPeek()
                self.peekFromOpen = self.peekSaved != nil
            }
        }
        updateHUD()
    }

    var canInspectCanvas: Bool {
        mainViewerActive && !gallery.active && cleanup == nil && folder.current != nil && !currentIsVideo &&
        border == nil && !imageView.isHiddenOrHasHiddenAncestor
    }

    var canAddBorder: Bool { canEnter(.crop) }

    private var canUseLUTPanel: Bool {
        canInspectCanvas && !imageView.isAnimated
    }

    func suspendCanvasTools() {
        _ = viewerLUT.closeIfVisible()
        clearLUTPreview()
        refreshInspectOverlays()
    }

    func resumeCanvasTools() {
        guard canInspectCanvas else { return }
        refreshInspectOverlays()
        refreshLUTPreview()
    }

    @objc func toggleLUTPanel(_ sender: Any?) {
        if viewerLUT.closeIfVisible() { return }
        guard canUseLUTPanel, let parent = view.window, parent.attachedSheet == nil else { return }
        viewerLUT.show(in: parent, sender: sender) { panel in
            panel.onChange = { [weak self] selection in
                guard let self, self.canUseLUTPanel else { return }
                self.setViewerLUT(selection)
            }
            panel.onSelectionFailure = { [weak self] in self?.clearLUTPreview() }
        }
    }

    private func closeLUTPreview() {
        if let panel = viewerLUT.panel { panel.clearSelection() } else { setViewerLUT(nil) }
        view.window?.makeFirstResponder(imageView)
    }

    @discardableResult
    func setViewerLUT(_ selection: EpiczLUTPanel.Selection?) -> Task<Void, Never>? {
        viewerLUT.selection = selection
        return refreshLUTPreview()
    }

    var activeExportLUT: EpiczLUTReference? {
        canUseLUTPanel ? viewerLUT.inheritedLUT : nil
    }

    var exportLook: (lut: EpiczLUTReference?, blocked: String?) {
        (activeExportLUT, mainViewerActive ? viewerLUT.panel?.exportBlockReason : nil)
    }

    private func clearLUTPreview() {
        viewerLUT.preview.cancel()
        if let source = imageView.unfilteredDisplayImage { imageView.setLUTPreview(nil, for: source) }
    }

    private func invalidateLUTSource() {
        lutSourceURL = nil
        lutSourceRevision = UUID()
        clearLUTPreview()
    }

    @discardableResult
    private func refreshLUTPreview() -> Task<Void, Never>? {
        guard let selection = viewerLUT.selection, selection.intensity > 0, viewerLUT.panel?.exportBlockReason == nil,
              let url = lutSourceURL, folder.current?.url == url, canUseLUTPanel,
              loader.cachedInfo(for: url)?.isAnimated != true, !imageView.isShowingDraft,
              let source = imageView.unfilteredDisplayImage else {
            clearLUTPreview()
            return nil
        }
        let cropping = imageView.isCropping
        let input = EpiczLUTRendering.ViewerSource(url: url, revision: lutSourceRevision, turns: imageView.rotationTurns,
                                                  degrees: cropping ? 0 : imageView.fineDegrees,
                                                  crop: cropping ? nil : imageView.cropSpec,
                                                  displayLongEdge: max(source.width, source.height), displayProfile: source.colorSpace)
        return viewerLUT.preview.request(source: input, selection: selection) { [weak self] result in
            guard let self, self.lutSourceURL == url, self.folder.current?.url == url,
                  self.lutSourceRevision == input.revision, self.canUseLUTPanel,
                  self.imageView.unfilteredDisplayImage === source else { return }
            switch result {
            case .success(let image):
                self.imageView.setLUTPreview(image, for: source, intensity: selection.intensity)
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                self.imageView.setLUTPreview(nil, for: source)
                let failure = ExportPreviewFailure.viewer(error)
                let name = failure.stage == .filter ? selection.asset.name : url.lastPathComponent
                self.flash("\(failure.localizedDescription) · \(name)")
            }
        }
    }

    #if DEBUG
    /// --selftest 自检：验证左右箭头的命中测试与点击动作（仅诊断用）
    func runSelfTest() {
        NSLog("SELFTEST locale=%@ menu.open=%@", Bundle.main.preferredLocalizations.first ?? "?",
              L10n.t("menu.open", "打开…"))
        let p = CGPoint(x: 34, y: view.bounds.midY)
        let hit = view.hitTest(p)
        NSLog("SELFTEST hitTest(\(p.x), \(p.y)) -> \(String(describing: type(of: hit)))")
        if let hit {
            NSLog("SELFTEST hit frame=\(hit.frame) hidden=\(hit.isHidden) alpha=\(hit.alphaValue)")
        }
        NSLog("SELFTEST prevContainer frame=\(prevArrowContainer.frame) hidden=\(prevArrowContainer.isHidden)")
        NSLog("SELFTEST prevButton frame=\(pagingControls.previous.button.frame) hidden=\(pagingControls.previous.button.isHidden)")
        if let button = hit as? NSButton {
            button.performClick(nil)
            NSLog("SELFTEST performClick 完成")
        } else {
            NSLog("SELFTEST 命中的不是按钮！")
        }
        // 导出面板 + 预估大小链路自检
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.exportAs(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            NSLog("SELFTEST estimate=\(self?.exportEstimateLabel?.stringValue ?? "?")")
            if let panel = self?.exportSavePanel, let sheetParent = panel.sheetParent {
                sheetParent.endSheet(panel)
            }
        }
        // 动图播放链路自检
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) { [weak self] in
            self?.open(url: URL(fileURLWithPath: "/tmp/photoview-anim"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            NSLog("SELFTEST animation animated=\(self?.imageView.isAnimated ?? false) size=\(Int(self?.imageView.pixelSize.width ?? 0))x\(Int(self?.imageView.pixelSize.height ?? 0))")
        }
    }
    #endif

    var debugZoomState: String { imageView.fitDiagnostics }
    var debugHasImage: Bool { imageView.debugHasImage }
    var debugShownLevel: String {
        let px = imageView.debugImage.map { "\($0.width)x\($0.height)" } ?? "-"
        return "\(shown) \(px) of \(Int(imageView.pixelSize.width))x\(Int(imageView.pixelSize.height)) \(folder.current?.url.lastPathComponent ?? "")"
    }

    private enum Transition { case page, crop, compare, beforeAfter, cleanup, slideshow, peek, gallery }
    private enum Eligibility { case allowed, resolveRotation, finishTool, unavailable }

    private var canRotateCanvas: Bool {
        mainViewerActive && !gallery.active && !slideshowActive && !isPeeking && !currentIsVideo &&
        cleanup == nil && border == nil && !rotationPromptOpen && savingURL == nil && view.window?.attachedSheet == nil
    }

    private func eligibility(_ transition: Transition) -> Eligibility {
        guard let window = view.window, window.attachedSheet == nil, !rotationPromptOpen,
              !gallery.active,
              cleanup == nil || transition == .page else { return .unavailable }
        if isStraightening || border != nil { return .finishTool }
        if transition == .page, let savingURL, savingURL == folder.current?.url { return .resolveRotation }
        // A batch rename captures its own targets and reconciles later selections by URL.
        // Never start a rotation save against a path that may be moving.
        let canPageDuringRename = transition == .page && batchRenameRunning && !imageView.hasPendingRotation
        guard savingURL == nil, !isProcessing || canPageDuringRename else { return .unavailable }
        guard folder.current != nil || transition == .cleanup && folder.folderURL != nil else { return .unavailable }
        switch transition {
        case .crop:
            return canRotateCanvas && imageView.canStraighten && !imageView.isHiddenOrHasHiddenAncestor ? .allowed : .unavailable
        case .compare, .slideshow:
            guard folder.count >= 2 else { return .unavailable }
        case .beforeAfter:
            guard mainViewerActive, !currentIsVideo else { return .unavailable }
        case .gallery, .peek:
            guard mainViewerActive, !slideshowActive, !isPeeking else { return .unavailable }
        case .page:
            guard mainViewerActive else { return .unavailable }
        case .cleanup:
            guard folder.folderURL != nil else { return .unavailable }
        }
        return imageView.hasPendingRotation && rotationJustSaved != folder.current?.url ? .resolveRotation : .allowed
    }

    private func canEnter(_ transition: Transition) -> Bool {
        switch eligibility(transition) {
        case .allowed, .resolveRotation: return true
        case .finishTool, .unavailable: return false
        }
    }

    func refreshModeControls() {
        guard isViewLoaded, view.window != nil else { return }
        for button in toolbarView.browseButtons {
            switch button.action {
            case #selector(straighten(_:)): button.isEnabled = canEnter(.crop)
            case #selector(toggleSlideshow(_:)): button.isEnabled = slideshowActive || canEnter(.slideshow)
            case #selector(toggleThumbnailGallery(_:)): button.isEnabled = gallery.active || canEnter(.gallery)
            default: break
            }
        }
    }

    // Never run the rotation guard on a live crop. It commits geometry when used for window exit.
    private func holdTransition(_ transition: Transition, resume: @escaping (ViewerViewController) -> Void) -> Bool {
        switch eligibility(transition) {
        case .allowed: return false
        case .unavailable: return true
        case .finishTool:
            flash(L10n.t("guide.finishFolderEdit", "在文件夹中切换照片或模式前，请先完成或取消裁剪、加边框操作。"))
            return true
        case .resolveRotation: break
        }
        guard let current = folder.current, let window = view.window else { return true }
        guard let source = Straighten.SaveSource(current.url),
              savingURL == current.url || current.thumbnailStamp == FolderWatcher.stamp(of: current.url) else {
            flash(L10n.t("mm.retry", "窗口或文件已变化，请重新检查文件夹。"))
            return true
        }
        let generation = folderGeneration
        let items = folder.items
        let selection = filmstrip.collectionView.selectionIndexPaths
        let anchor = stripAnchor
        var consumed = false
        return holdForUnsavedRotation(forcePrompt: true) { [weak self, weak window] in
            guard !consumed else { return }
            consumed = true
            guard let self, let window, self.view.window === window, window.contentViewController === self,
                  self.folderGeneration == generation, self.folder.current?.url == current.url,
                  self.eligibility(transition) == .allowed,
                  source.stillMatches || (self.savedRotationStamp != nil && self.savedRotationStamp == FolderWatcher.stamp(of: current.url)) else { return }
            if transition != .page {
                guard self.stripAnchor == anchor, self.filmstrip.collectionView.selectionIndexPaths == selection,
                      self.folder.count == items.count, zip(self.folder.items, items).allSatisfy({ new, old in
                          new.url == old.url && (old.url == current.url || new.thumbnailStamp == old.thumbnailStamp)
                      }), selection.allSatisfy({ path in
                          guard items.indices.contains(path.item) else { return false }
                          let item = items[path.item]
                          return item.url == current.url || item.thumbnailStamp == FolderWatcher.stamp(of: item.url)
                      }) else { return }
            }
            resume(self)
        }
    }

    func navigate(_ delta: Int, bounceAtBoundary: Bool = true) {
        guard !volumeOffline else { return }
        guard delta != 0, folder.count > 0 else { return }
        if eligibility(.page) == .resolveRotation {
            let selected = filmstrip.collectionView.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) }
            let index = selected.count > 1 ? FilmstripSelectionRules.next(in: selected, displayed: folder.index, delta: delta, wrap: Self.wrapAround)
                : (folder.index + delta + folder.count) % folder.count
            guard let index, folder.items.indices.contains(index) else { return }
            let target = folder.items[index]
            let selection = filmstrip.collectionView.selectionIndexPaths
            if holdTransition(.page, resume: { viewer in
                guard viewer.folder.index(of: target.url) == index, viewer.filmstrip.collectionView.selectionIndexPaths == selection,
                      target.thumbnailStamp == FolderWatcher.stamp(of: target.url) else { return }
                viewer.navigate(delta, bounceAtBoundary: bounceAtBoundary)
            }) { return }
        } else if !canEnter(.page) { return }
        // 缩略图栏里 ⌘ / ⇧ 多选了几张：← → 只在选中的这几张之间跳，多选保留（挑片时对比用）
        if !advancingSlideshow, navigateWithinPicked(delta, bounceAtBoundary: bounceAtBoundary) { return }
        // 手动翻页不带幻灯片的渐变
        if !advancingSlideshow { imageView.pendingFadeDuration = nil }
        if BenchProbe.traceNav { NSLog("TRACE navigate delta=%d slideshow=%d from=%d", delta, advancingSlideshow ? 1 : 0, folder.index) }
        if CommandLine.arguments.contains("--selftest") {
            NSLog("SELFTEST navigate delta=\(delta) index \(folder.index) ->")
        }
        // 挑片时按住方向键一路翻，到头了不能悄悄绕回第一张，不然会把挑过的又挑一遍
        if !advancingSlideshow, !Self.wrapAround, folder.count > 0, !(0..<folder.count).contains(folder.index + delta) {
            showBoundaryFeedback(delta, bounce: bounceAtBoundary)
            return
        }
        lastNavDirection = delta
        showFirstAfterResort = false
        notePagingStep()
        #if FLIPIC_PRO
        rememberZoomForPaging()
        #endif
        let before = folder.index
        folder.go(delta)
        if folder.index != before { resetSelectionReview() }
        showImage(resetToFit: false)
    }

    /// 多选时翻页：跳到上一张 / 下一张选中的。返回 false 表示没在多选，照常翻页
    private func navigateWithinPicked(_ delta: Int, bounceAtBoundary: Bool) -> Bool {
        guard cleanup == nil, compareView == nil, delta != 0 else { return false }
        let picked = filmstrip.collectionView.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) }.sorted()
        guard picked.count > 1 else { return false }
        let cur = folder.index
        let target = FilmstripSelectionRules.next(in: picked, displayed: cur, delta: delta, wrap: Self.wrapAround)
        guard let target else {
            if bounceAtBoundary { imageView.bounce(direction: delta) }
            flashPagingHint(.boundary(forward: delta > 0, picked: true))
            return true
        }
        lastNavDirection = delta
        showFirstAfterResort = false
        notePagingStep()
        #if FLIPIC_PRO
        rememberZoomForPaging()
        #endif
        keepStripSelection = true
        folder.jump(to: target)
        showImage(resetToFit: false)
        keepStripSelection = false
        if let pos = picked.firstIndex(of: target) {
            flashPagingHint(.pickedPosition(pos + 1, of: picked.count))
        }
        if CommandLine.arguments.contains("--multiselecttest") { NSLog("MULTI picked-nav delta=%d -> %d sel=%d", delta, target, picked.count) }
        return true
    }

    func goTo(_ index: Int) {
        guard folder.items.indices.contains(index), index != folder.index else { return }
        let target = folder.items[index]
        if holdTransition(.page, resume: { viewer in
            guard let index = viewer.folder.index(of: target.url), target.thumbnailStamp == FolderWatcher.stamp(of: target.url) else { return }
            viewer.goTo(index)
        }) { return }
        resetSelectionReview()
        lastNavDirection = index >= folder.index ? 1 : -1
        showFirstAfterResort = false
        notePagingStep()
        folder.jump(to: index)
        showImage(resetToFit: false)
    }

    @objc func toggleRawJPEGMerge(_ sender: Any?) {
        FolderModel.mergeRawJPEG.toggle()
        SettingsWindowController.notify(.mergeRawJPEG)
    }

    private var canSwitchRawJPEG: Bool {
        guard mainViewerActive, cleanup == nil, !isProcessing, let url = folder.current?.url else { return false }
        return folder.pairPartner(of: url) != nil
    }

    @objc func switchRawJPEGMember(_ sender: Any?) {
        guard canSwitchRawJPEG, let url = folder.current?.url, let partner = folder.pairPartner(of: url) else { return }
        let target = Straighten.SaveSource(partner)
        if holdTransition(.page, resume: { viewer in
            guard target?.stillMatches == true, viewer.folder.pairPartner(of: url) == partner else { return }
            viewer.showOtherRawJPEGMember()
        }) { return }
        showOtherRawJPEGMember()
    }

    private func showOtherRawJPEGMember() {
        guard canSwitchRawJPEG, let previous = folder.current?.url, let next = folder.pairPartner(of: previous),
              folder.switchPairMember() else { return }
        photoSearchController?.replaceCandidateRepresentative(previous, with: next)
        showFirstAfterResort = false
        let zoom = pendingPairZoom ?? imageView.viewState
        let selection = filmstrip.collectionView.selectionIndexPaths
        let row = IndexPath(item: folder.index, section: 0)
        filmstrip.collectionView.reloadItems(at: [row])
        filmstrip.collectionView.selectionIndexPaths = selection
        keepStripSelection = true
        showImage(resetToFit: true, pairZoom: zoom)
        keepStripSelection = false
        refreshExportControl()
    }

    // MARK: - 排序

    /// 当前排序的可读摘要（如「跟随访达 · 文件名」或「拍摄时间 · 倒序」）
    func currentSortSummary() -> String {
        var parts: [String] = []
        if FolderModel.followsFinder { parts.append(L10n.t("sort.finder", "跟随访达")) }
        parts.append(folder.sortKey.title)
        if folder.sortReversed { parts.append(L10n.t("sort.descending", "倒序")) }
        return parts.joined(separator: " · ")
    }

    func updateSortButtonTip() {
        cornerBar.sort.toolTip = "\(L10n.t("menu.sort", "排序方式")): \(currentSortSummary())"
    }

    /// 供右上角 ⇅ 按钮与图片右键菜单共用的排序子菜单，和顶部菜单栏「显示 › 排序方式」一致
    func buildSortMenu() -> NSMenu {
        let m = NSMenu(title: L10n.t("menu.sort", "排序方式"))
        func add(_ title: String, _ action: Selector, tag: Int = 0) {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
            it.target = self
            it.tag = tag
            m.addItem(it)
        }
        add(L10n.t("sort.finder", "跟随访达"), #selector(setSortKey(_:)), tag: -1)
        m.addItem(.separator())
        for key in SortKey.menuOrder {
            add(key.title, #selector(setSortKey(_:)), tag: key.rawValue)
        }
        m.addItem(.separator())
        add(L10n.t("sort.descending", "倒序"), #selector(toggleSortReversed(_:)))
        return m
    }

    @objc func showSortMenu(_ sender: NSButton) {
        let menu = buildSortMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    /// tag 是 SortKey 的原始值；-1 是「跟随访达」
    @objc func setSortKey(_ sender: NSMenuItem) {
        if sender.tag == -1 {
            guard !FolderModel.followsFinder else { return }
            FolderModel.followsFinder = true
            folder.refreshFinderSort()
        } else {
            guard let key = SortKey(rawValue: sender.tag), key != folder.sortKey || FolderModel.followsFinder else { return }
            folder.sortKey = key
        }
        applySort()
        loadCaptureDatesIfNeeded()
        flash("\(L10n.t("menu.sort", "排序方式")): \(currentSortSummary())")
    }

    /// 适应窗口时按 Esc 直接关闭窗口（退出），默认关
    static var escCloses: Bool {
        get { UserDefaults.standard.bool(forKey: "escCloses") }
        set { UserDefaults.standard.set(newValue, forKey: "escCloses") }
    }

    static func finishBrowsingEscape(in window: NSWindow, imageView: ZoomableImageView) {
        if escCloses {
            if imageView.isFit { window.performClose(nil) } else { imageView.fit(animate: true) }
        } else if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(window)
        } else {
            imageView.fit(animate: true)
        }
    }

    @objc func toggleEscCloses(_ sender: Any?) {
        Self.escCloses.toggle()
        flash(Self.escCloses ? L10n.t("msg.escClosesOn", "适应窗口时按 Esc 关闭 Flipic")
                             : L10n.t("msg.escClosesOff", "Esc 不再关闭窗口"))
    }

    @objc func toggleFadeTransition(_ sender: Any?) {
        ZoomableImageView.fadeTransition.toggle()
    }

    @objc func setWheelAction(_ sender: NSMenuItem) {
        ZoomableImageView.wheelNavigates = sender.tag == 1
        flash(sender.tag == 1 ? L10n.t("wheel.navigate", "切换上一张 / 下一张")
                              : L10n.t("wheel.zoom", "缩放图片"))
    }

    @objc func toggleWheelZoomInverted(_ sender: Any?) {
        ZoomableImageView.wheelZoomInverted.toggle()
        flash(ZoomableImageView.wheelZoomInverted ? L10n.t("wheel.inverted.on", "滚轮缩放方向已反转")
                                                   : L10n.t("wheel.inverted.off", "滚轮缩放方向已恢复默认"))
    }

    @objc func toggleSortReversed(_ sender: Any?) {
        folder.sortReversed.toggle()
        applySort()
        flash("\(L10n.t("menu.sort", "排序方式")): \(currentSortSummary())")
    }

    /// 重排后当前看的图不变，只更新序号、胶片条与预取窗口
    private func applySort() {
        defer { refreshGallery() }
        updateSortButtonTip()
        guard folder.totalCount > 0 else { return }
        exitCompare()
        if showFirstAfterResort {
            folder.resort(keeping: nil)
            refreshPhotoSearchScope(invalidate: true)
            filmstrip.collectionView.reloadData()
            refreshFilmstripTimeline()
            showImage(resetToFit: true)
        } else {
            folder.resort(keeping: folder.current?.url)
            refreshPhotoSearchScope(invalidate: true)
            filmstrip.collectionView.reloadData()
            refreshFilmstripTimeline()
            updateHUD()
            updateSmartCache()
            syncFilmstripSelection()
        }
        filmstrip.scrollTo(index: folder.index)
    }

    /// 按拍摄时间排序时在后台并发读 EXIF（只读文件头），读完一次性重排
    private func loadCaptureDatesIfNeeded() {
        guard folder.needsCaptureDates else { return }
        let gen = folderGeneration
        let fallbacks = Dictionary(folder.items.filter { $0.captureDate == nil }.map { ($0.url, $0.modified) },
                                   uniquingKeysWith: { a, _ in a })
        // 按文件名排好：慢存储上每路按目录顺序读一段，少寻道
        let urls = fallbacks.keys.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var dates = [Date](repeating: .distantPast, count: urls.count)
            dates.withUnsafeMutableBufferPointer { buf in
                DiskIO.forEach(urls) { i in
                    guard let self, self.folderGeneration == gen else { return }
                    let u = urls[i]
                    if let d = DiskIO.run(for: u, priority: .background, isCancelled: { [weak self] in self?.folderGeneration != gen }, {
                        FolderModel.readCaptureDate(url: u, fallback: fallbacks[u] ?? nil)
                    }) {
                        buf[i] = d
                    }
                }
            }
            let map = Dictionary(uniqueKeysWithValues: zip(urls, dates))
            DispatchQueue.main.async {
                guard let self, self.folderGeneration == gen else { return }
                self.folder.setCaptureDates(map)
                if self.folder.sortKey == .captureDate { self.applySort() }
                else { self.refreshFilmstripTimeline() }
            }
        }
    }

    /// 缓存窗口随浏览方向滑动：顺翻时前方多备、后方留少量；窗口外显式淘汰，内存有界。
    /// 每次翻页重排预取队列：离当前最近的先解，快速连翻时过期任务直接取消。
    /// prefetch = false 时只淘汰不预取（快速连翻中）；after 给出时等当前这张的清晰图解完再开始预取
    private func updateSmartCache(prefetch: Bool = true, after: Operation? = nil) {
        let i = folder.index
        guard folder.items.indices.contains(i) else { return }
        let loader = self.loader
        let n = folder.count

        func around(_ radius: Int) -> Set<URL> {
            guard radius > 0 else { return [folder.items[i].url] }
            return Set((-radius...radius).map { folder.items[((i + $0) % n + n) % n].url })
        }
        var keep = Set<URL>()
        keep = around(min(CachePolicy.evictPreviewOutside, n / 2))
        for stale in prefetchedURLs.subtracting(keep) {
            loader.evictPreview(url: stale)
        }
        prefetchedURLs.formIntersection(keep)

        // 告诉 ImageLoader 当前看哪张：内存吃紧时留前后 2 张预览、胶片条预热范围内的缩略图
        let items = folder.items
        let dir = lastNavDirection >= 0 ? 1 : -1
        let near = around(min(CachePolicy.pressureNear, n / 2))
        let draftKeep = Set((1...CachePolicy.draftKeepAhead).map { items[((i + dir * $0) % n + n) % n].url })
        loader.setFocus(owner: self, current: folder.items[i].url, near: near, ahead: draftKeep,
                        wide: around(min(CachePolicy.warmupLimit / 2, n / 2)))

        prefetchQueue.cancelAllOperations()
        guard prefetch else { return }
        // 不在快速连翻了：草图交给清晰预览，只留当前这张的（它的清晰图可能还在解）
        loader.trimDrafts(keeping: [folder.items[i].url])
        let aheadMax = currentFolderSlow ? 2 : CachePolicy.previewAhead
        let behindMax = currentFolderSlow ? 1 : CachePolicy.previewBehind
        let ahead = lastNavDirection >= 0 ? aheadMax : behindMax
        let behind = lastNavDirection >= 0 ? behindMax : aheadMax
        var order: [ImageItem] = []
        for step in 1...max(ahead, behind) {
            if step <= ahead { order.append(folder.items[(i + step) % n]) }
            if step <= behind { order.append(folder.items[((i - step) % n + n) % n]) }
        }
        let current = folder.items[i].url
        let fitPx = previewPixelTarget
        for photo in order where photo.url != current {
            let url = photo.url
            prefetchedURLs.insert(url)
            if loader.cachedPreview(for: url, maxPixel: fitPx, stamp: photo.thumbnailStamp) != nil { continue }
            #if FLIPIC_PRO
            let film = filmDisplay.prefilmJob()
            #endif
            let op = BlockOperation()
            op.addExecutionBlock { [weak op] in
                _ = DiskIO.run(for: url, priority: .prefetch, isCancelled: { [weak op] in op?.isCancelled == true }) {
                    _ = loader.preview(for: url, maxPixel: fitPx, thumbnailStamp: photo.thumbnailStamp)
                    #if FLIPIC_PRO
                    film?(url)
                    #endif
                    return true
                }
            }
            if let after { op.addDependency(after) }
            prefetchQueue.addOperation(op)
        }
    }

    /// 后台低速预热当前图前后共 100 张的缩略图（每张 ~50KB），胶片条随时秒开；
    /// 换文件夹即作废重来，不与前台抢 CPU
    private func startFolderWarmup() {
        warmup?.cancel()
        let operation = BlockOperation()
        warmup = operation
        var photos: [ImageItem] = []
        var next = 1
        // 外接盘上只预热前后 30 张：一张缩略图在 USB 机械盘上要几十毫秒，100 张会和翻页抢盘
        let dir = folder.allItems.first?.url.deletingLastPathComponent()
        let limit = dir.map(Volumes.isSlowStorage) == true ? CachePolicy.slowWarmupLimit : CachePolicy.warmupLimit
        while photos.count < limit {
            var expanded = false
            for offset in [next, -next] {
                let idx = folder.index + offset
                if photos.count < limit, folder.items.indices.contains(idx) {
                    photos.append(folder.items[idx])
                    expanded = true
                }
            }
            if !expanded { break }
            next += 1
        }
        let loader = self.loader
        operation.addExecutionBlock { [weak self, weak operation, photos] in
            for photo in photos {
                let url = photo.url
                // 视频播放中先停，切目录时在让出磁盘期间也能取消。
                while VideoPlayback.anyPlaying, operation?.isCancelled == false, self != nil {
                    Thread.sleep(forTimeInterval: 0.25)
                }
                guard self != nil, operation?.isCancelled == false else { return }
                _ = DiskIO.run(for: url, priority: .background, isCancelled: { [weak operation] in operation?.isCancelled != false }) {
                    loader.thumb(for: url, stamp: photo.thumbnailStamp)
                }
                Thread.sleep(forTimeInterval: 0.03)
            }
        }
        DispatchQueue.global(qos: .utility).async { operation.start() }
    }

    // MARK: - HUD / EXIF / 胶片条

    /// 左上角只用来显示几秒就消失的临时提示；照片信息统一在右上角面板（I）里看
    func updateHUD() {
        updateTitlePosition()
        updateMismatchBannerVisibility()
        guard !isFlashing else { return }
        hudView.isHidden = true
    }

    /// 面板打开时才读完整 EXIF，在后台读完再回主线程排版
    func updateExifPanel() {
        guard !exifPanel.isHidden, let item = folder.current else { return }
        let url = item.url
        let request = exifRequest.begin()
        if exifPanel.shownURL != nil, exifPanel.shownURL != url, !exifClearPending {
            // 一般几毫秒就读完，直接换成新的；大 RAW、网络盘读得慢，或者按住方向键连翻时，
            // 面板里的字超过一会儿还不是当前这张就先清空，不让别的照片的字留在旁边
            exifClearPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.exifClearPending = false
                if let shown = self.exifPanel.shownURL, shown != self.folder.current?.url {
                    self.exifPanel.clear(isVideo: self.currentIsVideo)
                }
            }
        }
        let cancel = loadPanelInfo(url) { [weak self] info, tags in
            guard let self, self.exifRequest.finish(request), !self.exifPanel.isHidden,
                  self.folder.current?.url == url, self.folder.current?.thumbnailStamp == item.thumbnailStamp else { return }
            self.exifPanel.show(info, url: url, rating: self.currentRating, tags: tags, isVideo: self.currentIsVideo,
                                stamp: item.thumbnailStamp) { [weak self] in
                guard let current = self?.folder.current else { return false }
                return current.url == url && current.thumbnailStamp == item.thumbnailStamp
            }
        }
        exifRequest.onCancel(cancel, for: request)
    }

    /// Hides the information panel and ends its pending read so a late result cannot refill it.
    private func hideExifPanel() {
        exifPanel.isHidden = true
        exifRequest.invalidate()
    }

    /// 只改选中态，不 reloadData（整条重建会让所有可见格子重新取缩略图）。
    /// 翻页、换筛选等都会回到只选当前这张；在多选里点来点去时保留多选
    func syncFilmstripSelection() {
        let cv = filmstrip.collectionView
        guard !needsReselection else {
            cv.selectionIndexPaths = []
            refreshExportControl()
            return
        }
        let target = IndexPath(item: folder.index, section: 0)
        // Paging within the same group leaves the export count and title unchanged.
        if keepStripSelection, cv.selectionIndexPaths.contains(target) { return }
        defer { refreshExportControl() }
        guard !folder.items.isEmpty else { return }
        stripAnchor = nil
        if cv.selectionIndexPaths == [target] { return }
        cv.selectionIndexPaths = [target]
        filmstrip.scrollTo(index: folder.index)
    }

    private func refreshFilmstripTimeline() {
        guard let key = folder.timelineDateKey else {
            filmstrip.setTimelineGroups([])
            return
        }
        filmstrip.setTimelineGroups(folder.dateGroups(for: key))
    }

    // MARK: - 缩略图栏多选

    /// ⇧ 点击从这张开始选一段；没有就从当前照片开始
    private var stripAnchor: Int?
    private var selectionRevision = 0
    private var reviewedVersions: [URL: FolderWatcher.Stamp] = [:]
    private var reviewedGroups = BatchRenameEngine.Review()
    private(set) var needsReselection = false

    private func resetSelectionReview() {
        selectionRevision &+= 1
        needsReselection = false
        reviewedVersions.removeAll()
        reviewedGroups.removeAll()
    }

    private func collapseFilmstripSelection() {
        selectionRevision &+= 1
        keepStripSelection = false
        syncFilmstripSelection()
        updateRatingLabel()
    }

    // A scan or another window can publish an in-place edit without changing the inode.
    // Never transfer the previous gallery selection to that new version.
    private func discardChangedSelection(_ changes: Set<URL>) {
        guard !reviewedVersions.isEmpty else { return }
        discardSelection(changes.filter { reviewedVersions[$0] != nil })
    }

    private func discardSelection(_ invalid: Set<URL>) {
        guard !invalid.isEmpty else { return }
        if var saved = photoSearchSelection {
            saved.picked.removeAll { invalid.contains($0) }
            if let current = saved.current, invalid.contains(current) { saved.current = saved.picked.first }
            photoSearchSelection = saved
        }
        let items = folder.items
        if let anchor = stripAnchor, items.indices.contains(anchor), invalid.contains(items[anchor].url) { stripAnchor = nil }
        let cv = filmstrip.collectionView
        let survivors = cv.selectionIndexPaths.filter { items.indices.contains($0.item) && !invalid.contains(items[$0.item].url) }
        let lostFocus = folder.current.map { invalid.contains($0.url) } == true
        guard lostFocus || survivors.count != cv.selectionIndexPaths.count else { return }
        selectionRevision &+= 1
        needsReselection = survivors.isEmpty
        if let first = survivors.min(), lostFocus {
            folder.jump(to: first.item)
            showImage(resetToFit: true)
        }
        cv.selectionIndexPaths = survivors
        refreshExportControl()
    }
    /// 多选里换着看某一张时，showImage 不把多选收成一张
    private var keepStripSelection = false

    /// 缩略图栏里 ⇧ / ⌘ 多选的照片，按列表顺序；平时只选当前这张时是空的
    var stripPicked: [URL] {
        guard cleanup == nil, compareView == nil else { return [] }
        let sel = filmstrip.collectionView.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) }
        return sel.count > 1 ? sel.sorted().map { folder.items[$0].url } : []
    }

    /// 多选时是选中的那些，否则是当前这张
    var actionURLs: [URL] {
        guard !needsReselection else { return [] }
        let picked = stripPicked
        if !picked.isEmpty { return picked }
        return folder.current.map { [$0.url] } ?? []
    }

    /// 和访达一样：⇧ 点击选中一段，⌘ 点击加上或去掉一张（⌃ 也算，照顾用惯 Windows 的人），⇧⌘ 再加一段
    func filmstripClicked(_ i: Int, _ mods: NSEvent.ModifierFlags) {
        guard folder.items.indices.contains(i), !gallery.active, !rotationPromptOpen, view.window?.attachedSheet == nil else { return }
        if compareView != nil {
            compareShow(i)
            return
        }
        let cv = filmstrip.collectionView
        var sel: [Int: IndexPath] = [:]
        for path in cv.selectionIndexPaths where folder.items.indices.contains(path.item) { sel[path.item] = path }
        let change = FilmstripSelectionRules.click(i, modifiers: cleanup == nil ? mods : [], selected: &sel,
                                                   anchor: stripAnchor, displayed: folder.index) { IndexPath(item: $0, section: 0) }
        guard folder.items.indices.contains(change.display) else { return }
        if change.display != folder.index {
            let items = folder.items, original = folder.current?.url
            if holdTransition(.page, resume: { viewer in
                func resolve(_ index: Int) -> Int? {
                    guard items.indices.contains(index) else { return nil }
                    let item = items[index]
                    guard let current = viewer.folder.index(of: item.url) else { return nil }
                    if item.url != original {
                        guard let stamp = item.thumbnailStamp, stamp == viewer.folder.items[current].thumbnailStamp,
                              stamp == FolderWatcher.stamp(of: item.url) else { return nil }
                    }
                    return current
                }
                guard let show = resolve(change.display), resolve(i) != nil else { return }
                let mapped = sel.keys.compactMap(resolve)
                guard mapped.count == sel.count else { return }
                viewer.commitStripClick(mapped, display: show, anchor: change.anchor.flatMap(resolve), modifiers: mods)
            }) {
                cv.cancelPendingClick()
                return
            }
        }
        commitStripClick(Array(sel.keys), display: change.display, anchor: change.anchor, modifiers: mods)
    }

    private func commitStripClick(_ indices: [Int], display show: Int, anchor: Int?, modifiers mods: NSEvent.ModifierFlags) {
        let cv = filmstrip.collectionView
        let previous = Set(cv.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) })
        let selected = Set(indices)
        if !reviewedVersions.isEmpty, !mods.intersection([.command, .control, .shift]).isEmpty {
            selectionRevision &+= 1
            needsReselection = false
            let items = folder.items
            for index in previous.subtracting(selected) {
                let url = items[index].url
                reviewedVersions[url] = nil
                reviewedGroups[url] = nil
            }
            for index in selected.subtracting(previous) {
                let item = items[index]
                reviewedVersions[item.url] = item.thumbnailStamp
                reviewedGroups[item.url] = nil
            }
        } else { resetSelectionReview() }
        stripAnchor = anchor
        keepStripSelection = selected.count > 1
        cv.selectionIndexPaths = Set(indices.map { IndexPath(item: $0, section: 0) })
        if show != folder.index {
            folder.jump(to: show)
            showImage(resetToFit: false)
        } else if selected.count == 1 {
            stripAnchor = nil
        }
        keepStripSelection = false
        refreshExportControl()
        // FilmstripCollectionView handles mouseDown without transferring first responder.
        // Leave the field editor (including marked text) or any later responder untouched.
        if selected.count > 1 { flash(L10n.f("msg.picked", "已选 %d 张", selected.count), seconds: 1.2) }
    }

    /// 从缩略图栏拖出去的文件：按在多选里就是整组，连同藏起来的同名 RAW / JPG
    private func filmstripDragURLs(from i: Int) -> [URL] {
        guard cleanup == nil, folder.items.indices.contains(i) else { return [] }
        let picked = stripPicked
        let urls = picked.contains(folder.items[i].url) ? picked : [folder.items[i].url]
        return folder.withHiddenPartners(urls)
    }

    /// 缩略图上的右键菜单，和大图上的是同一个。和访达一样：点在多选里的一张上，选区不动、菜单对选中的全部；
    /// 点在选区外面，先只选这一张（也成为当前照片，和普通点击一样）再弹菜单
    func filmstripContextMenu(for i: Int) -> NSMenu? {
        guard cleanup == nil, compareView == nil, folder.items.indices.contains(i) else { return nil }
        let selected = Set(filmstrip.collectionView.selectionIndexPaths.map(\.item))
        if !(selected.count > 1 && selected.contains(i)) {
            filmstripClicked(i, [])
            guard folder.index == i else { return nil }
        }
        return imageView.menu
    }

    /// 编辑 › 全选（⌘A）：输入框或实况文本选中时全选文字；看图默认模式下全选当前列表里的全部照片
    @objc override func selectAll(_ sender: Any?) {
        if let panel = gallery.panel { panel.selectAll(sender); return }
        if let text = view.window?.firstResponder as? NSText { text.selectAll(sender); return }
        if liveText?.hasTextSelection == true, let sv = liveText?.selectionView {
            _ = sv.tryToPerform(#selector(NSText.selectAll(_:)), with: sender)
            return
        }
        guard cleanup == nil, compareView == nil, folder.count > 0 else { return }
        resetSelectionReview()
        let cv = filmstrip.collectionView
        if cv.numberOfItems(inSection: 0) != folder.count { cv.reloadData() }
        let all = Set((0..<folder.count).map { IndexPath(item: $0, section: 0) })
        keepStripSelection = true
        cv.selectionIndexPaths = all
        keepStripSelection = false
        stripAnchor = folder.index
        updateRatingLabel()
        refreshExportControl()
        if folder.count > 1 { flash(L10n.f("msg.picked", "已选 %d 张", folder.count), seconds: 1.4) }
    }

    // MARK: - 菜单动作

    @objc func openFolderPanel(_ sender: Any?) {
        (view.window?.windowController as? ViewerWindowController)?.openFolderPanel()
    }

    func prepareToLeaveForLibrary(_ proceed: @escaping () -> Void) {
        guard !isProcessing, border == nil, !imageView.isCropping,
              !rotationPromptOpen, view.window?.attachedSheet == nil else {
            flash(L10n.t("library.busy", "请先完成当前文件操作或编辑，再打开系统照片图库。"))
            return
        }
        if !holdForUnsavedRotation(proceed) { proceed() }
    }

    func leaveForLibrary() {
        showStartPage()
    }

    @objc func revealInFinder(_ sender: Any?) {
        let urls = actionURLs
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // The model is the version the user saw. A pending scan may already have read a
    // replacement at the very same path. Only promote matching versions to write receipts.
    typealias FileReview = (companions: [URL: [URL]], identities: [URL: RawFileSafety.FileIdentity])

    func transferReview(_ urls: [URL]) -> () -> FileReview {
        let items = folder.allItems, versions = reviewedVersions, groups = reviewedGroups
        return { Self.reviewFiles(urls, in: items, versions: versions, groups: groups, includeSidecars: true) }
    }

    private static func reviewFiles(_ urls: [URL], in items: [ImageItem], versions: [URL: FolderWatcher.Stamp],
                                    groups: BatchRenameEngine.Review, includeSidecars: Bool = false) -> FileReview {
        let selected = Set(urls)
        var companions = Dictionary(uniqueKeysWithValues: selected.map { ($0, Self.companions(of: $0)) })
        if includeSidecars {
            for (parent, owners) in Dictionary(grouping: selected, by: { $0.deletingLastPathComponent() }) {
                guard let inventory = RawFileSafety.Directory(at: parent) else { continue }
                for owner in owners {
                    if let side = inventory.sidecar(for: owner), sidecarExists(side), companions[owner]?.contains(side) != true {
                        companions[owner, default: []].append(side)
                    }
                }
            }
        }
        var identities = RawFileSafety.FileIdentity.snapshot(urls + companions.values.flatMap { $0 })
        var unchecked = selected
        for item in items where unchecked.remove(item.url) != nil {
            let url = item.url
            guard let stamp = versions[url] ?? item.thumbnailStamp, stamp == FolderWatcher.stamp(of: url) else {
                identities[item.url] = nil
                continue
            }
            if let group = groups[url] {
                let files = Set([url] + (companions[url] ?? []))
                if files != Set(group.keys.filter { includeSidecars || !RawFileSafety.isSidecar($0) }) ||
                    !group.allSatisfy({ $0.value.stillMatches($0.key) }) { identities[url] = nil }
            }
        }
        for url in unchecked { identities[url] = nil }
        return (companions, identities)
    }

    @objc func trashCurrent(_ sender: Any?) {
        guard !volumeOffline else { return }
        guard !isProcessing, cleanup == nil else { return }
        guard !needsReselection else { flash(RawFileSafety.unverifiedMessage); return }
        let picked = stripPicked
        exitCompare()
        guard let item = folder.current else { return }
        let photos = folder.withHiddenPartners(picked.isEmpty ? [item.url] : picked)
        let known = folder.knownPhotoFiles
        let reviewed = folder.allItems, versions = reviewedVersions, groups = reviewedGroups
        let restorePhoto = picked.isEmpty ? item.url : nil
        let folderGen = folderGeneration
        isProcessing = true
        let queue = ratingQueue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let review = Self.reviewFiles(photos, in: reviewed, versions: versions, groups: groups)
            queue.async { [weak self] in
                let units = photos.map { photo in
                    let files = [photo] + (review.companions[photo] ?? [])
                    return files + Self.companions(of: photo).filter { !files.contains($0) }
                }
                DispatchQueue.main.async {
                    self?.trashSelection(photos, selectedUnits: units, expected: review.identities, known: known,
                                         restorePhoto: restorePhoto, folderGen: folderGen)
                }
            }
        }
    }

    func trashSelection(_ photos: [URL], selectedUnits: [[URL]], expected: [URL: RawFileSafety.FileIdentity],
                        known: [URL], restorePhoto: URL?, folderGen: Int, standaloneOnly: Bool = false) {
        guard folderGeneration == folderGen else { isProcessing = false; return }
        let units = selectedUnits
        let urls = units.flatMap { $0 }
        if !standaloneOnly && Trash.usesLocalCopy(Array(photos.prefix(1))) { flash(L10n.t("trash.copying", "正在复制到本机废纸篓…"), seconds: 600) }
        Trash.trash(urls, known: known, expected: expected, units: units, standaloneOnly: standaloneOnly) { [weak self] out in
            var out = out
            if !out.moved.isEmpty {
                Self.lastTrash = TrashRecord(moved: out.moved, photo: restorePhoto,
                                             trashedIdentities: out.trashedIdentities,
                                              originalVolumeUUIDs: out.originalVolumeUUIDs)
                if let error = Self.trashWriteError {
                    out.blockedReason = [out.blockedReason, error.localizedDescription].compactMap { $0 }.joined(separator: " · ")
                }
            }
            guard let self else { return }
            self.isProcessing = false
            guard self.folderGeneration == folderGen else { return }
            let gone = Set(out.moved.keys)
            for u in gone { self.loader.evict(url: u) }
            let before = self.folder.current?.url
            if !gone.isEmpty {
                self.folder.remove(urls: gone)
                self.refreshPhotoSearchScope()
            }
            self.filmstrip.collectionView.reloadData()
            self.refreshFilmstripTimeline()
            if self.folder.count > 0, self.folder.current?.url != before {
                self.showImage(resetToFit: false)
            } else if self.folder.count == 0, before != nil {
                self.imageView.set(image: nil, resetToFit: true, isNew: true)
                self.emptyState.isHidden = false
                self.updateControlsPresence()
                self.emptyHint.stringValue = L10n.t("ui.noMore", "文件夹里没有更多图片了")
                self.updateHUD()
            } else {
                self.syncFilmstripSelection()
                self.updateMarkedOnlyPill()
            }
            self.flash(Trash.summary(out, count: Trash.photoCount(in: gone)), seconds: 3)
        }
    }

    static func trashFiles(for photos: [URL]) -> [URL] {
        var seen = Set<URL>()
        return (photos + photos.flatMap(Self.companions)).filter { seen.insert($0).inserted }
    }

    // MARK: - 放回刚才删掉的照片

    /// 一次删除：原位置 → 废纸篓里的位置。photo 是单张删除时删掉的那张，放回后显示它；批量删除时为 nil
    struct TrashRecord {
        let moved: [URL: URL]
        let photo: URL?
        let trashedIdentities: [URL: RawFileSafety.FileIdentity]?
        let rollbackIdentities: [URL: RawFileSafety.FileIdentity]
        let originalVolumeUUIDs: [URL: String]

        init(moved: [URL: URL], photo: URL?, trashedIdentities: [URL: RawFileSafety.FileIdentity]? = nil,
             originalVolumeUUIDs: [URL: String] = [:], rollbackIdentities: [URL: RawFileSafety.FileIdentity] = [:]) {
            self.moved = moved
            self.photo = photo
            self.trashedIdentities = trashedIdentities
            self.rollbackIdentities = rollbackIdentities.filter { moved[$0.key] != nil }
            self.originalVolumeUUIDs = originalVolumeUUIDs.filter { moved[$0.key] != nil }
        }
    }

    private static var storedTrash: TrashRecord?
    private static var trashWriteError: Error?

    // Keep the real post-move state available for undo even when the receipt cannot be saved.
    private static func persistTrash() {
        do {
            try TrashLedger.persist(storedTrash)
            trashWriteError = nil
        } catch { trashWriteError = error }
    }

    /// 最近一次删除。单张删除和 Pro 的批量删除共用这一份，新的删除覆盖旧的；所有看图窗口共用。
    /// 同时存一份到磁盘：退出重开、装上更新以后，「放回」和「在 Finder 中显示」还能用
    static var lastTrash: TrashRecord? {
        get { storedTrash }
        set {
            storedTrash = newValue
            if newValue != nil { lastBatchRename = [] }
            persistTrash()
        }
    }

    static var canRestoreTrash: Bool { lastTrash != nil || trashWriteError != nil || RawRestoreJournal.hasPending }

    static func reloadTrashRecord() {
        guard trashWriteError == nil else { return }
        storedTrash = TrashLedger.load()
    }

    static func prepareTrashRestore() throws {
        guard !Trash.busy, !CleanupMutation.busy, folderWrites.wait(timeout: .now()) == .success else {
            throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
        }
        if trashWriteError != nil {
            persistTrash()
            if let trashWriteError { throw trashWriteError }
        }
        if RawRestoreJournal.hasPending {
            try RawRestoreJournal.recoverPending(restoreMissingTargets: true)
            reloadTrashRecord()
        }
    }

    static func retainPendingTrash(_ rec: TrashRecord, after out: Trash.RestoreOutcome) throws {
        let pending = rec.moved.filter { !out.restored.contains($0.key) }
        guard pending.count != rec.moved.count || out.identities != rec.trashedIdentities ||
            out.rollbackIdentities != rec.rollbackIdentities else { return }
        storedTrash = pending.isEmpty ? nil
            : TrashRecord(moved: pending, photo: rec.photo.flatMap { pending[$0] != nil ? $0 : nil },
                          trashedIdentities: out.identities?.filter { pending[$0.key] != nil },
                          originalVolumeUUIDs: rec.originalVolumeUUIDs, rollbackIdentities: out.rollbackIdentities)
        persistTrash()
        if let trashWriteError { throw trashWriteError }
    }

    #if DEBUG
    static func restoreRecentTrash() throws -> (TrashRecord, Trash.RestoreOutcome)? {
        try prepareTrashRestore()
        guard let rec = lastTrash else { return nil }
        var out = Trash.restore(rec.moved, identities: rec.trashedIdentities, originalVolumeUUIDs: rec.originalVolumeUUIDs,
                                rollbackIdentities: rec.rollbackIdentities)
        do { try retainPendingTrash(rec, after: out) }
        catch { out.blockedReason = [out.blockedReason, error.localizedDescription].compactMap { $0 }.joined(separator: " · ") }
        out.recovery.publish()
        return (rec, out)
    }
    #endif

    @objc func restoreLastTrash(_ sender: Any?) {
        guard !isProcessing else { return }
        let generation = folderGeneration
        TrashBrowserWindowController.recover { [weak self] result in
            guard let self, self.folderGeneration == generation, self.view.window?.isVisible == true else { return }
            self.reportRecovery(result.outcome)
        }
    }

    private func reportRecovery(_ out: Trash.RestoreOutcome) {
        let back = Array(out.restored)
        let pending = Self.lastTrash?.moved ?? [:]
        guard !back.isEmpty else { flash(out.blockedReason ?? RawFileSafety.unverifiedMessage, seconds: 5); return }
        var msg = Trash.appendingTypes(L10n.f("pro.restored", "已放回 %d 个文件", back.count),
                                       files: back, photoCount: Trash.photoCount(in: back), includeFileCount: false)
        if !pending.isEmpty { msg += " · " + L10n.f("msg.batchFailed", "%d 个文件没能处理", pending.count) }
        if let reason = out.blockedReason { msg += " · " + reason }
        flash(msg, seconds: pending.isEmpty ? 2.8 : 5)
    }

    private static var lastBatchRename: [BatchRenameEngine.Group] = []

    @objc func undo(_ sender: Any?) {
        if let w = view.window, w.firstResponder is NSText { w.undoManager?.undo(); return }
        if let cleanup { cleanup.undo(); return }
        guard !isProcessing else { return }
        let groups = Self.lastBatchRename
        if let source = groups.first?.first?.destination {
            Self.lastBatchRename = []
            runBatchRename(in: source.deletingLastPathComponent()) { BatchRenameEngine.undo(groups) }
            return
        }
        restoreLastTrash(sender)
    }

    /// 文件菜单「在 Finder 中显示刚才删掉的照片」：外置盘的照片进的是那块盘自己的废纸篓，
    /// 本机废纸篓里翻不到，用这个直接跳到它们现在待的地方
    @objc func revealLastTrash(_ sender: Any?) {
        guard let rec = Self.lastTrash else { return }
        Trash.revealInFinder(rec.moved.values.sorted { $0.path < $1.path })
    }

    var zoomTarget: ZoomableImageView {
        validPane(at: compareActive)?.imageView ?? imageView
    }

    @objc func zoomIn(_ sender: Any?) { if let panel = gallery.panel { panel.larger() } else { zoomTarget.zoomIn() } }
    @objc func zoomOut(_ sender: Any?) { if let panel = gallery.panel { panel.smaller() } else { zoomTarget.zoomOut() } }
    @objc func zoomFit(_ sender: Any?) { zoomTarget.fit(animate: true) }
    @objc func zoomActual(_ sender: Any?) { zoomTarget.actualSize() }

    #if !FLIPIC_PRO
    private let eyeZoom = EyeZoom()
    private var canZoomToEye: Bool {
        shown == .sharp && mainViewerActive && cleanup == nil && !currentIsVideo && !imageView.isAnimated &&
        !imageView.isPeeking && !imageView.isCropping && !slideshowActive && liveView?.isHidden != false &&
        !isProcessing && border == nil && imageView.currentImage != nil && view.window?.attachedSheet == nil
    }

    @objc func zoomToEye(_ sender: Any?) {
        guard canZoomToEye, let url = folder.current?.url else { return }
        eyeZoom.toggle(in: imageView, valid: { [weak self] in
            guard let self else { return false }
            return self.canZoomToEye && self.folder.current?.url == url
        }, missing: { [weak self] in self?.flash(L10n.t("msg.noFace", "未能定位双眼")) })
    }
    #endif

    @objc func toggleInfoPanel(_ sender: Any?) {
        if exifPanel.isHidden {
            exifPanel.isHidden = false
            updateExifPanel()
        } else {
            hideExifPanel()
        }
    }

    /// 照片信息贴在窗口右边、照片让到左边，不挡住照片。默认开；关掉就是原来浮在右上角的卡片
    static var infoPanelDocked: Bool {
        get { ViewerInfoPanelCoordinator.infoPanelDocked }
        set { ViewerInfoPanelCoordinator.infoPanelDocked = newValue }
    }
    static let dockMinImageWidth = ViewerInfoPanelCoordinator.dockMinImageWidth

    /// 面板开关、窗口大小、幻灯片、设置变了都来对一遍：该贴边就让照片区让出面板的宽度，照片重新放进剩下的地方
    /// （适应窗口时重新适应，放大时 ZoomableImageView 自己保持画面中心看的还是同一处）
    func updateInfoDock(layoutNow: Bool = true) {
        guard imageTrailing != nil else { return }
        let previous = infoDocked
        infoLayout.update(exifPanel, width: view.bounds.width, obstructed: filmstripFloating || isPeeking,
                          trailing: imageTrailing)
        guard previous != infoDocked else { return }
        stopLivePhoto()
        if layoutNow { view.layoutSubtreeIfNeeded() }
    }

    /// 照片信息在「常用」和「全部」之间切换；面板关着就先打开
    @objc func toggleInfoLevel(_ sender: Any?) {
        exifPanel.setLevel(exifPanel.level == .all ? .common : .all)
        if exifPanel.isHidden { toggleInfoPanel(nil) }
    }

    private var canEnterGallery: Bool {
        canEnter(.gallery)
    }

    @objc func toggleThumbnailGallery(_ sender: Any?) {
        if let panel = gallery.panel { panel.openFocused(); return }
        if !holdTransition(.gallery, resume: { $0.presentGallery() }) { presentGallery() }
    }

    private func presentGallery() {
        freezeFolderSearch()
        let indices = IndexSet(filmstrip.collectionView.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) })
        let selection = GallerySelection(current: folder.index, selected: indices, anchor: stripAnchor)
        let wasPlaying = video.isPlaying, animated = imageView.isAnimated
        let original = folder.current
        video.pause()
        stopLivePhoto()
        imageView.stopAnimation()
        filmstrip.cancelCentering()
        setControlsVisible(false)
        gallery.present(in: view, canvas: imageView, snapshot: .folder(folder.items, thumbQueue), selection: selection,
                        toggleStrip: { [weak self] in self?.toggleFilmstrip(nil) },
                        canMark: { [weak self] in self?.canToggleGalleryMark == true },
                        markTitle: { [weak self] panel in self?.galleryMarkTitle(panel) ?? L10n.t("menu.mark", "标记这张") },
                        toggleMark: { [weak self] panel in self?.toggleGalleryMark(panel) },
                        exportSelection: { [weak self] urls in self?.exportGallerySelection(urls) }) { [weak self] panel, target in
            guard let self else { return }
            var anchor = panel.selection.anchor
            let prepared = panel.folderSelection
            if target != nil {
                let files = self.folder.items
                let missing = self.session.awaitingRemovalConfirmation
                guard !self.isProcessing, self.view.window?.attachedSheet == nil, let prepared, prepared.matches(files, missing: missing) else {
                    self.refreshGallery(); return
                }
                if let start = anchor, !panel.snapshot.matches(start, in: .folder(files, self.thumbQueue), at: start)
                    || missing.contains(files[start].url) { anchor = nil }
            }
            let same = original?.url == self.folder.current?.url && original?.thumbnailStamp == self.folder.current?.thumbnailStamp
            self.gallery.dismiss(canvas: self.imageView, target: target, current: same ? original.map { .file($0.url) } : nil)
            self.imageView.endGalleryInput()
            if let target, let prepared {
                self.resetSelectionReview()
                self.reviewedVersions = prepared.versions
                self.filmstrip.collectionView.selectionIndexPaths = prepared.paths
                self.stripAnchor = anchor ?? target
                self.folder.jump(to: target)
                self.showImage(resetToFit: true, filmstripAlreadySelected: true)
                self.filmstrip.scrollTo(index: target)
            } else if same {
                self.resumeCanvasTools()
                if wasPlaying && !self.video.isPlaying { self.video.toggle() }
                if let url = original?.url, animated || self.loader.cachedInfo(for: url)?.isAnimated == true {
                    self.imageView.startAnimatedPlayback(url: url)
                }
            }
            self.releaseFolderSearch(useNewSelection: target != nil)
            self.updateControlsPresence(exportableCount: prepared?.photoCount)
        }
        if gallery.active { suspendCanvasTools() }
    }

    private func refreshGallery() {
        guard let panel = gallery.panel else { return }
        guard folder.current != nil else { gallery.invalidate(); releaseFolderSearch(); return }
        panel.replace(.folder(folder.items, thumbQueue), current: folder.index)
    }

    @objc func toggleFilmstrip(_ sender: Any?) {
        if let panel = gallery.panel { panel.onStrip?(); return }
        let show = filmstrip.isHidden
        filmstrip.isHidden = !show
        filmstripHeight.constant = show ? FilmstripView.stripHeight : 0
    }

    @objc func toggleToolbar(_ sender: Any?) {
        Self.toggleToolbarSetting()
    }

    static func toggleToolbarSetting() {
        showToolbar.toggle()
        SettingsWindowController.notify(.toolbar)
    }

    /// 到头了：照片朝按的方向挪一点再弹回来，并提示已是第一张 / 最后一张
    private func showBoundaryFeedback(_ delta: Int, bounce: Bool) {
        if bounce { imageView.bounce(direction: delta) }
        flashPagingHint(.boundary(forward: delta > 0, picked: false))
        if CommandLine.arguments.contains("--wraptest") { NSLog("WRAPTEST bounce delta=%d index=%d", delta, folder.index) }
    }

    private func flashPagingHint(_ hint: ViewerPagingHint) { flash(hint.text, seconds: hint.duration) }

    @objc func navigateForward(_ sender: Any?) { navigate(1) }
    @objc func navigateBackward(_ sender: Any?) { navigate(-1) }
    @objc func goFirst(_ sender: Any?) { goTo(0) }
    @objc func goLast(_ sender: Any?) { goTo(max(folder.count - 1, 0)) }

    @objc func showShortcuts(_ sender: Any?) {
        SettingsWindowController.shared.show(.shortcuts)
    }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    /// 自定义快捷键里那些看图界面不直接处理的操作（改成单键后菜单不再接管，由这里转发）
    func perform(_ action: ShortcutAction) {
        switch action {
        case .edit: openInEditor(nil)
        case .reveal: revealInFinder(nil)
        case .exportAs: exportAs(nil)
        case .exportPresets: showExportPresets(nil)
        case .exportWatermarked: exportWithWatermark(nil)
        case .saveRotation: saveRotation(nil)
        case .straighten: straighten(nil)
        case .border: addBorder(nil)
        case .histogram: toggleHistogram(nil)
        case .clipping: toggleClipping(nil)
        case .focusPeaking: toggleFocusPeaking(nil)
        case .afPoint: toggleAFPoint(nil)
        case .infoLevel: toggleInfoLevel(nil)
        case .cleanup: toggleCleanup(nil)
        case .batchConvert: batchConvert(nil)
        case .batchRename: batchRename(nil)
        case .wallpaper: setWallpaper(nil)
        case .rate0, .rate1, .rate2, .rate3, .rate4, .rate5:
            // 再按一次同样的星级就取消评分（选中的几张都是这个星级时）
            let stars = action.stars ?? 0
            let same = stars > 0 && !actionURLs.isEmpty && actionURLs.allSatisfy { ratingCache[$0] == stars }
            setRating(same ? 0 : stars)
        case .tagRed, .tagYellow, .tagGreen, .tagBlue:
            if let c = action.tagColor { toggleTagColor(c) }
        case .mark: toggleMark(nil)
        case .markedOnly: toggleMarkedOnly(nil)
        case .compare: toggleCompare(nil)
        case .compare4: toggleCompare4(nil)
        case .compareSync: toggleCompareSync(nil)
        case .beforeAfter: toggleBeforeAfter(nil)
        case .mergePairs: if cleanup == nil { toggleRawJPEGMerge(nil) }
        case .switchPair: switchRawJPEGMember(nil)
        case .exportFolder: exportToFolder(nil)
        case .pinWindow: togglePinned(nil)
        case .share: shareCurrent(nil)
        case .playLive: playLivePhoto(nil)
        case .copyText: copyAllText(nil)
        case .photoSearch: showPhotoSearch(nil)
        case .lutPanel: toggleLUTPanel(nil)
        case .makeDefaultViewer:
            (NSApp.delegate as? AppDelegate)?.makeDefaultViewer(nil)
        case .zoomEye: zoomToEye(nil)
        #if FLIPIC_PRO
        case .filmPanel: toggleFilmPanel(nil)
        case .filmToggle: toggleFilm(nil)
        case .filmPrev: stepFilm(-1)
        case .filmNext: stepFilm(1)
        case .filmHold: beginFilmHold()
        case .splitByRating: splitByRating(nil)
        case .searchContent: searchContent(nil)
        case .preset1, .preset2, .preset3, .preset4, .preset5, .preset6, .preset7, .preset8, .preset9:
            if let n = action.presetNumber { runPreset(index: n - 1) }
        #else
        case .workbench: ProjectDesk.shared.present()
        case .splitByRating: if canCopyToFavorite && folder.folderURL != nil { copyByRating(nil) }
        #endif
        default: break
        }
    }

    @objc private func settingsDidChange(_ note: Notification) {
        let change = ViewerSettingsChange.read(note)
        switch change {
        case .mergeRawJPEG:
            refreshRawJPEGList()
        case .sort:
            folder.refreshFinderSort()
            applySort()
            loadCaptureDatesIfNeeded()
        case .slideshow:
            if slideshow.playing { scheduleSlideshowTimer() }
        case .rating:
            updateRatingLabel()
        case .infoDock:
            updateInfoDock()
        case .fitFills:
            if imageView.isFit { imageView.fit() }
        case .toolbar:
            let hideTools = !Self.showToolbar || folder.current == nil
            toolbarView.isHidden = hideTools || video.isActive || !bottomShown
            toolbarView.alphaValue = toolbarView.isHidden ? 0 : 1
            cornerBar.showBrowsingControls(Self.showToolbar)
            cornerBar.isHidden = !folderSearchOpen && (hideTools || !shownZones.contains(.top))
            cornerBar.alphaValue = cornerBar.isHidden ? 0 : 1
            #if FLIPIC_PRO
            workbenchBar.isHidden = hideTools || !WorkbenchFeature.isEnabled || !shownZones.contains(.top)
            workbenchBar.alphaValue = workbenchBar.isHidden ? 0 : 1
            #endif
            placeFileName()
            ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown)
        case .videos:
            // 重新列一遍文件夹；正在看的视频被关掉了就回到文件夹开头
            guard let dir = folder.folderURL else { break }
            let cur = folder.current?.url
            open(url: cur.map { Video.isVideo($0) && !Video.enabled ? dir : $0 } ?? dir)
        case .fileName:
            fileNameBar.isHidden = !Self.showFileName || folder.current == nil
            view.needsLayout = true
            ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown)
        case .thumbs, .transparencyGrid:
            // 这两项只改变缩略图外观，照片和顺序不变，可按原索引恢复多选。
            let collection = filmstrip.collectionView
            let selection = collection.selectionIndexPaths
            if change == .thumbs {
                filmstrip.applyThumbSize(height: filmstripHeight)
                ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown)
            }
            collection.reloadData()
            if selection.count > 1 && !needsReselection {
                collection.selectionIndexPaths = selection
                filmstrip.scrollTo(index: folder.index)
            } else {
                syncFilmstripSelection()
            }
            if change == .thumbs && imageView.isFit { imageView.fit() }
        case .backdrop:
            applyBackdropStyle()
        case .liveText:
            scheduleLiveText(restart: true)
        case .hdr:
            // 解码方式变了，缓存里的图作废，当前这张重新解码
            loader.purge()
            showImage(resetToFit: false)
        case .rotation:
            // 设置里改了「保存修改」（例如切到覆盖原图）：当前已旋转的照片立刻按新设置生效
            rotationAutoSaveFailed = nil
            updateRotationBar()
        default: break
        }
    }

    private func refreshRawJPEGList() {
        defer { refreshGallery() }
        guard folder.folderURL != nil, cleanup == nil else { return }
        if !mainViewerActive { exitCompare() }
        let items = folder.items
        let picked = Set(filmstrip.collectionView.selectionIndexPaths.compactMap { path in
            items.indices.contains(path.item) ? items[path.item].url : nil
        })
        let anchor = stripAnchor.flatMap { items.indices.contains($0) ? items[$0].url : nil }
        let current = folder.current?.url
        let blockedBefore = Set(folder.allItems.map(\.url).filter { !folder.allowsSidecar(for: $0) })
        folder.refreshPairing()
        refreshPhotoSearchScope()
        let blockedNow = Set(folder.allItems.map(\.url).filter { !folder.allowsSidecar(for: $0) })
        for url in blockedBefore.symmetricDifference(blockedNow) {
            ratingCache[url] = nil
            folder.setRating(nil, url: url)
        }
        filmstrip.collectionView.reloadData()
        refreshFilmstripTimeline()
        if folder.current != nil {
            emptyState.isHidden = true
            updateControlsPresence()
            if folder.current?.url != current { showImage(resetToFit: true) }
            else {
                if let current, ratingCache[current] == nil { loadRating(for: current) }
                syncFilmstripSelection()
                updateSmartCache()
            }
        } else if current != nil {
            imageView.set(image: nil, resetToFit: true, isNew: true)
            emptyState.isHidden = false
            updateControlsPresence()
        }
        if picked.count > 1 {
            let selection = selectionPaths(for: picked)
            if !selection.isEmpty {
                filmstrip.collectionView.selectionIndexPaths = selection
                stripAnchor = selection.count > 1 ? anchor.flatMap(folder.index(of:)) : nil
                refreshExportControl()
            }
        }
        updateMarkedOnlyPill()
        updateHUD()
    }

    /// 工具条按钮的提示跟着自定义快捷键走
    private var shortcutTips: [(button: NSButton, base: String, action: ShortcutAction)] = []

    #if FLIPIC_PRO
    @objc func openWorkbench(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: folder.current?.url, in: view.window)
    }
    #endif

    @objc private func refreshShortcutTips() {
        pagingControls?.refreshShortcutTips()
        for t in shortcutTips { t.button.toolTip = Shortcuts.tooltip(t.base, t.action) }
        refreshExportControl()
    }

    private static func shortcutAction(for selector: Selector) -> ShortcutAction? {
        switch selector {
        case #selector(zoomIn(_:)): return .zoomIn
        case #selector(zoomOut(_:)): return .zoomOut
        case #selector(zoomActual(_:)): return .actualSize
        case #selector(rotateCCW(_:)): return .rotateCCW
        case #selector(rotateCW(_:)): return .rotateCW
        case #selector(straighten(_:)): return .straighten
        case #selector(toggleSlideshow(_:)): return .slideshow
        case #selector(toggleInfoPanel(_:)): return .info
        case #selector(toggleInfoLevel(_:)): return .infoLevel
        case #selector(toggleFilmstrip(_:)): return .filmstrip
        case #selector(toggleThumbnailGallery(_:)): return .thumbnailGallery
        case #selector(exportAs(_:)): return .exportAs
        case #selector(exportToFolder(_:)): return .exportFolder
        case #selector(renameCurrent(_:)): return .rename
        case #selector(trashCurrent(_:)): return .trash
        default: return nil
        }
    }

    // MARK: - 清理模式

    @objc func toggleCleanup(_ sender: Any?) {
        if let cleanup { cleanup.present(); return }
        if holdTransition(.cleanup, resume: { $0.toggleCleanup(nil) }) { return }
        guard let parent = view.window, parent.attachedSheet == nil, !isProcessing,
              let folderURL = folder.folderURL else { return }
        freezeFolderSearch()
        let source = folder.cleanupSource()
        exitCompare(releaseSearch: false)
        video.clear()
        stopSlideshow()
        imageView.endPeek()
        #if FLIPIC_PRO
        closeContentSearch()
        #endif
        weak var session: CleanupWindowController?
        let controller = CleanupWindowController(parent: parent, source: .folder(source)) { [weak self] changed in
            guard let self, let session, self.cleanup === session else { return }
            self.cleanup = nil
            self.exitCleanup(changed: changed, folderURL: folderURL)
        }
        session = controller
        cleanup = controller
        suspendCanvasTools()
        refreshDefaultPrompt()
        controller.present()
    }

    private func closeCleanupForTransition() {
        guard let controller = cleanup else { return }
        // The new source owns the next reload, even if finish delivers a late mutation callback.
        cleanup = nil
        controller.parentClosed()
    }

    private func exitCleanup(changed: Bool, folderURL: URL) {
        let wasSearch = frozenSelection != nil
        if changed && wasSearch { folderDidChange(removing: true) }
        releaseFolderSearch()
        if changed && !wasSearch {
            // 删过照片：重新列目录，尽量停在原来那张
            let cur = folder.current?.url
            let keep = cur.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            open(url: keep ?? folderURL)
        } else {
            refreshRawJPEGList()
            requestFolderScan()
            if currentIsVideo { video.show(folder.current?.url) }
            refreshInspectOverlays()
            refreshLUTPreview()
        }
        view.window?.makeFirstResponder(imageView)
    }

    /// 第一次打开 50 张以上的文件夹时提示一次清理模式
    private func showCleanupHintIfNeeded() {
        let key = "cleanupHintShown"
        guard folder.count >= 50, !UserDefaults.standard.bool(forKey: key),
              !CommandLine.arguments.contains(where: { $0.hasPrefix("--") }) else { return }
        UserDefaults.standard.set(true, forKey: key)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.flash(L10n.t("cleanup.tip", "照片很多？⌘⇧K 进入清理模式，找出重复、闭眼和模糊的照片"), seconds: 6)
        }
    }

    // MARK: - HUD 临时提示

    /// 自测用：最近一次 flash 的文字
    var debugLastFlash = ""

    @objc private func hudActionClicked() {
        let run = hudAction
        hudAction = nil
        hudActionButton.isHidden = true
        run?()
    }

    /// 自测用：点提示里的操作按钮（没有就返回 false）
    @discardableResult
    func debugClickFlashAction() -> Bool {
        guard !hudActionButton.isHidden, hudAction != nil else { return false }
        hudActionClicked()
        return true
    }

    var debugFlashActionTitle: String? { hudActionButton.isHidden ? nil : hudActionButton.title }

    /// action：提示下面带一个按钮（title 是按钮上的字），点了执行
    func flash(_ msg: String, seconds: Double = 2, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        debugLastFlash = msg
        isFlashing = true
        hudAction = action
        if let actionTitle, action != nil {
            hudActionButton.attributedTitle = NSAttributedString(string: actionTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.controlAccentColor])
            hudActionButton.isHidden = false
        } else {
            hudActionButton.isHidden = true
        }
        hudNameLabel.stringValue = msg
        hudDimsLabel.isHidden = true
        hudExifLabel1.isHidden = true
        hudExifLabel2.isHidden = true
        hudView.isHidden = false
        flashItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.isFlashing = false
            self?.hudActionButton.isHidden = true
            self?.hudAction = nil
            self?.updateHUD()
        }
        flashItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    // MARK: - 图中文字

    /// 停在一张照片上多久才分析：每翻一页都从头计时，连翻时一直往后推，不会分析
    private static let liveTextDwell: CFTimeInterval = 0.5

    /// restart：换了图（或旋转、改了设置），先收掉上一张的结果，从现在起重新计停留时间
    private func scheduleLiveText(restart: Bool = false) {
        guard let liveText else { return }
        if restart {
            liveText.reset()
            liveTextGen = -1
            liveTextStepAt = CFAbsoluteTimeGetCurrent()
        }
        liveTextWork?.cancel()
        liveTextWork = nil
        guard TextRecognition.autoAnalyze, liveTextGen != generation else { return }
        let wait = max(Self.liveTextDwell - (CFAbsoluteTimeGetCurrent() - liveTextStepAt), 0.05)
        let gen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            self.liveTextWork = nil
            self.startLiveTextIfSettled()
        }
        liveTextWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// 只分析停下来以后屏幕上的清晰图（预览；放大后已经换成原图就用原图），草图、动图、对比、清理、放映时都不分析
    private func startLiveTextIfSettled() {
        guard let liveText, TextRecognition.autoAnalyze, !currentIsVideo, liveTextGen != generation, shown == .sharp, !rapidPaging,
              mainViewerActive, cleanup == nil, !slideshow.playing, !imageView.isAnimated, !isStraightening,
              let image = textSourceImage() else { return }
        liveTextGen = generation
        liveText.analyze(image)
    }

    /// 实测 7000 像素宽的图能分析，4500 万像素（8256 宽）的原图系统直接分析失败
    private static let textMaxPixel = 7000

    /// 识别文字用的图：屏幕上的图（放大后已经换成原图就是原图）；原图大到系统分析不了时，改用同一张的屏幕尺寸预览
    private func textSourceImage() -> CGImage? {
        guard let image = imageView.currentImage else { return nil }
        if max(image.width, image.height) <= Self.textMaxPixel { return image }
        guard let photo = folder.current,
              let pv = loader.cachedPreview(for: photo.url, maxPixel: previewPixelTarget, stamp: photo.thumbnailStamp) else { return nil }
        let turns = imageView.rotationTurns
        return turns == 0 ? pv : ImageLoader.rotated(pv, quarterTurns: turns)
    }

    /// 测试用：最近一次「复制图中全部文字」用的是现成的分析结果还是重新识别
    private(set) var debugCopyTextSource = ""

    /// 照片菜单、右键菜单：把整张图的文字放到剪贴板。这张已经分析过就直接用，否则现场识别
    @objc func copyAllText(_ sender: Any?) {
        guard TextRecognition.isAvailable, mainViewerActive, cleanup == nil, let image = textSourceImage() else { return }
        if let t = liveText?.transcript {
            debugCopyTextSource = "analysis"
            finishCopyText(TextRecognition.lines(of: t))
            return
        }
        debugCopyTextSource = "vision"
        TextRecognition.recognizeLines(in: image) { [weak self] lines in self?.finishCopyText(lines) }
    }

    /// 「编辑 › 拷贝」（⌘C）：照片上选中了文字时拷贝选中的部分；否则拷贝照片文件（多选时是选中的那些），
    /// 到访达里粘贴就是复制过去，也能粘贴到聊天窗口
    @objc func copy(_ sender: Any?) {
        if liveText?.hasTextSelection == true {
            liveText?.copySelection()
            return
        }
        copyPhotos()
    }

    /// 右键菜单「复制图片」：和 ⌘C 拷贝照片是同一件事，只是照片上选中了文字时也照样拷贝照片
    @objc func copyImage(_ sender: Any?) {
        copyPhotos()
    }

    /// 把照片文件（多选时是选中的那些）放到剪贴板。pb 只有自测才换成别的，免得动用户的剪贴板。
    /// 只拷一张照片时第一项另外带上图片数据（对方来要才解码），能粘贴到要像素的软件里；
    /// 访达认文件地址，粘贴仍是复制文件。多选、视频只放文件地址；藏起来的同名 RAW / JPG 照旧跟在后面
    func copyPhotos(to pb: NSPasteboard = .general) {
        let picked = actionURLs
        guard cleanup == nil, !picked.isEmpty else { return }
        let files = folder.withHiddenPartners(picked)
        pb.clearContents()
        if picked.count == 1, !Video.isVideo(picked[0]) {
            let first: NSPasteboardWriting = PhotoPasteboardProvider(url: picked[0]).makeItem()
            pb.writeObjects([first] + files.dropFirst().map { $0 as NSURL })
        } else {
            pb.writeObjects(files.map { $0 as NSURL })
        }
        let base = L10n.f("msg.copiedPhotos", "已拷贝 %d 张照片，可以到访达里粘贴", picked.count)
        flash(Trash.appendingTypes(base, files: files, photoCount: picked.count), seconds: 2.4)
    }

    private func finishCopyText(_ lines: [String]) {
        guard !lines.isEmpty else {
            flash(L10n.t("ocr.none", "图中没有识别到文字"))
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
        flash(lines.count == 1 ? L10n.t("ocr.copied1", "已复制 1 行文字") : L10n.f("ocr.copied", "已复制 %d 行文字", lines.count))
    }

    // MARK: - 旋转

    // 转完底部会一直显示「旋转还没保存」和保存按钮（RotationBar），不再只闪一下提示
    @objc func rotateCW(_ sender: Any?) {
        guard canRotateCanvas else { return }
        imageView.rotate(clockwise: 1)
    }

    @objc func rotateCCW(_ sender: Any?) {
        guard canRotateCanvas else { return }
        imageView.rotate(clockwise: -1)
    }

    // MARK: - 幻灯片放映

    var slideshowHeldByMenu: Bool { slideshow.heldByMenu }
    var slideshowActive: Bool { slideshow.active }

    @objc private func contextMenuDidBeginTracking(_ note: Notification) {
        slideshow.holdForMenu()
    }

    /// 菜单关掉在前、菜单项的动作在后：选的是「停止幻灯片放映」时这里先接着放，随后动作把它停掉。
    /// 用户自己暂停的不归这里管，菜单关了仍是暂停
    @objc private func contextMenuDidEndTracking(_ note: Notification) {
        guard slideshowHeldByMenu else { return }
        scheduleSlideshowTimer()
    }

    /// 自测用：暂停 / 继续、停止各发生过几次。测试窗口开在用户的桌面上，次数对不上说明有别的输入掺进来了
    private(set) var debugPauseToggles = 0
    private(set) var debugSlideshowStops = 0

    private func flashSlideshowHint(_ hint: SlideshowHint) {
        flash(hint.text, seconds: hint.duration)
    }

    private func toggleSlideshowPause() {
        guard slideshowActive, !slideshowHeldByMenu, view.window?.attachedSheet == nil else { return }
        debugPauseToggles += 1
        if slideshow.paused {
            scheduleSlideshowTimer()
            flashSlideshowHint(.resumed)
        } else {
            slideshow.pause()
            flashItem?.cancel()
            isFlashing = false
            updateHUD()
            slideshow.pauseIndicator.showPauseIndicator(in: view)
        }
    }

    @objc func toggleSlideshow(_ sender: Any?) {
        if slideshowActive {
            stopSlideshow()
        } else {
            startSlideshow()
        }
    }

    private func startSlideshow() {
        guard !slideshowActive, !holdTransition(.slideshow, resume: { $0.startSlideshow() }) else { return }
        exitCompare()
        imageView.endPeek()
        if let window = view.window, !window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(window)
        }
        imageView.onSingleClick = { [weak self] in self?.toggleSlideshowPause() }
        scheduleSlideshowTimer()
        updateSlideshowButton()
        setFilmstripFloating(true)
        flashSlideshowHint(.started(slideshowInterval))
        refreshDefaultPrompt()
    }

    static let slideshowIntervals = ViewerPeekSlideshowCoordinator.intervals
    static let slideshowFadeDurations: [Double] = [0.5, 1, 1.5, 2, 3]

    /// 幻灯片切换时渐变：和手动翻页的「翻页渐变」分开，默认开，默认 1 秒
    static var slideshowFade: Bool {
        get { !UserDefaults.standard.bool(forKey: "slideshowFadeOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "slideshowFadeOff") }
    }

    static var slideshowFadeDuration: Double {
        get {
            let v = UserDefaults.standard.double(forKey: "slideshowFadeDuration")
            return slideshowFadeDurations.contains(v) ? v : 1
        }
        set { UserDefaults.standard.set(newValue, forKey: "slideshowFadeDuration") }
    }

    private var advancingSlideshow = false

    /// 每张停留秒数，跨启动记住，默认 3 秒
    private var slideshowInterval: Int {
        get { ViewerPeekSlideshowCoordinator.interval(in: .standard) }
        set { UserDefaults.standard.set(newValue, forKey: ViewerPeekSlideshowCoordinator.intervalKey) }
    }

    private func scheduleSlideshowTimer() {
        slideshow.play(interval: slideshowInterval) { [weak self] in
            guard let self, self.eligibility(.page) == .allowed, self.cleanup == nil else { return }
            // 渐变不超过间隔的 80%，免得上一张还没淡完下一张就来了
            if Self.slideshowFade {
                self.imageView.pendingFadeDuration = min(Self.slideshowFadeDuration, Double(self.slideshowInterval) * 0.8)
            }
            if BenchProbe.traceNav { NSLog("TRACE slideshow tick interval=%d", self.slideshowInterval) }
            self.advancingSlideshow = true
            self.navigate(1)
            self.advancingSlideshow = false
        }
    }

    @objc func setSlideshowInterval(_ sender: NSMenuItem) {
        slideshowInterval = sender.tag
        // 放映中改间隔立即生效
        if slideshow.playing { scheduleSlideshowTimer() }
        flash(L10n.f("msg.slideInterval", "幻灯片间隔：每张 %d 秒", sender.tag))
    }

    private var filmstripFloating = false

    /// 放映时缩略图栏改成浮在图片上、随控件自动隐藏；停止放映后回到原位
    private func setFilmstripFloating(_ floating: Bool) {
        guard floating != filmstripFloating else { return }
        filmstripFloating = floating
        if floating {
            imageAboveFilmstrip.isActive = false
            imageToBottom.isActive = true
        } else {
            imageToBottom.isActive = false
            imageAboveFilmstrip.isActive = true
            filmstrip.alphaValue = 1
            filmstrip.isHidden = filmstripHeight.constant == 0
        }
        ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown)
        updateInfoDock(layoutNow: false)
        view.layoutSubtreeIfNeeded()
        imageView.fit()
        // 开始放映不叫出控件：浮着的缩略图栏跟着底部那组，鼠标移到底部才出来
        if floating && !bottomShown {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.4
                filmstrip.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                guard let self, self.filmstripFloating, !self.bottomShown else { return }
                self.filmstrip.isHidden = true
                self.updateInspectLayout()
            })
        }
    }

    func stopSlideshow() {
        guard slideshowActive else { return }
        imageView.onSingleClick = nil
        debugSlideshowStops += 1
        slideshow.stop()
        updateSlideshowButton()
        setFilmstripFloating(false)
        flashSlideshowHint(.stopped)
        refreshDefaultPrompt()
    }

    /// 贴合照片比例预览时点了绿灯（从访达双击打开就是这种预览）：先结束预览再进全屏。
    /// 以前预览没结束，翻页时还按照片比例去改窗口大小，全屏里就剩中间一块，四周全黑，文件名和工具条也跟着挤到中间（1.0.52 反馈）
    @objc private func windowWillEnterFullScreen(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window, imageView.isPeeking else { return }
        peekEndingForFullScreen = true
        imageView.endPeek()
        peekEndingForFullScreen = false
    }
    private var peekEndingForFullScreen = false
    private var frameAfterFullScreen: NSRect?

    @objc private func windowDidExitFullScreen(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        if let f = frameAfterFullScreen {
            frameAfterFullScreen = nil
            view.window?.setFrame(f, display: true, animate: false)
        }
        stopSlideshow()
        applyBackdropStyle()
        // 「只在全屏时铺满」：退出全屏回到整张放下
        if ZoomableImageView.fillMode == 1, imageView.isFit { imageView.fit() }
        placeFileName()
        refreshDefaultPrompt()
    }

    /// 进入全屏完成后再换底：在「将要进入」时换，进入失败（被取消）窗口就一直是不透明的
    @objc private func windowDidEnterFullScreen(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        applyBackdropStyle(fullScreen: true)
        if ZoomableImageView.fillMode == 1, imageView.isFit { imageView.fit() }
        placeFileName()
        refreshDefaultPrompt()
    }

    @objc private func windowWillClose(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        stopFolderSession()
    }

    func stopFolderSession() {
        guard !repairWriting else { return }
        resetMount()
        mismatchSheet?.closeDialog()
        gallery.invalidate()
        guard isViewLoaded else { return }
        exifRequest.invalidate()
        exifPanel.endFolderSession()
        NotificationCenter.default.removeObserver(self, name: Recents.didChange, object: nil)
        session.cancelRendering()
        filmstrip.tearDown()
        video.clear(notify: false)
        liveTextWork?.cancel()
        rotationAutoSave?.cancel()
        session.pendingRemovalCheck?.cancel()
        closeCleanupForTransition()
        liveShare?.cancel()
        folderWatcher.stop()
        watchedDirectory = nil
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        folderGeneration += 1
        generation += 1
        endRapidPaging()
        imageView.stopAnimation()
        resetFolderCanvas()
        closePhotoSearchForTransition()
        folder.closePhotoSearchIndexSource()
        stopSlideshow()
        #if FLIPIC_PRO
        contentSearchWindowWillClose()
        #endif
        // 贴合照片比例时关窗：先回到普通大小，记住的是普通窗口的位置和大小，不是那个照片形状的小窗
        if let saved = peekSaved {
            view.window?.minSize = saved.minSize
            view.window?.setFrame(saved.frame, display: false)
        }
    }

    // MARK: - 交给后期软件

    /// 设好的后期软件；被删了就当没设
    static var storedEditorAppURL: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: "editorAppPath"),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        set { UserDefaults.standard.set(newValue?.path, forKey: "editorAppPath") }
    }
    private var editorAppURL: URL? {
        get { Self.storedEditorAppURL }
        set { Self.storedEditorAppURL = newValue }
    }

    /// 中文句子里夹英文名时两侧加空格（在 Photoshop 中编辑），中文名不加（在预览中编辑）
    private static func spaced(_ name: String) -> String {
        guard L10n.t("menu.editIn", "在%@中编辑").hasPrefix("在"), name.contains(where: { $0.isASCII && $0.isLetter }) else { return name }
        return " \(name) "
    }

    static func appName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// 交给后期软件的文件：当前是 JPG 等、同名 RAW 也在时用 RAW，后期一般修 RAW
    private func editTargetURL() -> URL? {
        folder.current.map { editTargetURL(for: $0.url) }
    }

    /// 多选时交给后期软件的那些文件
    private func editTargetURLs() -> [URL] {
        var seen = Set<URL>()
        return actionURLs.map(editTargetURL(for:)).filter { seen.insert($0).inserted }
    }

    private func editTargetURL(for url: URL) -> URL {
        guard let partner = folder.ratingPartner(of: url), CleanupUnit.isRaw(partner),
              RawFileSafety.FileIdentity(at: partner) != nil else { return url }
        return partner
    }

    #if FLIPIC_PRO
    /// 工作台也用：同名 RAW 在就交 RAW
    static func editTarget(for url: URL) -> URL {
        if CleanupUnit.isRaw(url) { return url }
        let base = url.deletingPathExtension()
        for ext in CleanupUnit.rawExtensions.sorted() {
            for candidate in [base.appendingPathExtension(ext), base.appendingPathExtension(ext.uppercased())]
            where FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return url
    }

    #endif

    /// 测试用：不真的打开后期软件，只记下要送过去的文件
    var debugOpenedFiles: [URL]?

    /// 测试用：每次交给后期软件的（软件, 文件），一次调用记一条
    var debugOpenCalls: [(app: URL, files: [URL])] = []
    /// 测试用：一次开的照片太多时的确认，返回 true 就继续
    var debugConfirmMany: ((Int) -> Bool)?
    /// 一次打开超过这么多张先问一下
    static let openManyThreshold = 20

    private func open(_ files: [URL], with app: URL) {
        guard !files.isEmpty else { return }
        guard files.count > Self.openManyThreshold else { performOpen(files, with: app); return }
        if let confirm = debugConfirmMany {
            if confirm(files.count) { performOpen(files, with: app) }
            return
        }
        guard let w = view.window else { performOpen(files, with: app); return }
        let alert = NSAlert()
        alert.messageText = L10n.f("pro.openAllTitle", "一次打开 %d 张照片？", files.count)
        alert.informativeText = L10n.t("msg.openManyInfo", "照片多时后期软件可能要花一会儿。")
        alert.addButton(withTitle: L10n.t("pro.openAllGo", "打开"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.beginSheetModal(for: w) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.performOpen(files, with: app) }
        }
    }

    private func performOpen(_ files: [URL], with app: URL) {
        guard let first = files.first else { return }
        if debugOpenedFiles != nil { debugOpenedFiles = files; debugOpenCalls.append((app, files)); return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                if let error {
                    self?.flash(L10n.f("msg.openFailed", "无法用 %1$@ 打开：%2$@", Self.appName(app), error.localizedDescription), seconds: 4)
                } else if files.count > 1 {
                    self?.flash(L10n.f("pro.openedAll", "已把 %1$d 张照片送进 %2$@", files.count, Self.appName(app)), seconds: 3)
                } else {
                    self?.flash(L10n.f("msg.openedIn", "已用 %1$@ 打开 %2$@", Self.appName(app), first.lastPathComponent))
                }
            }
        }
    }

    /// ⌘E：用设好的后期软件打开当前照片（多选时是选中的那些）；还没设就先选一个
    @objc func openInEditor(_ sender: Any?) {
        let files = editTargetURLs()
        guard !files.isEmpty else { return }
        if let app = editorAppURL {
            open(files, with: app)
        } else {
            pickApplication { [weak self] app in
                self?.editorAppURL = app
                self?.open(files, with: app)
            }
        }
    }

    @objc func chooseEditor(_ sender: Any?) {
        pickApplication { [weak self] app in
            self?.editorAppURL = app
            self?.flash(L10n.f("msg.editorSet", "后期软件：%@ · ⌘E 打开当前照片", Self.appName(app)), seconds: 3)
        }
    }

    /// 测试用：代替选软件的面板，直接给出选中的软件
    var debugPickApplication: ((@escaping (URL) -> Void) -> Void)?

    func pickApplication(_ done: @escaping (URL) -> Void) {
        if let hook = debugPickApplication { hook(done); return }
        guard let window = view.window else { return }
        Self.pickApplication(in: window, done)
    }

    static func pickApplication(in window: NSWindow, _ done: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = L10n.t("panel.chooseEditor", "选择后期软件")
        panel.prompt = L10n.t("panel.choose", "选择")
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { done(url) }
        }
    }

    /// 打开方式：选中的照片能用哪些软件打开。多选时取这几张文件类型的共同可用软件；
    /// 设好的后期软件排第一并打勾，接着是系统默认软件，其余按名字排。选一个软件就把选中的全部一次交给它，不改后期软件的设置
    func populateOpenWithMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard cleanup == nil else { return }
        let files = editTargetURLs()
        guard let first = files.first else { return }
        let target = OpenWithSelection(owner: self, generation: folderGeneration, revision: selectionRevision, files: files)
        let ws = NSWorkspace.shared
        var samples: [URL] = []
        var seenExt = Set<String>()
        for f in files where seenExt.insert(f.pathExtension.lowercased()).inserted { samples.append(f) }
        var apps = ws.urlsForApplications(toOpen: samples[0])
        for s in samples.dropFirst() {
            let ok = Set(ws.urlsForApplications(toOpen: s).map(\.path))
            apps = apps.filter { ok.contains($0.path) }
        }
        let me = Bundle.main.bundleURL.lastPathComponent
        let defaultApp = ws.urlForApplication(toOpen: first)
        let editor = editorAppURL
        var seen = Set<String>()
        apps = apps.filter { $0.lastPathComponent != me && seen.insert(Self.appName($0)).inserted }
        func rank(_ u: URL) -> Int { u.path == editor?.path ? 0 : (u == defaultApp ? 1 : 2) }
        apps.sort { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            return Self.appName(a).localizedStandardCompare(Self.appName(b)) == .orderedAscending
        }
        // 设好的后期软件系统没列出来也放在第一位，用户自己选的
        if let editor, !apps.contains(where: { $0.path == editor.path }), editor.lastPathComponent != me {
            apps.insert(editor, at: 0)
        }
        for app in apps {
            let it = NSMenuItem(title: Self.appName(app), action: #selector(openWithMenuItem(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = target.with(app)
            let icon = ws.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            it.image = icon
            if app.path == editor?.path { it.state = .on }
            menu.addItem(it)
        }
        menu.addItem(.separator())
        let other = NSMenuItem(title: L10n.t("menu.openWithOther", "其他…"), action: #selector(openWithOther(_:)), keyEquivalent: "")
        other.target = self
        other.representedObject = target
        menu.addItem(other)
    }

    private struct OpenWithSelection {
        weak var owner: ViewerViewController?
        let generation: Int
        let revision: Int
        let files: [URL]
        var application: URL?

        func with(_ app: URL) -> Self {
            var copy = self
            copy.application = app
            return copy
        }
    }

    private func acceptsOpenWith(_ selection: OpenWithSelection) -> Bool {
        let context = ViewerCommandContext()
        return context.canOpenWith && context.folder === self && selection.owner === self &&
            folderGeneration == selection.generation && selectionRevision == selection.revision && editTargetURLs() == selection.files
    }

    @objc private func openWithMenuItem(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? OpenWithSelection, let app = target.application,
              acceptsOpenWith(target) else { return }
        open(target.files, with: app)
    }

    @objc private func openWithOther(_ sender: Any?) {
        guard let target = (sender as? NSMenuItem)?.representedObject as? OpenWithSelection,
              acceptsOpenWith(target) else { return }
        pickApplication { [weak self] app in
            guard let self, self.acceptsOpenWith(target) else { return }
            self.open(target.files, with: app)
        }
    }

    /// 图片上的右键菜单：交给后期软件、打开方式，以及常用的几项
    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, to parent: NSMenu = menu) {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
            it.target = self
            parent.addItem(it)
        }
        add(L10n.t("menu.editChoose", "在后期软件中编辑…"), #selector(openInEditor(_:)))
        let openWith = NSMenuItem(title: L10n.t("menu.openWith", "打开方式"), action: nil, keyEquivalent: "")
        let sub = NSMenu(title: openWith.title)
        sub.delegate = self
        openWith.submenu = sub
        menu.addItem(openWith)
        menu.addItem(.separator())
        // 标题跟着放映状态换，见 validateMenuItem
        add(L10n.t("menu.slideshow", "幻灯片放映"), #selector(toggleSlideshow(_:)))
        menu.addItem(.separator())
        let photo = NSMenuItem(title: L10n.t("menu.photo", "照片"), action: nil, keyEquivalent: "")
        let photoMenu = NSMenu(title: photo.title)
        add(L10n.t("photoSearch.field", "搜索照片"), #selector(showPhotoSearch(_:)), to: photoMenu)
        add(L10n.t("menu.beforeAfter", "修图前后对比"), #selector(toggleBeforeAfter(_:)), to: photoMenu)
        add(L10n.t("lut.panel.title", "LUT 滤镜"), #selector(toggleLUTPanel(_:)), to: photoMenu)
        photoMenu.addItem(.separator())
        add(L10n.t("menu.mergePairs", "合并显示 JPG 和 RAW"), #selector(toggleRawJPEGMerge(_:)), to: photoMenu)
        add(L10n.t("menu.switchPair", "切换看 JPG / RAW"), #selector(switchRawJPEGMember(_:)), to: photoMenu)
        photo.submenu = photoMenu
        menu.addItem(photo)
        let rating = NSMenuItem(title: L10n.t("menu.rating", "评分"), action: nil, keyEquivalent: "")
        let ratingMenu = buildRatingMenu()
        for it in ratingMenu.items { it.target = self }
        rating.submenu = ratingMenu
        menu.addItem(rating)
        let tags = NSMenuItem(title: L10n.t("menu.tags", "颜色标签"), action: nil, keyEquivalent: "")
        let tagMenu = Self.buildTagMenu()
        for it in tagMenu.items { it.target = self }
        tags.submenu = tagMenu
        menu.addItem(tags)
        add(markMenuTitle, #selector(toggleMark(_:)))
        add(L10n.t("menu.markedOnly", "只看已标记"), #selector(toggleMarkedOnly(_:)))
        let sortItem = NSMenuItem(title: L10n.t("menu.sort", "排序方式"), action: nil, keyEquivalent: "")
        sortItem.submenu = buildSortMenu()
        menu.addItem(sortItem)
        add(SinglePhotoExportPanel.copyTitle, #selector(exportAs(_:)))
        add(L10n.t("exp.preset.menu", "导出预设") + "…", #selector(showExportPresets(_:)))
        add(L10n.t("menu.exportFolder", "导出到文件夹…"), #selector(exportToFolder(_:)))
        add(L10n.t("menu.copyImage", "复制图片"), #selector(copyImage(_:)))
        add(L10n.t("menu.share", "分享…"), #selector(shareCurrent(_:)))
        if liveMovie != nil { add(LiveShare.title, #selector(shareLivePhoto(_:))) }
        if TextRecognition.isAvailable { add(L10n.t("menu.copyText", "复制图中全部文字"), #selector(copyAllText(_:))) }
        menu.addItem(.separator())
        add(L10n.t("mm.menuFixFallback", "修正错误后缀"), #selector(fixCurrentExtension(_:)))
        add(L10n.t("menu.reveal", "在 Finder 中显示"), #selector(revealInFinder(_:)))
        add(L10n.t("menu.trash", "移到废纸篓"), #selector(trashCurrent(_:)))
        // 只盯这一个菜单的开和关（子菜单不单独通知）；不用 delegate，「打开方式」子菜单的 delegate 不受影响
        NotificationCenter.default.addObserver(self, selector: #selector(contextMenuDidBeginTracking(_:)), name: NSMenu.didBeginTrackingNotification, object: menu)
        NotificationCenter.default.addObserver(self, selector: #selector(contextMenuDidEndTracking(_:)), name: NSMenu.didEndTrackingNotification, object: menu)
        return menu
    }

    // MARK: - 评分

    /// 读过的评分；写入后同步更新，避免每次翻页都去读文件
    private var ratingRevision = 0
    var ratingCache: [URL: Int] = [:]
    let ratingQueue = DispatchQueue(label: "flipic.rating", qos: .userInitiated)
    private var pendingRatingRequests: [URL: UUID] = [:]

    var currentRating: Int { folder.current.flatMap { ratingCache[$0.url] } ?? 0 }

    func loadRating(for url: URL) {
        if ratingCache[url] != nil { updateRatingLabel(); return }
        updateRatingLabel()
        let hasSide = folder.allowsSidecar(for: url) && folder.hasSidecar(for: url)
        let side = folder.xmpFiles[Rating.sidecarStem(for: url)]
        let revision = ratingRevision
        let gen = folderGeneration
        ratingQueue.async { [weak self] in
            guard let res = DiskIO.run(for: url, priority: .background,
                                       isCancelled: { [weak self] in self?.folderGeneration != gen }, {
                Rating.readBoth(url, hasSidecar: hasSide, sidecar: side)
            }) else { return }
            let (r, label) = res
            DispatchQueue.main.async {
                guard let self, self.folderGeneration == gen, self.ratingCache[url] == nil else { return }
                guard self.ratingRevision == revision else {
                    if self.folder.current?.url == url { self.loadRating(for: url) }
                    return
                }
                self.ratingCache[url] = r
                self.folder.setRating(r, url: url)
                if let label {
                    let cur = self.folder.tagColors(for: [url])[url] ?? TagColorSet()
                    if !cur.contains(label) {
                        self.folder.setTagColors(cur.with(label, on: true), url: url)
                        self.refreshTags()
                    }
                }
                if self.folder.current?.url == url { self.updateRatingLabel() }
            }
        }
    }

    /// 同名的 RAW 和 JPG 当成一张照片，一起打分
    func ratingTargets(for url: URL) -> [URL] {
        [url] + (folder.ratingPartner(of: url).map { [$0] } ?? [])
    }

    func setRating(_ stars: Int, for selection: [URL]? = nil) {
        guard !volumeOffline else { return }
        guard cleanup == nil, !isProcessing, folder.current != nil else { return }
        let selection = selection ?? actionURLs
        var seen = Set<URL>()
        var groups: [QueuedRating.Group] = []
        for url in selection where !seen.contains(url) {
            let members = ratingTargets(for: url)
            groups.append(QueuedRating.Group(members))
            seen.formUnion(members)
        }
        let targets = groups.flatMap(\.targets)
        guard let directory = targets.first?.deletingLastPathComponent() else { return }
        let writes = QueuedRating.Request(targets)
        let request = UUID()
        let generation = folderGeneration
        for t in targets {
            pendingRatingRequests[t] = request
            ratingCache[t] = stars
            folder.setRating(stars, url: t)
        }
        updateRatingLabel()
        flash(stars == 0 ? L10n.t("rating.cleared", "已取消评分") : Rating.stars(stars), seconds: 1.2)
        if !exifPanel.isHidden { updateExifPanel() }
        ratingQueue.async { [weak self] in
            let actual = writes.perform {
                let inventory = RawFileSafety.Directory(at: directory)
                let failed = groups.filter { !$0.write(stars, inventory: inventory, histories: writes.histories) }.flatMap(\.targets)
                let current = failed.isEmpty ? nil : RawFileSafety.Directory(at: directory)
                return Dictionary(uniqueKeysWithValues: failed.map { url in
                    let side = current?.sidecar(for: url)
                    return (url, Rating.readBoth(url, hasSidecar: side != nil, sidecar: side).rating)
                })
            }
            // Embedded ratings publish a new JPEG before its watcher event arrives.
            // Only adopt a version that still matches our own write receipt.
            let published = targets.reduce(into: [URL: FolderWatcher.Stamp]()) { result, url in
                if actual[url] == nil, let stamp = FolderWatcher.stamp(of: url), FolderWatcher.isOwnWrite(url, stamp) {
                    result[url] = stamp
                }
            }
            DispatchQueue.main.async {
                writes.release()
                guard let self else { return }
                let owned = targets.filter { self.pendingRatingRequests[$0] == request }
                for url in owned { self.pendingRatingRequests[url] = nil }
                guard self.folderGeneration == generation else { return }
                self.folder.applyStamps(published)
                let errors = owned.filter { actual[$0] != nil }
                guard !errors.isEmpty else { return }
                for url in errors {
                    self.ratingCache[url] = actual[url]
                    self.folder.setRating(actual[url], url: url)
                }
                self.updateRatingLabel()
                if !self.exifPanel.isHidden { self.updateExifPanel() }
                self.flash(errors.contains { Volumes.info(for: $0)?.readOnly == true }
                           ? L10n.t("rating.readOnly", "这张卡是只读的，评分没有写入")
                           : L10n.f("rating.failed", "评分没能写入：%@", errors.map(\.lastPathComponent).joined(separator: "、")), seconds: 4)
            }
        }
    }

    @objc func setRatingMenu(_ sender: NSMenuItem) {
        let currentOnly = sender.menu === cornerBar.rating.menu
        setRating(sender.tag, for: currentOnly ? folder.current.map { [$0.url] } : nil)
    }

    @objc private func showFolderRatingMenu(_ sender: NSButton) {
        sender.menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    private func buildFolderRatingMenu() -> NSMenu {
        let menu = buildRatingMenu()
        for item in menu.items { item.target = self }
        func add(_ title: String, _ action: Selector, to parent: NSMenu) -> NSMenuItem {
            let item = parent.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        menu.addItem(.separator())
        _ = add(Self.markMenuTitle(false), #selector(toggleMark(_:)), to: menu)
        menu.addItem(.separator())
        _ = add(L10n.t("menu.markedOnly", "只看已标记"), #selector(toggleMarkedOnly(_:)), to: menu)
        let filter = menu.addItem(withTitle: L10n.t("menu.ratingFilter", "只看星级"), action: nil, keyEquivalent: "")
        let levels = NSMenu(title: filter.title)
        filter.submenu = levels
        _ = add(L10n.t("menu.ratingFilterAll", "全部照片"), #selector(setRatingFilter(_:)), to: levels)
        levels.addItem(.separator())
        for n in (1...5).reversed() {
            let title = L10n.f("menu.ratingAtLeast", "%@及以上", String(repeating: "★", count: n))
            add(title, #selector(setRatingFilter(_:)), to: levels).tag = n
        }
        return menu
    }

    /// 工具条左侧的星星：随控件一起出现，没评分不显示
    private let ratingLabel = NSTextField(labelWithString: "")

    /// 底部居中常驻的星级：评过分的照片一直显示。工具条出来时它往上让到工具条上方，工具条隐藏后落回原位；
    /// 设置里可以关掉，关掉后改在工具条里显示
    private let ratingBadge = ViewerRatingBadge()
    private var ratingBadgeBottom: NSLayoutConstraint!

    func ratingBadgeOffset(controls: Bool) -> CGFloat {
        if controls && Self.showToolbar { return -(8 + max(toolbarView.fittingSize.height, 44) + 8) - defaultPromptLift }
        // 放映时缩略图栏隐藏了，星级落到屏幕底部
        return filmstripFloating ? filmstripHeight.constant - 14 : -14
    }

    /// 底部工具条和右上角按钮会不会出来（工具条设置不是「不显示」）；关掉后只用快捷键和菜单，文件名、左右翻页箭头照常按区域出现
    static var showToolbar: Bool {
        get { toolbarMode != .never }
        set {
            if !newValue { toolbarMode = .never } else if toolbarMode == .never { toolbarMode = .edges }
        }
    }

    static var showRatingBadge: Bool {
        get { !UserDefaults.standard.bool(forKey: "ratingBadgeHidden") }
        set { UserDefaults.standard.set(!newValue, forKey: "ratingBadgeHidden") }
    }

    private func buildRatingBadge() {
        view.addSubview(ratingBadge)
        buildMarkBadge()
        buildTagBadge()
        buildMarkedOnlyPill()
    }

    static let starColor = NSColor(calibratedRed: 1.0, green: 0.8, blue: 0.25, alpha: 1)

    func updateRatingLabel() {
        let r = currentRating
        let badge = Self.showRatingBadge
        ratingBadge.showRating(r, visible: badge && peekSaved == nil && cleanup == nil && compareView == nil)
        // 刚出现时按当前工具条状态放，免得工具条正显示着却落在它下面
        if !ratingBadge.isHidden { ratingBadgeBottom.constant = ratingBadgeOffset(controls: bottomShown) }
        // 标记固定在左下角，不随工具条移动，也不受「底部显示星级」开关影响
        markBadge.isHidden = !(folder.current?.marked ?? false) || peekSaved != nil || cleanup != nil || compareView != nil
        if compareView != nil { refreshCompareInfo() }
        markBadgeBottom.constant = ratingBadgeOffset(controls: false)
        updateTagBadge()
        #if FLIPIC_PRO
        updateFilmVisibility()
        #endif
        ratingLabel.stringValue = Rating.stars(r)
        ratingLabel.isHidden = r == 0 || badge
        // 进出对比、清理模式都会走到这里
        refreshDefaultPrompt()
    }

    /// 「评分」子菜单：5 星到 1 星，最后是未评分，当前评分打勾
    func buildRatingMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.t("menu.rating", "评分"))
        for n in stride(from: 5, through: 1, by: -1) {
            let it = NSMenuItem(title: Rating.stars(n), action: #selector(setRatingMenu(_:)), keyEquivalent: "")
            it.tag = n
            menu.addItem(it)
        }
        menu.addItem(.separator())
        let none = NSMenuItem(title: L10n.t("rating.none", "未评分"), action: #selector(setRatingMenu(_:)), keyEquivalent: "")
        none.tag = 0
        menu.addItem(none)
        return menu
    }

    // MARK: - 挑片标记

    static let markColor = NSColor(calibratedRed: 0.3, green: 0.82, blue: 0.45, alpha: 1)
    /// 左下角的绿色勾：这张标记过。放在角上不挡照片中间和工具条
    private let markBadge = NSVisualEffectView()
    private var markBadgeBottom: NSLayoutConstraint!

    private func buildMarkBadge() {
        markBadge.material = .hudWindow
        markBadge.blendingMode = .withinWindow
        markBadge.state = .active
        markBadge.wantsLayer = true
        markBadge.layer?.cornerRadius = 8
        markBadge.layer?.masksToBounds = true
        markBadge.translatesAutoresizingMaskIntoConstraints = false
        markBadge.isHidden = true
        let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold)) ?? NSImage())
        icon.contentTintColor = Self.markColor
        let text = NSTextField(labelWithString: L10n.t("ui.marked", "已标记"))
        text.font = .systemFont(ofSize: 12, weight: .medium)
        text.textColor = .labelColor
        let stack = NSStackView(views: [icon, text])
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        markBadge.addSubview(stack)
        view.addSubview(markBadge)
        markBadgeBottom = markBadge.bottomAnchor.constraint(equalTo: filmstrip.topAnchor, constant: -14)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: markBadge.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: markBadge.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: markBadge.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: markBadge.bottomAnchor, constant: -5),
            markBadge.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            markBadgeBottom,
        ])
    }

    /// 左下角、标记旁边的颜色标签圆点：当前这张有访达颜色标签时显示；没有标记时贴着左边，有标记时排在它右边
    private let tagBadge = NSVisualEffectView()
    private let tagBadgeDots = TagDotsView()
    private var tagBadgeAfterMark: NSLayoutConstraint!
    private var tagBadgeAtEdge: NSLayoutConstraint!

    private func buildTagBadge() {
        tagBadge.material = .hudWindow
        tagBadge.blendingMode = .withinWindow
        tagBadge.state = .active
        tagBadge.wantsLayer = true
        tagBadge.layer?.cornerRadius = 8
        tagBadge.layer?.masksToBounds = true
        tagBadge.translatesAutoresizingMaskIntoConstraints = false
        tagBadge.isHidden = true
        tagBadgeDots.diameter = 11
        tagBadgeDots.step = 15
        tagBadgeDots.translatesAutoresizingMaskIntoConstraints = false
        tagBadge.addSubview(tagBadgeDots)
        view.addSubview(tagBadge)
        tagBadgeAfterMark = tagBadge.leadingAnchor.constraint(equalTo: markBadge.trailingAnchor, constant: 8)
        tagBadgeAtEdge = tagBadge.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14)
        NSLayoutConstraint.activate([
            tagBadgeDots.leadingAnchor.constraint(equalTo: tagBadge.leadingAnchor, constant: 8),
            tagBadgeDots.trailingAnchor.constraint(equalTo: tagBadge.trailingAnchor, constant: -8),
            tagBadgeDots.centerYAnchor.constraint(equalTo: tagBadge.centerYAnchor),
            tagBadge.topAnchor.constraint(equalTo: markBadge.topAnchor),
            tagBadge.bottomAnchor.constraint(equalTo: markBadge.bottomAnchor),
            tagBadgeAtEdge,
        ])
    }

    private func updateTagBadge() {
        let colors = folder.current?.tagColors.colors ?? []
        tagBadgeDots.colors = colors
        tagBadge.isHidden = colors.isEmpty || peekSaved != nil || cleanup != nil || compareView != nil
        tagBadge.toolTip = colors.map(\.title).joined(separator: "、")
        // 两个约束同一时刻只开一个；先关后开，免得中途互相顶着
        tagBadgeAfterMark.isActive = false
        tagBadgeAtEdge.isActive = false
        (markBadge.isHidden ? tagBadgeAtEdge : tagBadgeAfterMark).isActive = true
    }

    /// 自测用：左下角颜色标签圆点、提示条文字、顶部筛选条
    var debugTagBadge: (hidden: Bool, colors: [TagColor]) { (tagBadge.isHidden, tagBadgeDots.colors) }
    var debugFlashText: String { hudNameLabel.stringValue }
    var debugFilterPill: (hidden: Bool, text: String) { (markedOnlyPill.isHidden, markedOnlyLabel.stringValue) }

    static func markMenuTitle(_ marked: Bool) -> String {
        marked ? L10n.t("menu.unmark", "取消标记") : L10n.t("menu.mark", "标记这张")
    }

    /// 多选时菜单写明是几张
    private var markMenuTitle: String {
        let picked = stripPicked
        guard !picked.isEmpty else { return Self.markMenuTitle(folder.current?.marked ?? false) }
        return pickedAllMarked(picked) ? L10n.f("menu.unmarkPicked", "取消标记选中的 %d 张", picked.count)
            : L10n.f("menu.markPicked", "标记选中的 %d 张", picked.count)
    }

    private struct PendingMark {
        var confirmed: Bool
        var count: Int
        let stamp: FolderWatcher.Stamp?
    }

    private var pendingMarks: [URL: PendingMark] = [:]
    private var markGeneration = 0

    private static func markStampMatches(_ current: FolderWatcher.Stamp?, _ expected: FolderWatcher.Stamp?) -> Bool {
        guard let current, let expected, current.modified == expected.modified, current.size == expected.size else { return false }
        if current.fileID != nil || expected.fileID != nil { return current.fileID == expected.fileID }
        return true
    }

    private static func markRequestMatches(_ current: FolderWatcher.Stamp?, _ expected: FolderWatcher.Stamp?) -> Bool {
        if current == nil && expected == nil { return true }
        return markStampMatches(current, expected)
    }

    private func invalidatePendingMarks(for urls: Set<URL>) {
        for url in urls { pendingMarks[url] = nil }
    }

    private func pickedAllMarked(_ picked: [URL]) -> Bool {
        let set = Set(picked)
        return folder.items.filter { set.contains($0.url) }.allSatisfy(\.marked)
    }

    private var canToggleGalleryMark: Bool { cleanup == nil && folder.current != nil }

    private func galleryMarkURLs(_ panel: ThumbnailGalleryView) -> [URL] {
        panel.selectedIDs().compactMap { id in
            guard case .file(let url) = id else { return nil }
            return url
        }
    }

    private func galleryMarkTitle(_ panel: ThumbnailGalleryView) -> String {
        let urls = galleryMarkURLs(panel)
        guard !urls.isEmpty else { return Self.markMenuTitle(folder.current?.marked ?? false) }
        return pickedAllMarked(urls) ? L10n.f("menu.unmarkPicked", "取消标记选中的 %d 张", urls.count)
            : L10n.f("menu.markPicked", "标记选中的 %d 张", urls.count)
    }

    private func toggleGalleryMark(_ panel: ThumbnailGalleryView) {
        toggleMark(urls: galleryMarkURLs(panel))
    }

    /// 标记 / 取消标记当前照片；多选时选中的几张有没标的就全标上，都标过就全取消；同名的 RAW 和 JPG 一起标
    @objc func toggleMark(_ sender: Any?) {
        guard !volumeOffline else { return }
        let currentOnly = (sender as? NSMenuItem).map { $0.menu === cornerBar.rating.menu } ?? false
        if !currentOnly, let panel = gallery.panel {
            guard canToggleGalleryMark, panel.canMark else { return }
            toggleGalleryMark(panel)
            return
        }
        guard cleanup == nil, let item = folder.current else { return }
        let picked = currentOnly ? [] : stripPicked
        toggleMark(urls: picked.isEmpty ? [item.url] : picked)
    }

    private func toggleMark(urls selection: [URL]) {
        guard !selection.isEmpty else { return }
        let on = !pickedAllMarked(selection)
        var targets: [URL] = []
        for u in selection { for t in ratingTargets(for: u) where !targets.contains(t) { targets.append(t) } }
        let targetURLs = Set(targets)
        let previouslyMarked = Set(folder.allItems.lazy.filter { $0.marked && targetURLs.contains($0.url) }.map(\.url))
        var knownStamps = [URL: FolderWatcher.Stamp]()
        knownStamps.reserveCapacity(folder.allItems.count)
        for item in folder.allItems {
            if let stamp = item.thumbnailStamp { knownStamps[item.url] = stamp }
        }
        let generation = folderGeneration
        if markGeneration != generation {
            pendingMarks.removeAll()
            markGeneration = generation
        }
        for t in targets {
            let stamp = knownStamps[t]
            if var state = pendingMarks[t], Self.markRequestMatches(state.stamp, stamp) {
                state.count += 1
                pendingMarks[t] = state
            } else {
                pendingMarks[t] = PendingMark(confirmed: previouslyMarked.contains(t), count: 1, stamp: stamp)
            }
            folder.setMarked(on, url: t)
        }
        refreshMarks()
        let count = folder.markedCount
        // 在存储卡上标记：记在这台电脑里、不写卡。这次运行里第一次标时说一声，以后不再说
        let onCard = on && !CardMarks.noticeShown && targets.first.map { CardMarks.usesAppSide($0) } == true
        if onCard {
            CardMarks.noticeShown = true
            flash(L10n.f("msg.markedCard", "已标记 · 共 %d 张。标记记在这台电脑上，没有写进存储卡", count), seconds: 3.5)
        } else {
            flash(on ? L10n.f("msg.marked", "已标记 · 共 %d 张", count) : L10n.f("msg.unmarked", "已取消标记 · 共 %d 张", count),
                  seconds: 1.2)
        }
        ratingQueue.async { [weak self] in
            let results = targets.map { url -> (url: URL, expected: FolderWatcher.Stamp?, result: Marks.Result?, valid: Bool) in
                let expected = knownStamps[url]
                guard let current = FolderWatcher.stamp(of: url), Self.markStampMatches(current, expected) else {
                    return (url, expected, nil, false)
                }
                let result = Marks.setResult(on, for: url)
                if result == .ok { FolderWatcher.noteOwnWrite(url) }
                let after = FolderWatcher.stamp(of: url)
                return (url, expected, result, Self.markStampMatches(after, expected))
            }
            DispatchQueue.main.async {
                guard let self, self.folderGeneration == generation else { return }
                // ratingQueue delivers results in order. Only the last request owns the visible mark.
                var failed: [URL] = []
                var stale: Set<URL> = []
                var readOnly = false
                for entry in results {
                    let url = entry.url
                    guard var state = self.pendingMarks[url],
                          Self.markRequestMatches(state.stamp, entry.expected) else { continue }
                    guard entry.valid, let result = entry.result else {
                        self.pendingMarks[url] = nil
                        stale.insert(url)
                        continue
                    }
                    if result == .ok { state.confirmed = on }
                    state.count -= 1
                    if state.count > 0 {
                        self.pendingMarks[url] = state
                        continue
                    }
                    self.pendingMarks[url] = nil
                    guard result != .ok else { continue }
                    self.folder.setMarked(state.confirmed, url: url)
                    failed.append(url)
                    if result == .readOnly { readOnly = true }
                }
                if !stale.isEmpty { self.folderDidChange() }
                guard !failed.isEmpty else { return }
                self.refreshMarks()
                self.flash(readOnly ? L10n.t("msg.markReadOnly", "这张卡是只读的，原来打的标记没法取消")
                           : L10n.f("msg.markFailed", "标记没能写入：%@", failed.map(\.lastPathComponent).joined(separator: "、")), seconds: 4)
            }
        }
    }

    /// 只看已标记 / 显示全部
    @objc func toggleMarkedOnly(_ sender: Any?) {
        guard cleanup == nil, folder.totalCount > 0 else { return }
        exitCompare()
        let on = !folder.markedOnly
        guard folder.setMarkedOnly(on) else {
            let key = Shortcuts.combo(for: .mark)?.display
            flash(key.map { L10n.f("msg.noMarks", "还没有标记的照片，看图时按 %@ 标记", $0) }
                  ?? L10n.t("msg.noMarksMenu", "还没有标记的照片"), seconds: 2.5)
            return
        }
        filterDidChange()
    }

    /// 筛选条件变了：重建缩略图栏、显示符合条件的那张，顶部计数跟着变
    func filterDidChange() {
        selectionRevision &+= 1
        defer { refreshGallery() }
        refreshPhotoSearchScope(invalidate: true)
        prefetchedURLs.removeAll()
        filmstrip.collectionView.reloadData()
        filmstrip.scrollTo(index: folder.index)
        showImage(resetToFit: true)
        updateMarkedOnlyPill()
        // 进入筛选时顶部的计数已经说明了，退出时才提示一下
        if folder.filter == nil { flash(L10n.f("msg.markedOnlyOff", "显示全部 %d 张", folder.count), seconds: 1.5) }
    }

    /// 「只看星级」菜单：tag 是最低星级，0 是全部；再选一次同一档回到全部
    @objc func setRatingFilter(_ sender: NSMenuItem) { applyRatingFilter(sender.tag) }

    func applyRatingFilter(_ n: Int, done: (() -> Void)? = nil) {
        guard cleanup == nil, folder.totalCount > 0 else { return }
        exitCompare()
        if n == 0 || folder.filter == .minRating(n) {
            if folder.filter != nil, folder.setFilter(nil) { filterDidChange() }
            done?()
            return
        }
        let finish = { [weak self] in
            guard let self else { return }
            guard self.folder.setFilter(.minRating(n)) else {
                self.flash(L10n.f("msg.noRatingMatch", "没有%@及以上的照片", Rating.stars(n).replacingOccurrences(of: "☆", with: "")), seconds: 2.5)
                done?()
                return
            }
            self.filterDidChange()
            done?()
        }
        loadMissingRatings(finish)
    }

    /// 星级只在翻到某张时才读，要按星级处理整个文件夹前先把没读过的都读一遍（只读元数据，很快）
    func loadMissingRatings(_ then: @escaping () -> Void) {
        let missing = folder.urlsMissingRating
        guard !missing.isEmpty else { then(); return }
        if missing.count > 40 { flash(L10n.t("msg.readingRatings", "正在读取评分…"), seconds: 5) }
        let gen = folderGeneration
        let sidecars = folder.xmpStems
        let revision = ratingRevision
        let sidecarFiles = folder.xmpFiles
        let blockedSidecars = Set(missing.filter { !folder.allowsSidecar(for: $0) })
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var values = [(Int, TagColor?)](repeating: (0, nil), count: missing.count)
            values.withUnsafeMutableBufferPointer { buf in
                DiskIO.forEach(missing) { i in
                    let u = missing[i]
                    let hasSide = !blockedSidecars.contains(u) && sidecars.contains(Rating.sidecarStem(for: u))
                    if let res = DiskIO.run(for: u, priority: .background, isCancelled: { [weak self] in self?.folderGeneration != gen }, {
                        Rating.readBoth(u, hasSidecar: hasSide, sidecar: sidecarFiles[Rating.sidecarStem(for: u)])
                    }) {
                        buf[i] = res
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.folderGeneration == gen else { return }
                guard self.ratingRevision == revision else { self.loadMissingRatings(then); return }
                var updates = [(url: URL, rating: Int?, label: TagColor?)]()
                updates.reserveCapacity(missing.count)
                for (u, (r, label)) in zip(missing, values) {
                    let rating = self.ratingCache[u] ?? r
                    self.ratingCache[u] = rating
                    updates.append((u, rating, label))
                }
                let tagChanged = self.folder.applyRatingMetadata(updates)
                if tagChanged { self.refreshTags() }
                then()
            }
        }
    }

    /// 标记变了以后刷新底部徽章、缩略图上的勾和顶部计数，不重建缩略图栏
    func refreshMarks() {
        updateRatingLabel()
        for case let cell as FilmstripItem in filmstrip.collectionView.visibleItems()
        where folder.items.indices.contains(cell.itemIndex) {
            cell.setMarked(folder.items[cell.itemIndex].marked)
        }
        if let panel = gallery.panel {
            panel.updateMarks(Dictionary(uniqueKeysWithValues: folder.items.map { (.file($0.url), $0.marked) }))
        }
        updateMarkedOnlyPill()
    }

    /// 「只看已标记」时顶部居中的计数，点一下回到显示全部
    private let markedOnlyPill = NSVisualEffectView()
    private let markedOnlyLabel = NSTextField(labelWithString: "")
    private let markedOnlyPillIcon = NSImageView()

    private func buildMarkedOnlyPill() {
        markedOnlyPill.material = .hudWindow
        markedOnlyPill.blendingMode = .withinWindow
        markedOnlyPill.state = .active
        markedOnlyPill.wantsLayer = true
        markedOnlyPill.layer?.cornerRadius = 8
        markedOnlyPill.layer?.masksToBounds = true
        markedOnlyPill.translatesAutoresizingMaskIntoConstraints = false
        markedOnlyPill.isHidden = true
        let icon = markedOnlyPillIcon
        icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        icon.contentTintColor = Self.markColor
        markedOnlyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        markedOnlyLabel.textColor = .labelColor
        let close = NSButton(title: L10n.t("ui.showAll", "显示全部"), target: self, action: #selector(clearFilter(_:)))
        close.isBordered = false
        close.font = .systemFont(ofSize: 12)
        close.contentTintColor = .secondaryLabelColor
        let stack = NSStackView(views: [icon, markedOnlyLabel, close])
        stack.spacing = 6
        stack.setCustomSpacing(12, after: markedOnlyLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        markedOnlyPill.addSubview(stack)
        view.addSubview(markedOnlyPill)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: markedOnlyPill.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: markedOnlyPill.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: markedOnlyPill.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: markedOnlyPill.bottomAnchor, constant: -5),
            markedOnlyPill.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            markedOnlyPill.topAnchor.constraint(equalTo: cornerBar.bottomAnchor, constant: 6),
        ])
    }

    @objc func clearFilter(_ sender: Any?) {
        if folder.filter != nil, folder.setFilter(nil) { filterDidChange() }
    }

    func updateMarkedOnlyPill() {
        markedOnlyPill.isHidden = folder.filter == nil || cleanup != nil || photoSearchController?.isMounted == true
        #if FLIPIC_PRO
        // 按内容查找时顶部是搜索框，不显示这一条
        contentSearchFilterDidChange()
        if case .content = folder.filter { markedOnlyPill.isHidden = true }
        #endif
        switch folder.filter {
        case .colorTag(let c):
            markedOnlyPillIcon.isHidden = false
            markedOnlyPillIcon.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            markedOnlyPillIcon.contentTintColor = c.color
            markedOnlyLabel.stringValue = L10n.f("ui.tagPill", "只看「%1$@」标签 · %2$d / %3$d", c.title, folder.matchingCount, folder.totalCount)
        case .minRating(let n):
            markedOnlyPillIcon.isHidden = true
            markedOnlyLabel.stringValue = L10n.f("ui.ratingPill", "只看%1$@及以上 · %2$d / %3$d",
                                                 String(repeating: "★", count: n), folder.matchingCount, folder.totalCount)
        #if FLIPIC_PRO
        case .nameList:
            markedOnlyPillIcon.isHidden = false
            markedOnlyPillIcon.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            markedOnlyPillIcon.contentTintColor = .controlAccentColor
            markedOnlyLabel.stringValue = L10n.f("ui.nameListPill", "清单匹配 · %1$d / %2$d",
                                                 folder.matchingCount, folder.totalCount)
        #endif
        default:
            markedOnlyPillIcon.isHidden = false
            markedOnlyPillIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            markedOnlyPillIcon.contentTintColor = Self.markColor
            markedOnlyLabel.stringValue = L10n.f("ui.markedOnlyPill", "只看已标记 · %1$d / %2$d",
                                                 folder.markedCount, folder.totalCount)
        }
    }

    // MARK: - 导出到文件夹

    /// 复制还是移动，记住上次的选择
    static var exportFolderMoves: Bool {
        get { UserDefaults.standard.bool(forKey: "exportFolderMoves") }
        set { UserDefaults.standard.set(newValue, forKey: "exportFolderMoves") }
    }

    /// 测试用：跳过选文件夹的面板，直接导出到这里
    var debugExportTarget: URL?

    /// 把当前显示的照片（筛选中就是筛出来的那些）复制或移动到一个文件夹
    @objc func exportToFolder(_ sender: Any?) {
        if let panel = gallery.panel {
            panel.exportSelected(sender)
            return
        }
        beginFolderExport(explicitURLs: nil)
    }

    private func exportGallerySelection(_ urls: [URL]) {
        beginFolderExport(explicitURLs: urls)
    }

    private func beginFolderExport(explicitURLs: [URL]?) {
        guard folder.count > 0, !isProcessing, let source = folder.current?.url.deletingLastPathComponent() else { return }
        guard !needsReselection else { flash(RawFileSafety.unverifiedMessage); return }
        let picked = explicitURLs ?? stripPicked
        exitCompare()
        let shown = explicitURLs ?? (picked.isEmpty ? folder.items.map(\.url) : picked)
        let urls = folder.withHiddenPartners(shown)
        let visible = folder.items, generation = folderGeneration, revision = selectionRevision
        let reviewTransfer = transferReview(urls)
        let summary = picked.isEmpty ? exportSummary(count: shown.count) + "\n" + Self.folderExportScope
            : L10n.f("exp.f.summaryPicked", "导出选中的 %d 张照片", picked.count)
        let stillCurrent = { [weak self] in
            guard let self, self.folderGeneration == generation, self.selectionRevision == revision,
                  (explicitURLs != nil || self.stripPicked == picked),
                  self.folder.withHiddenPartners(shown) == urls else { return false }
            let current = self.folder.items
            return visible.count == current.count && zip(visible, current).allSatisfy {
                $0.url == $1.url && $0.thumbnailStamp == $1.thumbnailStamp
            }
        }
        isProcessing = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let review = reviewTransfer()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProcessing = false
                guard stillCurrent() else { self.flash(RawFileSafety.unverifiedMessage); return }
                self.confirmFolderExport(urls, from: source, summary: summary, stillCurrent: stillCurrent,
                                         expected: review.identities, selectedCompanions: review.companions)
            }
        }
    }

    private func confirmFolderExport(_ urls: [URL], from source: URL, summary: String, stillCurrent: @escaping () -> Bool,
                                     expected: [URL: RawFileSafety.FileIdentity], selectedCompanions: [URL: [URL]]) {
        let known = folder.knownPhotoFiles
        let folderGen = folderGeneration
        if let target = debugExportTarget {
            runFolderExport(urls, to: target, from: source, move: Self.exportFolderMoves,
                            known: known, expected: expected, selectedCompanions: selectedCompanions, folderGen: folderGen)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("exp.f.prompt", "导出到这里")
        panel.message = summary
        let copy = NSButton(radioButtonWithTitle: L10n.t("exp.f.copy", "复制（原文件留在这里）"), target: nil, action: nil)
        let move = NSButton(radioButtonWithTitle: L10n.t("exp.f.move", "移动（从这里移走）"), target: nil, action: nil)
        copy.state = Self.exportFolderMoves ? .off : .on
        move.state = Self.exportFolderMoves ? .on : .off
        // 两个单选按钮共用同一个 action 才会互斥
        copy.action = #selector(exportModeChanged(_:)); copy.target = self
        move.action = #selector(exportModeChanged(_:)); move.target = self
        let row = NSStackView(views: [copy, move])
        row.spacing = 18
        row.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        panel.accessoryView = row
        panel.isAccessoryViewDisclosed = true
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard let self, resp == .OK, let target = panel.url else { return }
            guard stillCurrent(), !self.isProcessing else { self.flash(RawFileSafety.unverifiedMessage); return }
            Self.exportFolderMoves = move.state == .on
            self.runFolderExport(urls, to: target, from: source, move: move.state == .on,
                                 known: known, expected: expected, selectedCompanions: selectedCompanions, folderGen: folderGen)
        }
    }

    @objc private func exportModeChanged(_ sender: NSButton) {}

    static var folderExportScope: String {
        L10n.t("exp.f.scope", "单选时导出当前显示的全部照片。多选时只导出所选照片。")
    }

    private func exportSummary(count: Int) -> String {
        switch folder.filter {
        case .marked: return L10n.f("exp.f.summaryMarked", "导出当前显示的 %d 张照片（已标记的）", count)
        case .colorTag(let c): return L10n.f("exp.f.summaryTag", "导出当前显示的 %1$d 张照片（「%2$@」标签）", count, c.title)
        case .minRating(let n): return L10n.f("exp.f.summaryRating", "导出当前显示的 %1$d 张照片（%2$@及以上）", count, String(repeating: "★", count: n))
        case nil: return L10n.f("exp.f.summaryVisible", "导出当前显示的全部 %d 张照片", count)
        #if FLIPIC_PRO
        case .content(let m): return L10n.f("exp.f.summaryContent", "导出当前显示的 %1$d 张照片（按内容查找「%2$@」）", count, m.query)
        case .nameList: return L10n.f("exp.f.summaryNameList", "导出当前显示的 %d 张照片（文件名清单匹配）", count)
        #endif
        }
    }

    /// 同名的一组文件（比如 RAW 的星级旁车 .xmp）一起走，用同一个新名字；目标里已有同名文件时加编号，不覆盖。
    /// 在后台线程跑；progress 收到已处理的张数
    /// 跟着照片一起复制、移动、删除的附属文件（Pro 里可以设扩展名）；nil 时只带星级用的 .xmp
    static var linkedFiles: ((URL) -> [URL])?

    /// 跟照片绑在一起的文件：实况照片的同名 .MOV，视频的低清代理 / 遥测字幕 / 缩略图 / 元数据（见 VideoCompanions），加上 Pro 里设的附属文件
    static func companions(of url: URL) -> [URL] {
        var out: [URL] = []
        if let mov = LivePhoto.movie(for: url) {
            out.append(mov)
            out.append(contentsOf: VideoCompanions.files(of: mov))
        }
        for f in VideoCompanions.files(of: url) where !out.contains(f) { out.append(f) }
        for f in linkedFiles?(url) ?? [] where !out.contains(f) { out.append(f) }
        return out
    }

    private static func sidecarExists(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    /// 主文件 main 换成名字 newStem（不带扩展名）时，同组的文件 f 该叫什么：视频附属文件按相机的命名规则（GoPro 的 GL…、索尼的 …M01），其余同名换扩展名
    static func companionName(_ f: URL, main: URL, newStem: String) -> String {
        if f != main,
           let n = VideoCompanions.renamed(f.lastPathComponent, oldStem: main.deletingPathExtension().lastPathComponent, newStem: newStem) {
            return n
        }
        return f.pathExtension.isEmpty ? newStem : newStem + "." + f.pathExtension
    }

    static func companionRenames(of old: URL, to new: URL, sidecar: URL?, includingUnchanged: Bool = false) throws -> [RawFileSafety.FileMove] {
        var files = companions(of: old).filter { !RawFileSafety.isSidecar($0) }
        if let sidecar, sidecarExists(sidecar), includingUnchanged || RawFileSafety.exactStem(old) != RawFileSafety.exactStem(new) {
            files.append(sidecar)
        }
        let base = new.deletingPathExtension()
        var moves: [RawFileSafety.FileMove] = []
        for f in files {
            let dest = base.deletingLastPathComponent().appendingPathComponent(companionName(f, main: old, newStem: base.lastPathComponent))
            // The inventory resolves directory aliases. Keep the exact entry name and never follow a leaf link.
            let stationary = dest.lastPathComponent.utf8.elementsEqual(f.lastPathComponent.utf8) &&
                RawFileSafety.parent(of: dest) == RawFileSafety.parent(of: f)
            if stationary && !includingUnchanged { continue }
            guard let identity = RawFileSafety.FileIdentity(at: f),
                  stationary ? identity.stillMatches(dest) : !RawFileSafety.pathExists(dest) else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            moves.append(RawFileSafety.FileMove(source: f, destination: stationary ? f : dest, identity: identity))
        }
        return moves
    }

    static func renamePhoto(from source: URL, to destination: URL, known: [URL],
                            expected: [URL: RawFileSafety.FileIdentity]? = nil,
                            reversing previous: [RawFileSafety.FileMove]? = nil,
                            migrateMark: (URL, URL) -> Bool = CardMarks.rename(from:to:)) throws -> [RawFileSafety.FileMove] {
        if LivePhoto.movie(for: destination) != nil, RawFileSafety.GroupKey(source) != RawFileSafety.GroupKey(destination) {
            throw RawFileSafety.safetyError(RawFileSafety.linkedMessage)
        }
        if let reason = RawFileSafety.validRename(from: source, to: destination, known: known) {
            throw RawFileSafety.safetyError(reason)
        }
        guard let identity = RawFileSafety.FileIdentity(at: source),
              let directory = RawFileSafety.Directory(at: RawFileSafety.parent(of: source)) else {
            throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
        }
        if source.pathExtension.lowercased() == "mov",
           directory.members(of: source).contains(where: { LivePhoto.movie(for: $0) != nil }) {
            throw RawFileSafety.safetyError(RawFileSafety.linkedMessage)
        }
        let companions = try companionRenames(of: source, to: destination, sidecar: directory.sidecar(for: source),
                                                includingUnchanged: true)
        var members = [RawFileSafety.FileMove(source: source, destination: destination, identity: identity)] + companions
        if let expected {
            guard expected.count == members.count,
                  members.allSatisfy({ expected[$0.source]?.matchesSnapshot($0.identity) == true }) else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
        }
        if let previous {
            // Never adopt a newly attached companion or rename a replacement at the same path.
            guard members.count == previous.count else { throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage) }
            members = try members.map { move in
                guard let original = previous.first(where: {
                    $0.destination.lastPathComponent == move.source.lastPathComponent &&
                    RawFileSafety.parent(of: $0.destination) == RawFileSafety.parent(of: move.source)
                }), original.identity.matchesSnapshot(move.identity),
                   RawFileSafety.parent(of: original.source) == RawFileSafety.parent(of: move.destination) else {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                guard original.source == move.source || !RawFileSafety.pathExists(original.source) else {
                    throw RawFileSafety.safetyError(RawFileSafety.restoreCollisionMessage)
                }
                return RawFileSafety.FileMove(source: move.source, destination: original.source, identity: move.identity)
            }
        }
        let sources = Set(members.map(\.source))
        guard RawFileSafety.parent(of: source) == RawFileSafety.parent(of: destination),
              sources.count == members.count,
              Set(members.map(\.destination)).count == members.count,
              !directory.changesPairing(adding: members.map(\.source), removing: sources),
              !directory.changesPairing(adding: members.map(\.destination), removing: sources) else {
            throw RawFileSafety.safetyError(RawFileSafety.linkedMessage)
        }
        // A stationary camera proxy participates in review and undo, but never in rename(2).
        let moves = members.filter { $0.source != $0.destination }
        var receipt = [RawFileSafety.FileMove]()
        try RawFileSafety.moveTogether(moves) { count in
            guard count == moves.count else { return }
            receipt = try members.map { member in
                guard let stamp = RawFileSafety.FileIdentity(at: member.destination),
                      member.identity.isSameFile(as: stamp),
                      member.source != member.destination || member.identity.matchesSnapshot(stamp) else {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                return .init(source: member.source, destination: member.destination, identity: stamp)
            }
            if !migrateMark(source, destination) {
                throw RawFileSafety.safetyError(L10n.f("msg.markFailed", "标记没能写入：%@", source.lastPathComponent))
            }
        }
        return receipt
    }

    private typealias TransferGroup = (base: String, main: URL, files: [URL])

    private static func transferGroups(_ urls: [URL], move: Bool, knownGroups: [RawFileSafety.GroupKey: [URL]],
                                       selectedCompanions: [URL: [URL]]) -> ([TransferGroup], Int, String?) {
        var inventories: [URL: RawFileSafety.Directory] = [:]
        for directory in Set(urls.map { $0.deletingLastPathComponent() }) {
            inventories[directory] = RawFileSafety.Directory(at: directory)
        }
        var groups: [TransferGroup] = []
        var groupIndex: [URL: Int] = [:]
        var failed = 0
        var blockedReason: String?
        var seen = Set<URL>()
        for u in urls where seen.insert(u).inserted {
            let stem = u.deletingPathExtension()
            guard let inventory = inventories[u.deletingLastPathComponent()] else {
                failed += 1
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                continue
            }
            if move, let reason = RawFileSafety.destructiveBlock(
                for: [u], known: knownGroups[RawFileSafety.GroupKey(u)] ?? [], leaveSidecars: true
            ) {
                failed += 1
                blockedReason = blockedReason ?? reason
                continue
            }
            let siblings = inventory.members(of: u)
            let hasRAW = siblings.contains(where: CleanupUnit.isRaw)
            var files = [u]
            if let side = inventory.sidecar(for: u), sidecarExists(side) {
                files.append(side)
            } else if CleanupUnit.isRaw(u), siblings.contains(where: { $0.pathExtension.lowercased() == "xmp" }) {
                failed += 1
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                continue
            }
            var associated = companions(of: u)
            let selected = selectedCompanions[u] ?? []
            // Never assign a previously eligible XMP to a new owner after the panel opened.
            if selected.contains(where: { RawFileSafety.isSidecar($0) && !files.contains($0) }) {
                failed += 1
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                continue
            }
            associated += selected
            for f in associated where !files.contains(f) {
                if hasRAW, f.pathExtension.lowercased() == "xmp", RawFileSafety.stem(f) == RawFileSafety.stem(u) { continue }
                files.append(f)
            }
            if let gi = groupIndex[stem] {
                for f in files where !groups[gi].files.contains(f) { groups[gi].files.append(f) }
                // 同名的照片和视频在一组时按视频的规则给附属文件起名
                if Video.isVideo(u) { groups[gi].main = u }
            } else {
                groupIndex[stem] = groups.count
                groups.append((stem.lastPathComponent, u, files))
            }
        }
        return (groups, failed, blockedReason)
    }

    static func deliverySnapshot(_ urls: [URL]) -> [URL: RawFileSafety.FileIdentity]? {
        deliveryPlan(urls)?.snapshot
    }

    static func deliveryPlan(_ urls: [URL]) -> (snapshot: [URL: RawFileSafety.FileIdentity], groupCount: Int)? {
        let (groups, failed, _) = transferGroups(urls, move: false, knownGroups: [:], selectedCompanions: [:])
        guard failed == 0, !groups.isEmpty else { return nil }
        let files = Set(groups.flatMap(\.files))
        let snapshot = RawFileSafety.FileIdentity.snapshot(Array(files))
        return snapshot.count == files.count ? (snapshot, groups.count) : nil
    }

    static func transfer(_ urls: [URL], to target: URL, move: Bool,
                         known: [URL] = [], expected: [URL: RawFileSafety.FileIdentity]? = nil,
                         selectedCompanions: [URL: [URL]] = [:], favorite: DeliveryFolder? = nil,
                         rating: RatingDelivery.Job? = nil, progress: ((Int) -> Void)? = nil)
        -> (done: Set<URL>, failed: Int, files: [URL], blockedReason: String?) {
        let fm = FileManager.default
        let originals = Set(urls)
        if let favorite, move || !favorite.available || !favorite.matches(target) {
            return ([], urls.count, [], L10n.t("delivery.unavailable", "无法访问常用文件夹。请检查磁盘连接或重新添加文件夹。"))
        }
        if !move && favorite != nil && !selectedCompanions.isEmpty {
            let current = CopySidecars.find(urls)
            guard selectedCompanions.allSatisfy({ owner, files in
                files.allSatisfy { current.files[owner]?.contains($0) == true }
            }) else { return ([], urls.count, [], RawFileSafety.unverifiedMessage) }
        }
        let knownGroups = Dictionary(grouping: known + urls, by: RawFileSafety.GroupKey.init)
        let (groups, initialFailures, initialReason) = transferGroups(urls, move: move, knownGroups: knownGroups,
                                                                    selectedCompanions: selectedCompanions)
        var failed = initialFailures, blockedReason = initialReason
        guard !groups.isEmpty else { return ([], failed, [], blockedReason) }
        if !move, let expected, !Set(expected.keys).isSubset(of: groups.flatMap(\.files)) {
            return ([], urls.count, [], RawFileSafety.unverifiedMessage)
        }
        if let favorite {
            let files = groups.flatMap(\.files)
            guard failed == 0, favorite.matches(target), let expected, Set(files) == Set(expected.keys),
                  expected.allSatisfy({ $0.value.stillMatches($0.key) }) else {
                return ([], urls.count, [], RawFileSafety.unverifiedMessage)
            }
            let capacity = try? target.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            guard DeliveryFolder.hasSpace(for: files, available: capacity) else {
                return ([], urls.count, [], CocoaError(.fileWriteOutOfSpace).localizedDescription)
            }
        } else {
            try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
        var done = Set<URL>()
        var movedAll: [URL] = []
        var processed = failed
        for g in groups {
            if rating?.cancelled() == true { break }
            let previousFailures = failed
            let count = g.files.filter { originals.contains($0) }.count
            defer {
                processed += count
                progress?(processed)
                rating?.finishGroup(in: failed == previousFailures ? favorite : nil, reason: blockedReason)
            }
            if move {
                let known = g.files.flatMap { knownGroups[RawFileSafety.GroupKey($0)] ?? [] }
                if let reason = RawFileSafety.destructiveBlock(for: g.files, known: known, leaveSidecars: true) {
                    blockedReason = blockedReason ?? reason
                    failed += count
                    continue
                }
            }
            guard favorite?.matches(target) != false, let destination = RawFileSafety.Directory(at: target) else {
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                failed += count
                continue
            }
            guard let destinations = destination.availableDestinations(in: target, base: g.base, names: { name in
                g.files.map { file in
                    if favorite != nil, ["dop", "pp3"].contains(file.pathExtension.lowercased()) {
                        return name + file.lastPathComponent.dropFirst(g.base.count)
                    }
                    return companionName(file, main: g.main, newStem: name)
                }
            }) else {
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                failed += count
                continue
            }
            if let expected, g.files.contains(where: { expected[$0]?.stillMatches($0) != true }) {
                blockedReason = blockedReason ?? RawFileSafety.unverifiedMessage
                failed += count
                continue
            }
            if let rating, let favorite, let expected, !move {
                do {
                    try rating.copyGroup(g.files, to: destinations, in: favorite, originals: originals, expected: expected)
                    movedAll.append(contentsOf: g.files)
                    done.formUnion(g.files.filter(originals.contains))
                } catch {
                    failed += count
                    blockedReason = blockedReason ?? error.localizedDescription
                }
                continue
            }
            for (f, dest) in zip(g.files, destinations) {
                do {
                    let sourceMark = originals.contains(f) ? try CardMarks.transferMark(for: f) : nil
                    if favorite?.matches(target) == false {
                        throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                    }
                    if let expected, expected[f]?.stillMatches(f) != true {
                        throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                    }
                    if move {
                        try fm.moveItem(at: f, to: dest)
                    } else {
                        if favorite == nil, !originals.contains(f), RawFileSafety.FileIdentity(at: f) == nil {
                            throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                        }
                        try fm.copyItem(at: f, to: dest)
                    }
                    // The file has transferred even if its mark needs recovery.
                    movedAll.append(f)
                    if originals.contains(f) { done.insert(f) }
                    if let sourceMark {
                        guard Marks.set(true, for: dest) else {
                            throw RawFileSafety.safetyError(L10n.f("msg.markFailed", "标记没能写入：%@", dest.lastPathComponent))
                        }
                        if move {
                            do { try sourceMark.removeAfterMove() }
                            catch { throw RawFileSafety.safetyError(L10n.f("msg.markFailed", "标记没能写入：%@", f.lastPathComponent)) }
                        }
                    }
                } catch {
                    if originals.contains(f) || RawFileSafety.isSidecar(f) || move || expected != nil { failed += 1 }
                    blockedReason = blockedReason ?? error.localizedDescription
                }
            }
        }
        return (done, failed, movedAll, blockedReason)
    }

    /// 移走的照片从列表里拿掉，显示剩下的；全移走了就回到全部照片或空状态
    func removeTransferred(_ done: Set<URL>) {
        guard !done.isEmpty else { return }
        for u in done { loader.evict(url: u) }
        folder.remove(urls: done)
        refreshPhotoSearchScope()
        prefetchedURLs.removeAll()
        filmstrip.collectionView.reloadData()
        if folder.count > 0 {
            showImage(resetToFit: true)
        } else if folder.filter != nil, folder.setFilter(nil), folder.count > 0 {
            // 筛出来的都移走了，回到剩下的全部照片
            filmstrip.collectionView.reloadData()
            showImage(resetToFit: true)
        } else {
            imageView.set(image: nil, resetToFit: true, isNew: true)
            emptyState.isHidden = false
            updateControlsPresence()
            emptyHint.stringValue = L10n.t("ui.noMore", "文件夹里没有更多图片了")
        }
        updateMarkedOnlyPill()
    }

    func runFolderExport(_ urls: [URL], to target: URL, from source: URL, move: Bool,
                                 known: [URL], expected: [URL: RawFileSafety.FileIdentity],
                                 selectedCompanions: [URL: [URL]], folderGen: Int, favorite: DeliveryFolder? = nil) {
        guard target.resolvingSymlinksInPath().standardizedFileURL.path
                != source.resolvingSymlinksInPath().standardizedFileURL.path else {
            flash(L10n.t("msg.exportSameFolder", "目标就是当前文件夹，换一个文件夹"), seconds: 3)
            return
        }
        isProcessing = true
        let total = urls.count
        Self.folderWrites.enter()
        ratingQueue.async { [weak self] in
            let (done, failed, movedAll, blocked) = Self.transfer(urls, to: target, move: move, known: known,
                expected: expected, selectedCompanions: selectedCompanions, favorite: favorite) { processed in
                guard total > 30, processed % 20 == 0 else { return }
                DispatchQueue.main.async { self?.flash(L10n.f("msg.batchProgress", "正在处理 %1$d / %2$d", processed, total), seconds: 5) }
            }
            DispatchQueue.main.async {
                defer { ViewerViewController.folderWrites.leave() }
                guard let self else { return }
                self.isProcessing = false
                if let blocked, done.isEmpty {
                    self.flash(blocked, seconds: 5)
                    return
                }
                let folderName = target.lastPathComponent
                let photoCount = Trash.photoCount(in: done)
                var msg = move ? L10n.f("msg.exportedMove", "已移动 %1$d 张到「%2$@」", photoCount, folderName)
                               : L10n.f("msg.exportedCopy", "已复制 %1$d 张到「%2$@」", photoCount, folderName)
                msg = Trash.appendingTypes(msg, files: movedAll, photoCount: photoCount)
                if failed > 0 { msg += " · " + L10n.f("msg.batchFailed", "%d 个文件没能处理", failed) }
                if let blocked { msg += " · " + blocked }
                if move, self.folderGeneration == folderGen { self.removeTransferred(done) }
                self.flash(msg, seconds: 3.5)
            }
        }
    }

    // MARK: - 并排对比

    /// 非 nil 时在并排对比：2 格或 4 格，各格缩放和位置同步，当前格的照片就是 folder.current
    var compareView: CompareView?
    #if FLIPIC_PRO
    /// 非 nil 时在修图前后对比
    var beforeAfter: BeforeAfterView?
    #else
    private lazy var beforeAfterComparison: EpiczBeforeAfterController = {
        let controller = EpiczBeforeAfterController()
        controller.onReturnToImage = { [weak self] url in
            guard let self, let index = self.folder.items.firstIndex(where: { $0.url == url }), index != self.folder.index else { return }
            self.goTo(index)
        }
        controller.onFirst = { [weak self] in self?.goFirst(nil) }
        controller.onLast = { [weak self] in self?.goLast(nil) }
        controller.onClose = { [weak self] in
            // Cleanup and grid comparison can take over in this same call stack.
            DispatchQueue.main.async { [weak self] in self?.resumeCanvasTools() }
        }
        return controller
    }()

    private var canOpenBeforeAfterComparison: Bool {
        guard canEnter(.beforeAfter), let url = folder.current?.url, let window = imageView.window,
              window.attachedSheet == nil, cleanup == nil, compareView == nil, border == nil,
              !isProcessing, savingURL == nil, !isStraightening, !imageView.isCropping,
              !currentIsVideo, !imageView.isAnimated, loader.cachedInfo(for: url)?.isAnimated != true else { return false }
        return ImageLoader.isSupportedExtension(url.lastPathComponent)
    }

    @objc func toggleBeforeAfter(_ sender: Any?) {
        if beforeAfterComparison.isActive {
            beforeAfterComparison.close(returningToPair: true)
            return
        }
        openComparison(delivery: nil)
    }

    @objc func compareDelivery(_ item: NSMenuItem) {
        guard let delivery = item.representedObject as? DeliveryFolder, stripPicked.isEmpty else { return }
        openComparison(delivery: delivery)
    }

    private func openComparison(delivery: DeliveryFolder?) {
        guard canOpenBeforeAfterComparison, !beforeAfterComparison.isActive, let current = folder.current?.url else { return }
        if holdTransition(.beforeAfter, resume: { $0.openComparison(delivery: delivery) }) { return }
        photoSearchController?.cancel()
        stopSlideshow()
        imageView.endPeek()
        beforeAfterComparison.open(in: view, sourceImageView: imageView, current: current,
                                   visible: folder.items.map(\.url), candidates: delivery == nil ? folder.allItems.map(\.url) : [],
                                   delivery: delivery)
        if beforeAfterComparison.isActive { suspendCanvasTools() }
    }
    #endif
    private var compareActive = 0
    /// 最后一次缩放 / 拖动后的状态；换图的格子照着它摆，nil 表示适应窗口
    private var compareState: ZoomableImageView.ViewState?
    private var compareRatingPending = Set<URL>()
    /// 换图时格子会先回到适应窗口，这个过程不同步给别的格
    private var compareLoading = false
    /// 关掉后各格单独缩放和拖动（⇧L 切换）
    private var compareSynced = true
    /// 测试用：当作按住了 ⌥
    private var debugOptionHeld = false

    @objc func toggleCompare(_ sender: Any?) {
        if let cv = compareView, cv.panes.count == 2 { exitCompare() } else { enterCompare(2) }
    }

    @objc func toggleCompare4(_ sender: Any?) {
        if compareView?.panes.count == min(4, folder.count) { exitCompare() } else { enterCompare(4) }
    }

    @objc func compareSelection(_ sender: NSMenuItem) {
        guard compareView == nil, filmstrip.collectionView.selectionIndexPaths.count >= 2 else { return }
        enterCompare(CompareView.counts.upperBound)
    }

    @objc func compareCount(_ sender: NSMenuItem) {
        guard CompareView.counts.contains(sender.tag) else { return }
        if compareView?.panes.count == min(sender.tag, folder.count) { exitCompare() }
        else { enterCompare(sender.tag, selectionLimit: sender.tag) }
    }

    private func enterCompare(_ want: Int, selectionLimit: Int = CompareView.counts.upperBound) {
        if holdTransition(.compare, resume: { $0.enterCompare(want, selectionLimit: selectionLimit) }) { return }
        #if FLIPIC_PRO
        exitBeforeAfter()
        #else
        beforeAfterComparison.close()
        #endif
        guard cleanup == nil, folder.count >= 2 else {
            flash(L10n.t("msg.compareNeedsTwo", "至少要两张照片才能并排对比"))
            return
        }
        freezeFolderSearch()
        video.clear()
        if slideshowActive { stopSlideshow() }
        imageView.endPeek()
        // C and Shift-C honor the whole selection. An explicit count takes its ordered prefix.
        let picked = compareView == nil
            ? filmstrip.collectionView.selectionIndexPaths.map(\.item).filter { folder.items.indices.contains($0) }.sorted()
            : []
        let usePicked = picked.count >= 2
        if picked.count > CompareView.counts.upperBound, selectionLimit == CompareView.counts.upperBound {
            flash(CompareView.limitMessage)
        }
        let n = usePicked ? min(picked.count, selectionLimit) : min(want, folder.count)
        prefetchQueue.cancelAllOperations()
        let cv: CompareView
        if let existing = compareView {
            cv = existing
            let active = cv.panes.first(where: \.isActive)?.url ?? folder.current?.url
            for i in cv.panes.indices.reversed() {
                guard let url = cv.panes[i].url, let index = folder.index(of: url), folder.items[index].url == url else {
                    cv.removePane(at: i)
                    continue
                }
                cv.panes[i].photoIndex = index
            }
            compareActive = cv.panes.firstIndex(where: { $0.url == active }) ?? 0
            for (i, pane) in cv.panes.enumerated() { configurePane(pane, at: i) }
        } else {
            cv = CompareView()
            cv.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(cv, positioned: .above, relativeTo: imageView)
            NSLayoutConstraint.activate([
                cv.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
                cv.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
                cv.topAnchor.constraint(equalTo: imageView.topAnchor),
                cv.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            ])
            compareView = cv
            compareState = nil
            imageView.isHidden = true
            suspendCanvasTools()
            setControlsVisible(false)
        }
        // 已有的格子保持原样，新加的格子接着往后放还没出现过的照片
        var used = cv.panes.map(\.photoIndex)
        let startCount = cv.panes.count
        // Keep the active photo in the last surviving pane when shrinking the grid.
        let activePhoto = cv.panes.indices.contains(compareActive) ? cv.panes[compareActive].photoIndex : nil
        // 格数一变格子大小就变，放大中的格子会保持绝对像素比例，看起来一下放大好几倍。
        // 记下各格相对适应窗口的缩放和中心，布局完照原样摆回去
        let states = cv.panes.map { $0.imageView.debugHasImage ? $0.imageView.viewState : nil }
        let shared = compareState
        compareLoading = true   // 布局引起的缩放变化不回传成共享状态
        cv.setPaneCount(n)
        if (startCount > 4) != (n > 4) {
            for pane in cv.panes { pane.imageView.resetDetailRequest() }
        }
        cv.layoutSubtreeIfNeeded()
        for (i, s) in states.prefix(n).enumerated() { if let s { cv.panes[i].imageView.applyViewState(s) } }
        compareLoading = false
        compareState = shared
        if startCount <= 4 && n > 4 {
            for pane in cv.panes.prefix(startCount) { loadPane(pane, index: pane.photoIndex) }
        }
        if n < startCount, compareActive >= n, let activePhoto {
            loadPane(cv.panes[n - 1], index: activePhoto)
            compareActive = n - 1
        }
        var next = startCount == 0 ? folder.index : (used.max() ?? folder.index) + 1
        for i in startCount..<max(startCount, n) {
            while used.contains(next % folder.count) { next += 1 }
            let idx = usePicked ? picked[i] : next % folder.count
            used.append(idx)
            configurePane(cv.panes[i], at: i)
            loadPane(cv.panes[i], index: idx)
            next += 1
        }
        // 两格时右边是「候选」，← → 换它，左边留着做参照
        compareActivate(startCount == 0 ? (n == 2 ? 1 : 0) : min(compareActive, n - 1))
        updateRatingLabel()
        refreshInspectOverlays()
    }

    func exitCompare() { exitCompare(releaseSearch: true) }

    private func exitCompare(releaseSearch: Bool) {
        #if FLIPIC_PRO
        exitBeforeAfter()
        #else
        beforeAfterComparison.close()
        #endif
        guard let cv = compareView else { return }
        for pane in cv.panes { pane.cancelPendingLoads() }
        cv.removeFromSuperview()
        compareView = nil
        compareState = nil
        compareSynced = true
        imageView.isHidden = false
        showImage(resetToFit: true)
        if releaseSearch { releaseFolderSearch() }
        view.window?.makeFirstResponder(imageView)
        if showingFolderSearch { controlVisibility.setZones(shownZones.union([.top])) }
        updateRatingLabel()
        refreshInspectOverlays()
    }

#if DEBUG
    func debugLoadComparisonPane(_ side: Int, index: Int) {
        guard let pane = compareView?.panes[side] else { return }
        configurePane(pane, at: side)
        loadPane(pane, index: index)
    }
#endif

    private func configurePane(_ pane: ComparePane, at i: Int) {
        let iv = pane.imageView
        iv.onMouseDown = { [weak self, weak pane] in
            guard let self, let pane, self.validPane(at: i) === pane else { return }
            self.compareActivate(i)
        }
        iv.onNavigate = { [weak self, weak pane] d in
            guard let self, let pane, self.validPane(at: i) === pane else { return }
            self.compareActivate(i)
            self.compareNavigate(d)
        }
        iv.onEscape = { [weak self] in self?.exitCompare() }
        iv.onComparePane = { [weak self, weak pane] in
            guard let self, let pane, self.validPane(at: i) === pane else { return }
            self.compareCyclePane()
        }
        // 删除键设成单个键（比如 ⌫）时对比里也能删，和 ⌘⌫ 走菜单一样
        iv.onTrash = { [weak self] in self?.trashCurrent(nil) }
        iv.onCommand = { [weak self] action in self?.perform(action) }
        iv.onToggleFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        iv.onToggleInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        iv.onToggleFullscreen = { [weak self] in
            guard let window = self?.view.window else { return }
            window.toggleFullScreen(window)
        }
        iv.onViewChange = { [weak self, weak pane] state, animated in
            guard let self, let pane, let cv = self.compareView, self.validPane(at: i) === pane,
                  !self.compareLoading, self.compareSynced else { return }
            let adjustOnly = NSEvent.modifierFlags.contains(.option) || self.debugOptionHeld
            cv.synchronize(from: pane, state: state, animated: animated, shared: &self.compareState, adjustOnly: adjustOnly)
            if adjustOnly { self.refreshCompareInfo() }
        }
        iv.onNeedsDetail = { [weak self, weak pane] in
            guard let self, let pane, let url = pane.url, let grid = self.compareView else { return }
            // One synced zoom requests detail in every pane. Bound the extra RAW decodes.
            let largeGrid = grid.panes.count > 4
            let id = pane.loadID
            let size = pane.imageView.pixelSizeOfDisplayedImage
            if largeGrid && max(size.width, size.height) >= 2048 { return }
            pane.detailOperation?.cancel()
            let loader = self.loader
            let operation = BlockOperation()
            pane.detailOperation = operation
            operation.addExecutionBlock { [weak pane, weak self, weak operation] in
                guard let operation, !operation.isCancelled, pane != nil, let info = loader.info(for: url),
                      let detail = largeGrid ? loader.preview(for: url, maxPixel: 2048).flatMap({ ImageExporter.scaled($0, longEdge: 2048) }) : loader.fullImage(for: url) else { return }
                DispatchQueue.main.async { [weak pane, weak self] in
                    guard let self, let pane, pane.loadID == id, pane.url == url, let panes = self.compareView?.panes,
                          panes.contains(pane), (panes.count > 4) == largeGrid, pane.detailOperation === operation else { return }
                    pane.detailOperation = nil
                    self.compareLoading = true
                    pane.imageView.set(image: detail, logicalSize: info.pixelSize, resetToFit: false, isNew: false)
                    self.compareLoading = false
                }
            }
            self.decodeQueue.addOperation(operation)
        }
    }

    /// 把第 index 张放进这一格，按其他格当前的缩放和位置摆好
    private func loadPane(_ pane: ComparePane, index: Int) {
        guard folder.items.indices.contains(index) else { return }
        let url = folder.items[index].url
        let stamp = folder.items[index].thumbnailStamp
        pane.cancelPendingLoads()
        pane.photoIndex = index
        pane.url = url
        let id = UUID()
        pane.loadID = id
        pane.loadError = nil
        refreshCompareInfo()
        // Larger grids share the decode queue. Avoid nine full-window RAW previews.
        let largeGrid = (compareView?.panes.count ?? 0) > 4
        let px = largeGrid ? min(previewPixelTarget, 1536) : previewPixelTarget
        // 换了照片：之前单独调的偏差作废；不同步时新照片沿用这一格原来的缩放和位置
        pane.resetAdjustment()
        let previous = pane.imageView.debugHasImage ? pane.imageView.viewState : nil
        let place: (CGImage, CGSize) -> Void = { [weak self, weak pane] img, size in
            guard let self, let pane, pane.loadID == id, self.compareView?.panes.contains(pane) == true else { return }
            pane.imageView.pendingFadeDuration = nil
            self.compareLoading = true
            pane.imageView.set(image: img, logicalSize: size, resetToFit: true, isNew: true)
            if let s = self.compareSynced ? self.compareState : previous { pane.imageView.applyViewState(s) }
            self.compareLoading = false
        }
        if let info = loader.cachedInfo(for: url),
           let hit = (largeGrid ? nil : loader.cachedFull(for: url)) ?? loader.cachedPreview(for: url, maxPixel: px, stamp: stamp),
           !largeGrid || max(hit.width, hit.height) <= 2048 {
            place(hit, info.pixelSize)
            return
        }
        compareLoading = true
        pane.imageView.pendingFadeDuration = 0
        pane.imageView.set(image: nil, resetToFit: true, isNew: true)
        compareLoading = false
        let loader = self.loader
        let operation = BlockOperation()
        pane.previewOperation = operation
        operation.addExecutionBlock { [weak self, weak pane, weak operation] in
            guard let operation, !operation.isCancelled,
                  let info = loader.info(for: url), let raw = loader.preview(for: url, maxPixel: px, thumbnailStamp: stamp),
                  let pv = largeGrid ? ImageExporter.scaled(raw, longEdge: 2048) : raw else {
                DispatchQueue.main.async { [weak self, weak pane] in
                    guard let pane, pane.loadID == id, pane.previewOperation === operation else { return }
                    pane.previewOperation = nil
                    pane.loadError = L10n.f("beforeAfter.unreadableImage", "无法打开「%@」。", url.lastPathComponent)
                    self?.refreshCompareInfo()
                }
                return
            }
            DispatchQueue.main.async {
                guard pane?.previewOperation === operation else { return }
                pane?.previewOperation = nil
                place(pv, info.pixelSize)
            }
        }
        decodeQueue.addOperation(operation)
    }

    private func validPane(at index: Int) -> ComparePane? {
        guard let cv = compareView, cv.panes.indices.contains(index) else { return nil }
        let pane = cv.panes[index]
        guard folder.items.indices.contains(pane.photoIndex), folder.items[pane.photoIndex].url == pane.url else { return nil }
        return pane
    }

    private func compareActivate(_ i: Int) {
        guard let cv = compareView, validPane(at: i) != nil else { return }
        compareActive = i
        for (j, p) in cv.panes.enumerated() { p.isActive = j == i }
        view.window?.makeFirstResponder(cv.panes[i].imageView)
        folder.jump(to: cv.panes[i].photoIndex)
        updateTitlePosition()
        syncFilmstripSelection()
        filmstrip.scrollTo(index: folder.index)
        if let url = folder.current?.url {
            view.window?.title = url.lastPathComponent
            fileNameBar.label.stringValue = url.lastPathComponent
            loadRating(for: url)
        }
        updateExifPanel()
        refreshCompareInfo()
    }

    /// 当前格换成前一张 / 后一张，跳过别的格已经在显示的
    private func compareNavigate(_ delta: Int) {
        guard let cv = compareView, let pane = validPane(at: compareActive), delta != 0 else { return }
        let n = folder.count
        let others = Set(cv.panes.enumerated().filter { $0.offset != compareActive }.map(\.element.photoIndex))
        var i = pane.photoIndex
        for _ in 0..<n {
            i = (i + delta.signum() + n) % n
            if !others.contains(i) { break }
        }
        guard i != pane.photoIndex, !others.contains(i) else { return }
        loadPane(pane, index: i)
        compareActivate(compareActive)
    }

    /// 点缩略图：放进当前格
    private func compareShow(_ index: Int) {
        guard let pane = validPane(at: compareActive), folder.items.indices.contains(index) else { return }
        loadPane(pane, index: index)
        compareActivate(compareActive)
    }

    /// 同步 / 各自独立。重新同步时以当前格为准，其他格保持现在看的位置，记成各自的偏差
    @objc func toggleCompareSync(_ sender: Any?) {
        guard let cv = compareView, let pane = validPane(at: compareActive) else { return }
        compareSynced.toggle()
        if compareSynced {
            compareState = cv.resumeSync(from: pane)
        }
        flash(compareSynced ? L10n.t("msg.compareSyncOn", "各格一起缩放和拖动（按住 ⌥ 只动一格）")
                            : L10n.t("msg.compareSyncOff", "各格单独缩放和拖动"), seconds: 2)
        refreshCompareInfo()
    }

    private func compareCyclePane() {
        guard let cv = compareView, validPane(at: compareActive) != nil else { return }
        for step in 1..<cv.panes.count {
            let next = (compareActive + step) % cv.panes.count
            if validPane(at: next) != nil { compareActivate(next); return }
        }
    }

    /// 各格左下角的序号、文件名、星级、标记
    private func refreshCompareInfo() {
        guard let cv = compareView else { return }
        for p in cv.panes where folder.items.indices.contains(p.photoIndex) {
            let item = folder.items[p.photoIndex]
            let url = item.url
            if ratingCache[url] == nil, !compareRatingPending.contains(url) {
                compareRatingPending.insert(url)
                let generation = folderGeneration, revision = ratingRevision
                ratingQueue.async { [weak self] in
                    let r = Rating.read(url)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.compareRatingPending.remove(url)
                        if self.folderGeneration == generation, self.ratingRevision == revision,
                           self.ratingCache[url] == nil { self.ratingCache[url] = r }
                        self.refreshCompareInfo()
                    }
                }
            }
            let status = !compareSynced ? L10n.t("ui.compareUnsynced", "未同步")
                : p.isAdjusted ? L10n.t("ui.compareAdjusted", "单独调过") : nil
            p.setInfo(position: p.photoIndex + 1, total: folder.count, name: url.lastPathComponent,
                      rating: ratingCache[url] ?? 0, marked: item.marked, status: p.loadError ?? status)
        }
    }

    // MARK: - 新版本提示

    /// Applied to the exact version shown. Closing the banner skips only that release.
    private var updateBanner: NSView?

    func showUpdateBanner(_ release: UpdateChecker.Release) {
        guard updateBanner == nil else { return }
        let banner = NSVisualEffectView()
        banner.material = .hudWindow
        banner.blendingMode = .withinWindow
        banner.state = .active
        banner.wantsLayer = true
        banner.layer?.cornerRadius = 10
        banner.layer?.masksToBounds = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        let text = NSTextField(labelWithString: L10n.f("update.available", "Flipic %@ 可以更新了", release.version))
        text.font = .systemFont(ofSize: 12.5, weight: .medium)
        let download = NSButton(title: AppUpdate.title(for: release), target: self, action: #selector(updateBannerDownload(_:)))
        download.bezelStyle = .rounded
        download.controlSize = .small
        pendingRelease = release
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.t("update.skip", "不再提醒这个版本"))!,
                             target: self, action: #selector(updateBannerSkip(_:)))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.toolTip = L10n.t("update.skip", "不再提醒这个版本")
        let stack = NSStackView(views: [text, download, close])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(stack)
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: banner.topAnchor),
            stack.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            banner.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            banner.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
        ])
        updateBanner = banner
    }

    private var pendingRelease: UpdateChecker.Release?

    @objc private func updateBannerDownload(_ sender: NSButton) {
        guard let release = pendingRelease else { return }
        (NSApp.delegate as? AppDelegate)?.beginUpdate(release)
    }

    @objc private func updateBannerSkip(_ sender: NSButton) {
        UpdateChecker.skippedVersion = pendingRelease?.version
        dismissUpdateBanner()
    }

    func dismissUpdateBanner(for version: String? = nil) {
        if let version, pendingRelease?.version != version { return }
        pendingRelease = nil
        updateBanner?.removeFromSuperview()
        updateBanner = nil
    }

    var debugUpdateBannerVisible: Bool { updateBanner?.superview != nil }
    #if DEBUG
    func debugCapture(to path: String) { captureWindow(to: path, raw: true) }
    #endif
    func debugSkipUpdate() {
        guard let banner = updateBanner else { return }
        func find(_ v: NSView) -> NSButton? {
            if let b = v as? NSButton, b.action == #selector(updateBannerSkip(_:)) { return b }
            for s in v.subviews { if let b = find(s) { return b } }
            return nil
        }
        if let b = find(banner) { updateBannerSkip(b) }
    }

    // MARK: - 背景

    override func viewWillAppear() {
        super.viewWillAppear()
        applyBackdropStyle()
    }

    /// 磨砂玻璃要窗口本身透明，纯黑和照片色磨砂用不透明的深色底。
    /// 全屏时窗口后面没有桌面可透，系统只会透出全屏空间的底色（常常发蓝），改成在窗口里渲染的中性深灰
    func applyBackdropStyle(fullScreen: Bool? = nil) {
        let style = ZoomableImageView.backdropStyle
        let isFull = fullScreen ?? (view.window?.styleMask.contains(.fullScreen) ?? false)
        glassView.blendingMode = isFull ? .withinWindow : .behindWindow
        let glass = style == .glass && !isFull
        // 全屏时系统材质没东西可透，换成照片明暗做的底，系统材质收起来
        glassView.isHidden = style != .glass || isFull
        glassDim.isHidden = glassView.isHidden
        grainView.isHidden = style == .black
        imageView.monoBackdrop = style == .glass && isFull
        imageView.backdropOverride = nil
        if style == .glass && isFull { loadWallpaperBackdrop() }
        // 全屏时底下是平的深灰，颗粒要明显一点才看得出来
        grainView.alphaValue = isFull ? 1 : 0.6
        view.layer?.backgroundColor = glass ? NSColor.clear.cgColor : NSColor(calibratedWhite: 0.055, alpha: 1).cgColor
        if let w = view.window {
            w.isOpaque = !glass
            w.backgroundColor = glass ? .clear : .black
        }
        imageView.refreshBackdrop()
    }

    /// 全屏时的磨砂玻璃：读当前桌面壁纸，缩小、模糊、压暗，和窗口模式下透出来的桌面看起来一样。
    /// 读不到（动态视频壁纸等）就保持照片明暗做的深色底
    private func loadWallpaperBackdrop() {
        guard let screen = view.window?.screen ?? NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return }
        let size = screen.frame.size
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = Self.makeWallpaperBackdrop(url, aspect: size)
            DispatchQueue.main.async {
                guard let self, let img, ZoomableImageView.backdropStyle == .glass,
                      self.view.window?.styleMask.contains(.fullScreen) == true else { return }
                self.imageView.backdropOverride = img
            }
        }
    }

    private static func makeWallpaperBackdrop(_ url: URL, aspect: CGSize) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
                kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary) else { return nil }
        let input = CIImage(cgImage: thumb)
        let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: 9)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.85])
            .cropped(to: input.extent)
        let ctx = CIContext(options: [.cacheIntermediates: false])
        guard let cg = ctx.createCGImage(blurred, from: input.extent) else { return nil }
        // 和窗口模式一样压暗：系统深色材质加一层 38% 的黑
        let w = cg.width, h = cg.height
        guard let out = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let r = CGRect(x: 0, y: 0, width: w, height: h)
        out.draw(cg, in: r)
        out.setFillColor(CGColor(gray: 0.12, alpha: 0.55))
        out.fill(r)
        return out.makeImage()
    }

    // MARK: - ⌘W：打开的是文件夹时先回开始页，再关窗口

    /// 看照片时按 ⌘W 回到开始页，换个文件夹不用关窗口；已经在开始页时才关窗口。
    /// 从访达双击打开的也一样：以前这种情况 ⌘W 直接关窗口，用户以为软件退出了（1.0.48 反馈）。想一下关掉用 Esc
    @objc func closePhotosOrWindow(_ sender: Any?) {
        guard mismatchSheet == nil else { return }
        guard let w = view.window else { return }
        if let cleanup {
            cleanup.finish(nil)
            return
        }
        guard folder.totalCount > 0 else {
            w.performClose(nil)
            return
        }
        if !holdForWindowExit({ [weak self] in self?.showStartPage() }) { showStartPage() }
    }

    static let folderWrites = DispatchGroup()

    var protectsEditDraft: Bool {
        savingURL != nil || isStraightening || rotationPromptOpen ||
            (imageView.hasPendingRotation && rotationJustSaved != folder.current?.url &&
             (Straighten.remindUnsaved || autoSavesRotation || rotationAutoSaveFailed != nil))
    }

    var protectsUpdateDraft: Bool {
        protectsEditDraft || border != nil || (imageView.hasPendingRotation && rotationJustSaved != folder.current?.url)
    }

    func resolveUpdateDraft(_ proceed: @escaping () -> Void) {
        // Reviewing an update must not apply a crop or close an active border editor.
        guard !isStraightening, border == nil, !rotationPromptOpen, view.window?.attachedSheet == nil,
              !isProcessing, savingURL == nil else { return }
        if !holdForUnsavedRotation(forcePrompt: true, proceed) { proceed() }
    }

    func holdForWindowExit(_ proceed: @escaping () -> Void) -> Bool {
        guard protectsEditDraft else { return false }
        guard !rotationPromptOpen, view.window?.attachedSheet == nil else { return true }
        // A scan can prevent an autosave without being a pending write. Veto this
        // attempt rather than returning success to the application's quit retry.
        if isProcessing && savingURL == nil { return true }
        return holdForUnsavedRotation(proceed)
    }

    private func resetFolderCanvas() {
        #if !FLIPIC_PRO
        eyeZoom.reset()
        #endif
        invalidateLUTSource()
        viewerLUT.reset()
    }

    func showStartPage() {
        guard mismatchSheet == nil else { return }
        gallery.invalidate()
        closeCleanupForTransition()
        closePhotoSearchForTransition()
        exitCompare()
        if slideshowActive { stopSlideshow() }
        imageView.endPeek()
        folderGeneration += 1
        generation += 1
        session.cancelRendering()
        endRapidPaging()
        resetFolderCanvas()
        folder.clear()
        exifPanel.endFolderSession()
        folderWatcher.stop()
        watchedDirectory = nil
        session.pendingRemovalCheck?.cancel()
        video.clear()
        prefetchedURLs.removeAll()
        imageView.set(image: nil, resetToFit: true, isNew: true)
        refreshInspectOverlays()
        hideExifPanel()
        emptyHint.stringValue = L10n.t("ui.emptyHint", "把文件夹或图片拖进这个窗口，或点击「打开…」")
        emptyState.isHidden = false
        filmstrip.collectionView.reloadData()
        refreshFilmstripTimeline()
        updateControlsPresence()
        updateHUD()
        updateRatingLabel()
        refreshMarks()
        updateMarkedOnlyPill()
        view.window?.title = AppInfo.name
    }

    // MARK: - 窗口置顶、分享

    /// 置顶：窗口浮在其他软件上面，切到别的桌面或别的软件全屏时也跟着；每个窗口单独设，关掉窗口就没了
    var isPinned: Bool { view.window?.level == .floating }

    @objc func togglePinned(_ sender: Any?) {
        guard let w = view.window else { return }
        let on = !isPinned
        w.level = on ? .floating : .normal
        if on {
            w.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
        } else {
            w.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
        refreshPinButton()
        flash(on ? L10n.t("msg.pinned", "窗口已置顶，会浮在其他软件上面") : L10n.t("msg.unpinned", "已取消置顶"), seconds: 1.5)
    }

    private func refreshPinButton() {
        let on = isPinned
        cornerBar.showPinned(on)
        cornerBar.pin.toolTip = on ? L10n.t("tip.unpin", "取消置顶") : L10n.t("tip.pin", "窗口置顶：浮在其他软件上面")
    }

    #if DEBUG
    /// --pintest <输出文件夹>：置顶开关、工具条截图
    func runPinTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        func state(_ tag: String) {
            let w = view.window
            NSLog("PIN %@ level=%d allSpaces=%d fsAux=%d pinned=%d", tag, w?.level.rawValue ?? -1,
                  w?.collectionBehavior.contains(.canJoinAllSpaces) == true ? 1 : 0,
                  w?.collectionBehavior.contains(.fullScreenAuxiliary) == true ? 1 : 0, isPinned ? 1 : 0)
        }
        NSApp.activate(ignoringOtherApps: true)
        view.window?.makeKeyAndOrderFront(nil)
        state("start")
        let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
                                  windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: "†",
                                  charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17)
        let handled = ev.map { NSApp.mainMenu?.performKeyEquivalent(with: $0) ?? false } ?? false
        state("after ⌥⌘T handled=\(handled ? 1 : 0)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.pokeControls()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.captureWindow(to: "\(outDir)/pinned.png", raw: true)
                self.togglePinned(nil)
                state("after toggle off")
                NSApp.terminate(nil)
            }
        }
    }
    #endif

    private var liveSharePhoto: URL? {
        guard cleanup == nil, liveShare == nil, let url = folder.current?.url, actionURLs == [url],
              let movie = liveMovie, LivePhoto.movie(for: url) == movie else { return nil }
        return url
    }

    @objc func shareLivePhoto(_ sender: Any?) {
        guard let url = liveSharePhoto, let movie = liveMovie, view.window?.attachedSheet == nil else { return }
        let session = LiveShare(anchor: view, current: { [weak self] in
            self?.folder.current?.url == url && self?.actionURLs == [url] && self?.liveMovie == movie && self?.cleanup == nil
        }, finish: { [weak self] in self?.liveShare = nil })
        liveShare = session
        session.start(photo: url, movie: movie)
    }

    /// 系统的分享菜单：隔空投送、信息、邮件，以及装了分享扩展的微信等
    @objc func shareCurrent(_ sender: Any?) {
        let urls = actionURLs
        guard cleanup == nil, !urls.isEmpty else { return }
        let picker = NSSharingServicePicker(items: urls)
        let b = cornerBar.share
        if !cornerBar.isHidden, cornerBar.alphaValue > 0, b.window != nil {
            cancelControlsHide()
            picker.show(relativeTo: b.bounds, of: b, preferredEdge: .maxY)
        } else {
            let r = NSRect(x: view.bounds.midX - 1, y: view.bounds.midY - 1, width: 2, height: 2)
            picker.show(relativeTo: r, of: view, preferredEdge: .minY)
        }
    }

    // MARK: - 设为桌面壁纸

    @objc func setWallpaper(_ sender: Any?) {
        guard let item = folder.current, !Video.isVideo(item.url), let screen = NSScreen.main else { return }
        do {
            try NSWorkspace.shared.setDesktopImageURL(item.url, for: screen, options: [:])
            flash(L10n.f("msg.wallpaperSet", "已设为桌面壁纸： %@", item.url.lastPathComponent))
        } catch {
            flash(L10n.f("msg.wallpaperFailed", "设置壁纸失败： %@", error.localizedDescription))
        }
    }

    // MARK: - 批量转换格式

    /// 要转换的照片：缩略图栏里多选了就是选中的，否则是当前显示的这些（已按标记、星级、颜色筛选）；视频不算
    func batchTargets() -> (urls: [URL], picked: Bool) {
        let picked = stripPicked
        let urls = (picked.isEmpty ? folder.items.map(\.url) : picked).filter { !Video.isVideo($0) }
        return (urls, !picked.isEmpty)
    }

    private func buildBatchAlert(source: URL, count: Int, picked: Bool) -> (NSAlert, BatchAccessory) {
        BatchExportUI.buildAlert(source: source, count: count, picked: picked, mode: .convert)
    }

    @objc func batchConvert(_ sender: Any?) {
        guard !volumeOffline else { return }
        guard !folder.items.isEmpty, !isProcessing, !isConfirmingBatchExport, let window = view.window else { return }
        let (urls, picked) = batchTargets()
        guard !urls.isEmpty else { return }
        let look = exportLook
        if let reason = look.blocked { flash(reason, seconds: 4); return }
        isConfirmingBatchExport = true
        BatchExportUI.promptAndRun(urls: urls, picked: picked, mode: .convert, in: window,
                                   initialLUT: look.lut,
                                   onDismiss: { [weak self] in self?.isConfirmingBatchExport = false },
                                   setProcessing: { [weak self] in self?.isProcessing = $0 })
    }

    /// 自测用：和菜单里一样地组出批量转换对话框，不弹出
    func debugBatchAlert() -> (NSAlert, BatchAccessory) {
        let (urls, picked) = batchTargets()
        return buildBatchAlert(source: urls[0], count: urls.count, picked: picked)
    }

    /// --shot 模式专用：以 sheet 弹出批量转换对话框（本进程渲染，可真实截取）
    private var shotBatchAlert: NSAlert?
    func presentBatchSheetForShot() {
        guard let window = view.window, let first = folder.items.first?.url else { return }
        let (alert, _) = buildBatchAlert(source: first, count: folder.items.count, picked: false)
        shotBatchAlert = alert
        alert.beginSheetModal(for: window) { _ in }
    }

    /// 后台逐张转换，窗口上挂一个带进度和「取消」的 sheet；转完弹出小结
    func convertAll(_ urls: [URL], settings: BatchConvert.Settings, summaryNote: String? = nil) {
        guard let window = view.window else { return }
        BatchExportUI.runBatch(urls: urls, settings: settings, in: window, exported: false, summaryNote: summaryNote,
                               setProcessing: { [weak self] in self?.isProcessing = $0 })
    }

    // MARK: - 重命名当前图片

    @objc func renameCurrent(_ sender: Any?) {
        exitCompare()
        guard let item = folder.current, !isProcessing else { return }
        if let reason = RawFileSafety.destructiveBlock(for: [item.url], known: folder.knownPhotoFiles) {
            flash(reason, seconds: 5)
            return
        }
        guard let expected = BatchRenameEngine.review([item])[item.url] else {
            flash(RawFileSafety.unverifiedMessage, seconds: 5); return
        }
        let ext = item.url.pathExtension
        let base = item.url.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = L10n.t("alert.rename", "重命名")
        alert.informativeText = ext.isEmpty
            ? L10n.t("alert.renameNoExt", "输入新的名称")
            : L10n.f("alert.renameKeepExt", "输入新的名称（保留 .%@ 扩展名）", ext)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = base
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: L10n.t("alert.renameButton", "重命名"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard folder.current?.url == item.url else { flash(RawFileSafety.unverifiedMessage, seconds: 5); return }
        renameCurrent(to: field.stringValue, expected: expected)
    }

    /// 把当前照片改名（不含扩展名）；同名的实况 MOV、星级 .xmp 跟着改
    func renameCurrent(to input: String, expected: [URL: RawFileSafety.FileIdentity]? = nil) {
        guard let item = folder.current, !isProcessing else { return }
        guard !needsReselection else { flash(RawFileSafety.unverifiedMessage); return }
        let ext = item.url.pathExtension
        let base = item.url.deletingPathExtension().lastPathComponent
        let newName = input.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty else {
            flash(L10n.t("msg.prefixEmpty", "前缀不能为空"))
            return
        }
        if newName == base {
            view.window?.makeFirstResponder(imageView)
            return
        }
        let sanitized = newName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let folderURL = item.url.deletingLastPathComponent()
        if let reason = RawFileSafety.destructiveBlock(for: [item.url], known: folder.knownPhotoFiles) {
            flash(reason, seconds: 5)
            return
        }
        let fm = FileManager.default
        var candidate = ext.isEmpty ? sanitized : "\(sanitized).\(ext)"
        var n = 2
        while candidate != item.url.lastPathComponent,
              fm.fileExists(atPath: folderURL.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(sanitized) \(n)" : "\(sanitized) \(n).\(ext)"
            n += 1
        }
        let renamedFiles: [URL]
        do {
            let dest = folderURL.appendingPathComponent(candidate)
            guard let versions = expected ?? BatchRenameEngine.review([item])[item.url] else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            renamedFiles = try Self.renamePhoto(from: item.url, to: dest, known: folder.knownPhotoFiles, expected: versions).map(\.destination)
        } catch {
            if let failure = error as? RawFileSafety.MoveError, !failure.remaining.isEmpty { folderDidChange(removing: true) }
            flash(L10n.f("msg.renameFailed", "重命名失败： %@", error.localizedDescription), seconds: 5)
            return
        }
        folder.renameCurrent(to: candidate)
        folder.noteOwnWrites(renamedFiles)
        refreshPhotoSearchScope()
        loader.evict(url: folderURL.appendingPathComponent(candidate))  // 无害；确保旧键不残留
        updateHUD()
        view.window?.makeFirstResponder(imageView)
        let msg = L10n.f("msg.renamedTo", "已重命名为 %@", candidate)
        flash(Trash.appendingTypes(msg, files: renamedFiles, photoCount: 1), seconds: 2.5)
    }

    // MARK: - 导出

    /// 后台把当前图按视图上看到的样子（90° 旋转、拉直、裁剪）编码写入目标位置，完成后回主线程提示。
    /// quality 是 40–100 的滑杆值（旧调用给的 0–1 也认）；options 默认用上次记下的
    func runExport(sourceURL: URL, turns: Int, degrees: Double = 0, crop: Straighten.CropSpec? = nil, destURL: URL, uti: String, quality: Double,
                   options: ExportOptions = .saved, currentBytes: Int64, tags: [String] = [],
                   confirmed: ImageExporter.ConfirmedDestination? = nil, completion: @escaping (String) -> Void) {
        isProcessing = true
        flash(L10n.t("msg.exporting", "导出中…"), seconds: 3600)
        let q = quality <= 1 ? quality * 100 : quality
        Self.folderWrites.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var result: String
            var lutError: Error?
            var writeError: Error?
            let exported = ImageExporter.exportCopy(from: sourceURL, to: destURL, uti: uti, quality: q, options: options,
                                                     tags: tags, onLUTError: { lutError = $0 }, onWriteError: { writeError = $0 }, confirmed: confirmed) {
                Straighten.applied(to: $0, turns: turns, degrees: degrees, crop: crop)
            }
            if let out = exported {
                let fmt = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                let bytes = Int64(out.data.count)
                result = L10n.f("msg.exported", "已导出 %1$@：%2$@ → %3$@",
                                destURL.lastPathComponent, fmt(currentBytes), fmt(bytes))
                if !out.limitMet, let limit = options.maxBytes {
                    result = L10n.f("msg.exportedOver", "已导出 %1$@：%2$@，没能压到 %3$@ 以内，这已经是最小的了",
                                    destURL.lastPathComponent, fmt(bytes), fmt(limit))
                }
            } else {
                result = L10n.f("msg.exportFailed", "导出失败： %@", destURL.lastPathComponent)
                if let lutError {
                    result += " · " + L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") + " · " + lutError.localizedDescription
                } else if let writeError {
                    result += " · " + writeError.localizedDescription
                }
            }
            DispatchQueue.main.async {
                defer { ViewerViewController.folderWrites.leave() }
                self?.isProcessing = false
                completion(result)
            }
        }
    }

    /// 文件 › 调整尺寸…：就是导出，只是一打开就勾好「长边不超过」，标题和文件名写明是改尺寸。
    /// 用户反馈找不到改分辨率的地方，原来藏在导出的选项里
    @objc func resizeAs(_ sender: Any?) {
        presentExport(.resize)
    }

    /// 「导出为…」的目标静态图：多选时是选中的照片，否则是当前这张（跳过视频）
    func exportableTargets() -> [URL] {
        actionURLs.filter { !Video.isVideo($0) }
    }

    private func exportableTargetCount() -> Int {
        guard !needsReselection else { return 0 }
        if cleanup == nil, compareView == nil {
            let selection = filmstrip.collectionView.selectionIndexPaths
            if selection.count > 1 {
                let items = folder.items
                var selected = 0, photos = 0
                for index in selection where items.indices.contains(index.item) {
                    selected += 1
                    if !Video.isVideo(items[index.item].url) { photos += 1 }
                }
                if selected > 1 { return photos }
            }
        }
        return folder.current != nil && !currentIsVideo ? 1 : 0
    }

    private func exportCommands(targetCount: Int) -> ViewerExportCommands {
        ViewerExportCommands(selection: .folder(needsReselection ? 0 : targetCount), isReady: cleanup == nil && !isProcessing &&
                             singleExport == nil && !isConfirmingBatchExport && view.window?.attachedSheet == nil)
    }

    private func refreshExportControl(targetCount: Int? = nil) {
        guard isViewLoaded else { return }
        toolbarView.updateExportControl(exportCommands(targetCount: targetCount ?? exportableTargetCount()))
    }

    @objc private func exportSheetChanged(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        // The parent may not reflect the new attachedSheet until AppKit finishes updating it.
        DispatchQueue.main.async { [weak self] in self?.refreshExportControl() }
    }

    /// ⌘S：导出压缩副本（单张打开保存面板，多选时直接进入批量导出对话框）
    @objc func exportAs(_ sender: Any?) {
        presentExport(.export)
    }

    var standaloneWatermarkSource: ExportPreviewPane.WatermarkSource? {
        guard mainViewerActive, !gallery.active, cleanup == nil, !imageView.isHiddenOrHasHiddenAncestor,
              let url = folder.current?.url, !Video.isVideo(url), viewerLUT.panel?.exportBlockReason == nil else { return nil }
        let photo = ExportPreviewPane.PhotoSource(url: url, turns: imageView.rotationTurns,
                                                   degrees: imageView.fineDegrees, crop: imageView.cropSpec)
        var options = ExportOptions()
        options.effect = activeExportLUT.map(EpiczExportLUTToken.encode)
        return .init(photo: photo, options: options)
    }

    @objc func showExportPresets(_ sender: Any?) {
        presentExport(.presets)
    }

    func presentExport(_ mode: SinglePhotoExportPanel.Mode) {
        let targets = exportableTargets()
        guard exportCommands(targetCount: targets.count).isEnabled(mode), let sourceURL = targets.first,
              let window = view.window else { return }
        if mainViewerActive, let reason = viewerLUT.panel?.exportBlockReason {
            flash(reason, seconds: 4)
            return
        }
        if targets.count > 1 {
            isConfirmingBatchExport = true
            BatchExportUI.promptAndRun(urls: targets, picked: true, mode: mode == .resize ? .resize : .export, in: window,
                                       initialLUT: activeExportLUT, focusPresets: mode == .presets, preselectWatermark: mode == .watermark,
                                       onDismiss: { [weak self] in self?.isConfirmingBatchExport = false },
                                       setProcessing: { [weak self] in self?.isProcessing = $0 })
            return
        }
        // 正在裁剪：先按现在的框定下来，导出的就是看到的样子
        if isStraightening { finishStraighten(apply: true) }
        let useViewEdits = folder.current?.url == sourceURL
        let turns = useViewEdits ? imageView.rotationTurns : 0
        let degrees = useViewEdits ? imageView.fineDegrees : 0
        let crop = useViewEdits ? imageView.cropSpec : nil
        let sheet = SinglePhotoExportPanel(source: sourceURL, directory: sourceURL.deletingLastPathComponent(), mode: mode,
                                          initialLUT: loader.cachedInfo(for: sourceURL)?.isAnimated == true ? nil : activeExportLUT,
                                          turns: turns, degrees: degrees, crop: crop, useViewerCache: true)
        singleExport = sheet
        sheet.begin(in: window) { [weak self, weak sheet] result in
            guard let self, self.singleExport === sheet else { return }
            self.singleExport = nil
            do {
                guard let choice = try result.get() else { return }
                let bytes = ((try? FileManager.default.attributesOfItem(atPath: sourceURL.path))?[.size] as? Int64) ?? 0
                self.runExport(sourceURL: sourceURL, turns: turns, degrees: degrees, crop: crop, destURL: choice.destination,
                               uti: choice.uti, quality: choice.quality, options: choice.options, currentBytes: bytes,
                               tags: choice.tags, confirmed: choice.confirmed) { message in self.flash(message, seconds: 4) }
            } catch { self.flash(error.localizedDescription, seconds: 4) }
        }
    }

    // MARK: - 旋转、拉直与保存

    private func setupRotationBar() {
        view.addSubview(rotationBar)
        NSLayoutConstraint.activate([
            rotationBar.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            rotationBar.bottomAnchor.constraint(equalTo: toolbarView.topAnchor, constant: -10),
            rotationBar.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
        ])
        rotationBar.onDegrees = { [weak self] d in self?.imageView.setStraighten(degrees: d) }
        rotationBar.onReset = { [weak self] in self?.nudgeStraighten(to: 0) }
        rotationBar.onCancel = { [weak self] in self?.cancelStraighten() }
        rotationBar.onDone = { [weak self] in self?.finishStraighten(apply: true, explicit: true) }
        rotationBar.onRevert = { [weak self] in self?.imageView.resetRotation() }
        rotationBar.onSave = { [weak self] in self?.saveRotation(nil) }
        rotationBar.onAspect = { [weak self] a in self?.imageView.setCropAspect(a, swapped: false) }
        rotationBar.onSwap = { [weak self] in
            guard let v = self?.imageView else { return }
            v.setCropAspect(v.cropAspect, swapped: !v.cropAspectSwapped)
        }
        imageView.onCropChange = { [weak self] in self?.syncCropBar() }
        imageView.onCropApply = { [weak self] in self?.finishStraighten(apply: true, explicit: true) }
        #if FLIPIC_PRO
        wireSplitBar()
        #endif
        let previous = imageView.onRotate
        imageView.onRotate = { [weak self] in
            previous?()
            self?.rotationJustSaved = nil
            self?.updateRotationBar()
            self?.borderImageChanged()
        }
    }

    var isStraightening: Bool { imageView.isCropping }

    /// 裁剪条上的比例、互换按钮和输出尺寸跟着裁剪框走
    func syncCropBar() {
        guard isStraightening else { return }
        rotationBar.setAspect(imageView.cropAspect, swapped: imageView.cropAspectSwapped)
        rotationBar.setOutputSize(imageView.pixelSize)
        rotationBar.setDegrees(imageView.fineDegrees)
        #if FLIPIC_PRO
        syncSplitBar()
        #endif
    }

    /// 裁剪时照片和手柄让开底部那条（窗口大小变了、缩略图栏开关后也要重算）
    func updateCropInset(layout: Bool = true) {
        guard isStraightening || border != nil else { return }
        if layout { view.layoutSubtreeIfNeeded() }
        // 看图视图是翻转坐标：条的上沿到视图底边的距离
        let bar = imageView.convert(rotationBar.bounds, from: rotationBar)
        let inset = max(0, imageView.bounds.maxY - bar.minY)
        if let border { border.preview.inset = inset; return }
        imageView.cropBottomInset = inset
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        placeFileName()
    }

    var histogramObstacles: [NSView] {
        [filmstrip, toolbarView, ratingBadge, markBadge, rotationBar, exifPanel, hudView, titleGroup, liveBadge,
         mismatchBanner, slideshow.pauseIndicator] + imageView.subviews.filter { $0 is ViewerLUTPreviewHUD }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // 窗口拖窄到放不下面板旁边的照片时改回浮动，拖宽了再贴回去
        updateInfoDock(layoutNow: false)
        updateCropInset(layout: false)
        updateInspectLayout()
    }

    /// 已经定好保存方式（不是每次询问），转了就自动保存。
    /// 裁剪过、又定的是覆盖原图的不算：裁掉的像素找不回来，不能不问就覆盖，留着底部那条等用户点「保存…」
    private var autoSavesRotation: Bool {
        Straighten.saveTarget != .ask && cleanup == nil && !imageView.isAnimated
            && !(Straighten.saveTarget == .overwrite && imageView.cropSpec != nil)
            && (rotationAutoSaveFailed == nil || rotationAutoSaveFailed != folder.current?.url)
    }

    func updateRotationBar() {
        refreshModeControls()
        guard !isStraightening, border == nil else { return }
        resumePhotoSearchProjection()
        rotationAutoSave?.cancel()
        rotationAutoSave = nil
        let pending = imageView.hasPendingRotation && cleanup == nil
        if !imageView.hasPendingRotation { Straighten.releaseWarm() }
        if pending && rotationJustSaved != nil && rotationJustSaved == folder.current?.url {
            rotationBar.showPending(false)
            return
        }
        if pending && autoSavesRotation {
            rotationBar.showPending(false)
            let url = folder.current?.url
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.rotationAutoSave = nil
                guard !self.isStraightening, self.imageView.hasPendingRotation, self.folder.current?.url == url,
                      self.rotationJustSaved != url else { return }
                if self.isProcessing { self.updateRotationBar(); return }
                self.saveRotation(then: nil)
            }
            rotationAutoSave = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            return
        }
        rotationBar.showPending(pending)
    }

    /// ⇧R：裁剪与拉直。拖裁剪框的手柄、选比例，滑块或 ← → 调角度；回车（或在框里双击）完成、Esc 取消
    @objc func straighten(_ sender: Any?) {
        guard canEnter(.crop) else { return }
        rotationAutoSave?.cancel()
        rotationAutoSave = nil
        liveText?.reset()
        // 框先放在照片中心，后台找到主体后再滑过去（用户没动框的话）
        imageView.cropSubjectKey = folder.current.map { CropSubject.key(for: $0.url) }
        imageView.beginCrop()
        guard isStraightening else { return }
        let session = imageView.cropSession, generation = folderGeneration, photo = folder.current
        rotationBar.cropIsCurrent = { [weak self] in
            guard let self, self.isStraightening, self.imageView.cropSession == session,
                  self.folderGeneration == generation, let photo, let stamp = photo.thumbnailStamp,
                  self.folder.current?.url == photo.url, self.folder.current?.thumbnailStamp == stamp else { return false }
            return FolderWatcher.stamp(of: photo.url) == stamp
        }
        #if FLIPIC_PRO
        rotationBar.resetSplitMode()
        #endif
        rotationBar.showStraighten(degrees: imageView.fineDegrees)
        refreshModeControls()
        syncCropBar()
        updateCropInset()
    }

    func nudgeStraighten(to d: Double) {
        let v = max(-Straighten.maxDegrees, min(Straighten.maxDegrees, (d * 10).rounded() / 10))
        imageView.setStraighten(degrees: v)
        rotationBar.setDegrees(v)
    }

    /// explicit = 用户自己点了完成 / 按了回车 / 在框里双击。切图时只有这几种才真的导出；
    /// 翻页、保存、导出这些顺带收起裁剪的场合在切图里等于取消，不会悄悄写出一堆文件
    func finishStraighten(apply: Bool, explicit: Bool = false) {
        guard isStraightening else { return }
        var apply = apply
        if apply, imageView.isSplitMode {
            #if FLIPIC_PRO
            if explicit {
                finishSplit()
                return
            }
            #endif
            apply = false
        }
        imageView.endCrop(apply: apply)
        updateRotationBar()
        // 裁剪、拉直完成：保存要把整张照片解开再编码，趁用户点保存、看对话框的时候先在后台解好
        if apply, imageView.fineDegrees != 0 || imageView.cropSpec != nil, let url = folder.current?.url, cleanup == nil {
            Straighten.prewarm(url)
        }
    }

    private var cropDiscardPromptOpen = false

    private func cancelStraighten() {
        guard isStraightening, let host = view.window, host.isVisible, host.attachedSheet == nil,
              !cropDiscardPromptOpen else { return }
        guard imageView.hasCropChanges else { finishStraighten(apply: false); return }
        let alert = NSAlert()
        alert.messageText = L10n.t("crop.discardPrompt", "放弃本次裁剪和拉直的修改？")
        alert.addButton(withTitle: L10n.t("photoLibrary.edit.stay", "继续编辑")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.t("photoLibrary.edit.discard", "放弃修改")).keyEquivalent = ""
        let session = imageView.cropSession, generation = folderGeneration, photo = folder.current
        let version = photo.flatMap { FolderWatcher.stamp(of: $0.url) }
        cropDiscardPromptOpen = true
        alert.beginSheetModal(for: host) { [weak self, weak host] response in
            guard let self else { return }
            self.cropDiscardPromptOpen = false
            guard response == .alertSecondButtonReturn, let host, self.view.window === host, host.isVisible,
                  self.imageView.cropSession == session, self.folderGeneration == generation,
                  self.folder.current?.url == photo?.url, self.folder.current?.thumbnailStamp == photo?.thumbnailStamp,
                  photo.flatMap({ FolderWatcher.stamp(of: $0.url) }) == version else { return }
            self.finishStraighten(apply: false)
        }
    }

    /// 拉直时的按键：← → 微调（⇧ 每次 1°），回车完成，Esc 取消；其余不带 ⌘ 的键吞掉，免得翻页、打星
    private func handleStraightenKey(_ event: NSEvent) -> Bool {
        guard isStraightening else { return false }
        guard view.window?.attachedSheet == nil, !cropDiscardPromptOpen else { return true }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 123, 124:
            let step = mods.contains(.shift) ? 1.0 : 0.1
            nudgeStraighten(to: imageView.fineDegrees + (event.keyCode == 123 ? -step : step))
        case 36, 76: finishStraighten(apply: true, explicit: true)
        case 53: cancelStraighten()
        default:
            return !mods.contains(.command)
        }
        return true
    }

    private func rotationSource(for photo: URL) -> Straighten.SaveSource? {
        let partners = imageView.fineDegrees == 0 && imageView.cropSpec == nil
            ? Straighten.pairedPartners(of: photo, among: folder.allItems.map(\.url))
            : []
        return Straighten.SaveSource(photo, pairedPartners: partners)
    }

    /// 翻到别的照片前，这张还有没保存的旋转：问一次。返回 true 表示先拦下来，proceed 在用户选完后接着走
    private func holdForUnsavedRotation(forcePrompt: Bool = false, _ proceed: @escaping () -> Void) -> Bool {
        if isStraightening { finishStraighten(apply: true) }
        // 这张正在写盘：不再问「没保存」，写完再翻
        if let saving = savingURL, saving == folder.current?.url {
            afterSave = proceed
            return true
        }
        if let saved = rotationJustSaved, saved == folder.current?.url { return false }
        // 自动保存模式：还没到点的那次保存马上做，存完再翻
        if imageView.hasPendingRotation, autoSavesRotation, folder.current != nil, !isProcessing {
            rotationAutoSave?.cancel()
            rotationAutoSave = nil
            saveRotation(then: proceed)
            return true
        }
        guard imageView.hasPendingRotation, forcePrompt || Straighten.remindUnsaved || rotationAutoSaveFailed != nil, !rotationPromptOpen,
              let photo = folder.current?.url, let window = view.window, window.attachedSheet == nil else { return false }
        let generation = folderGeneration
        let source = rotationSource(for: photo)
        rotationPromptOpen = true
        let a = NSAlert()
        a.messageText = L10n.t("rot.unsaved.title", "这张照片的修改还没保存")
        a.informativeText = L10n.t("rot.unsaved.info", "不保存的话，离开后就恢复原样。")
        a.addButton(withTitle: L10n.t("rot.save", "保存…"))
        a.addButton(withTitle: L10n.t("rot.discard", "不保存")).hasDestructiveAction = true
        a.addButton(withTitle: L10n.t("rot.bar.cancel", "取消")).keyEquivalent = "\u{1b}"
        a.showsSuppressionButton = !forcePrompt
        a.suppressionButton?.title = L10n.t("rot.unsaved.dontAsk", "以后不再提醒")
        a.beginSheetModal(for: window) { [weak self, weak window] r in
            guard let self else { return }
            self.rotationPromptOpen = false
            guard let window, self.view.window === window, window.contentViewController === self,
                  self.folderGeneration == generation, self.folder.current?.url == photo else { return }
            guard let source, source.stillMatches else {
                self.flash(RawFileSafety.unverifiedMessage)
                return
            }
            if a.suppressionButton?.state == .on {
                Straighten.remindUnsaved = false
                SettingsWindowController.notify(.rotation)
            }
            switch r {
            case .alertFirstButtonReturn:
                self.saveRotation(source: source, then: proceed)
            case .alertSecondButtonReturn:
                self.imageView.resetRotation()
                proceed()
            default:
                break
            }
        }
        return true
    }

    /// ⌘⌥S：保存修改（旋转、拉直、裁剪）。按设置覆盖原图或另存一份（每次询问时弹框，可勾「以后都这样保存」）；RAW 等只能另存成 JPEG。
    /// 裁剪过的照片，设置是「覆盖原图」也照样弹框问一次
    @objc func saveRotation(_ sender: Any?) {
        if border != nil { saveBorder(); return }
        saveRotation(then: nil)
    }

    func saveRotation(source expected: Straighten.SaveSource? = nil, then: (() -> Void)?) {
        guard !volumeOffline else { return }
        if isStraightening { finishStraighten(apply: true) }
        guard let item = folder.current, !isProcessing else { return }
        guard !imageView.isAnimated else {
            flash(L10n.t("msg.rotAnimated", "动图不支持写回旋转"))
            return
        }
        let turns = ((imageView.rotationTurns % 4) + 4) % 4
        let degrees = imageView.fineDegrees
        let crop = imageView.cropSpec
        guard turns != 0 || degrees != 0 || crop != nil else {
            flash(L10n.t("msg.rotNone", "当前没有待保存的修改"))
            return
        }
        let url = item.url
        guard let source = expected ?? rotationSource(for: url), source.url == url else {
            flash(RawFileSafety.unverifiedMessage)
            return
        }
        // edge：另存时缩到的长边（对话框里选的尺寸）；不弹框的保存一律原尺寸
        let go: (Bool, Int?) -> Void = { [weak self] overwrite, edge in
            self?.performRotationSave(url: url, turns: turns, degrees: degrees, crop: crop, overwrite: overwrite, maxLongEdge: overwrite ? nil : edge, source: source, then: then)
        }
        guard Straighten.canOverwrite(url, degrees: degrees, cropped: crop != nil) else { go(false, nil); return }
        // 裁剪过的不会不问就覆盖原图：记住的是「覆盖原图」时，这一次照样问（「另存一份」不动原图，照记住的办）
        let remembered = Straighten.saveTarget
        let cropNeedsAsking = crop != nil && remembered == .overwrite
        switch cropNeedsAsking ? .ask : remembered {
        case .overwrite: go(true, nil)
        case .copy: go(false, nil)
        case .ask:
            guard let window = view.window else { return }
            let a = NSAlert()
            a.messageText = L10n.t("rot.ask.title", "保存修改")
            var info = L10n.t("rot.ask.info", "「覆盖原文件」直接修改这个文件。「导出副本」在同一文件夹中新建一份文件，原文件保持原样。")
            if degrees != 0 || crop != nil {
                info += "\n\n" + L10n.t("rot.ask.reencode", "裁剪或拉直过的照片要重新编码，会用高画质保存，拍摄信息保留。")
            }
            a.informativeText = info
            a.addButton(withTitle: L10n.t("rot.overwrite", "覆盖原文件"))
            a.addButton(withTitle: L10n.t("rot.exportCopy", "导出副本"))
            a.addButton(withTitle: L10n.t("rot.bar.cancel", "取消"))
            // 已经记住「覆盖原图」、只是因为裁剪才问的这一次：不再给「以后都这样」，勾了也不会让裁剪不问
            a.showsSuppressionButton = !cropNeedsAsking
            a.suppressionButton?.title = L10n.t("rot.ask.remember", "以后都这样保存，不再询问")
            // 尺寸：只用于另存一份。选了会缩小的尺寸时覆盖原图点不了、「以后都这样」勾不了
            let size = SaveSizeRow(native: imageView.pixelSize)
            size.attach(to: a, overwrite: a.buttons[0], copy: a.buttons[1])
            let generation = folderGeneration
            a.beginSheetModal(for: window) { [weak self, weak window] r in
                guard r == .alertFirstButtonReturn || r == .alertSecondButtonReturn else { return }
                guard let self, let window, self.view.window === window, window.contentViewController === self,
                      self.folderGeneration == generation, self.folder.current?.url == url else { return }
                guard source.stillMatches else {
                    self.flash(RawFileSafety.unverifiedMessage)
                    return
                }
                let overwrite = r == .alertFirstButtonReturn
                // 测试直接 endSheet 时不经过按钮：点不了的「覆盖原图」也不能当成覆盖
                if overwrite && !size.overwriteAllowed { return }
                size.remember()
                if a.suppressionButton?.state == .on {
                    Straighten.saveTarget = overwrite ? .overwrite : .copy
                    SettingsWindowController.notify(.rotation)
                }
                go(overwrite, size.shrinkEdge)
            }
        }
    }

    /// 写盘在后台线程（解码、渲染、编码、临时文件换原图），主线程不卡；写的时候屏幕上已经是裁好的样子，
    /// 底部只有一行「保存中…」。写完直接把屏幕上这张图当成新文件的内容，不再重新载入，
    /// 清晰度不够的话再在后台解一张清晰预览原位换上。写的过程中翻页要等写完，退出也等（见 AppDelegate）
    func performRotationSave(url: URL, turns: Int, degrees: Double, crop: Straighten.CropSpec?, overwrite: Bool, maxLongEdge: Int? = nil, source: Straighten.SaveSource? = nil, then: (() -> Void)?) {
        if CommandLine.arguments.contains("--cropspeedtest") { NSLog("STRAIGHTEN save begin url=%@ turns=%d deg=%f crop=%@", url.lastPathComponent, turns, degrees, "\(String(describing: crop))") }
        isProcessing = true
        savingURL = url
        let saveGeneration = folderGeneration
        afterSave = nil
        Straighten.profile?("at.1saveStart", 0)
        flash(L10n.t("msg.rotSaving", "保存中…"), seconds: 3600)
        let srcIsRaw = CleanupUnit.isRaw(url)
        let partners = (source == nil && overwrite && degrees == 0 && crop == nil)
            ? Straighten.pairedPartners(of: url, among: folder.allItems.map(\.url))
            : []
        Self.folderWrites.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            Straighten.profile?("at.2bgStart", 0)
            let out = Straighten.save(url: url, quarterTurns: turns, degrees: degrees, crop: crop, overwrite: overwrite, maxLongEdge: maxLongEdge, pairedPartners: partners, source: source)
            let written = overwrite && out.url == url ? FolderWatcher.stamp(of: url) : nil
            Straighten.profile?("file.done", 0)
            DispatchQueue.main.async {
                defer { ViewerViewController.folderWrites.leave() }
                guard let self else { return }
                Straighten.profile?("at.3mainCb", 0)
                defer { Straighten.profile?("at.4mainDone", 0) }
                self.isProcessing = false
                self.savingURL = nil
                let queued = self.afterSave
                self.afterSave = nil
                guard self.folderGeneration == saveGeneration, self.folder.current?.url == url else { return }
                self.savedRotationStamp = written
                defer { self.savedRotationStamp = nil }
                if let written, written != FolderWatcher.stamp(of: url) { self.flash(RawFileSafety.unverifiedMessage); return }
                if CommandLine.arguments.contains("--straightentest") || CommandLine.arguments.contains("--croptest") || CommandLine.arguments.contains("--cropspeedtest") {
                    NSLog("STRAIGHTEN saved overwrite=%d result=%@ out=%@", overwrite ? 1 : 0, "\(out.result)", out.url?.lastPathComponent ?? "-")
                }
                guard out.result != .failed, let saved = out.url else {
                    let msg = out.error?.isEmpty == false ? out.error! : " "
                    self.flash(L10n.f("msg.rotFailed", "保存失败： %@", msg), seconds: 4)
                    self.rotationAutoSaveFailed = url
                    self.updateRotationBar()
                    return
                }
                self.rotationAutoSaveFailed = nil
                let asJPEG = srcIsRaw && saved.pathExtension.lowercased() == "jpg"
                if overwrite && saved == url {
                    var msg = out.result == .lossless ? L10n.t("msg.rotSaved", "已保存旋转（无损）")
                        : (degrees != 0 || crop != nil ? L10n.t("msg.editSaved", "已保存（高画质重新编码）")
                           : L10n.t("msg.rotSavedReencoded", "已保存旋转（该格式重新编码）"))
                    if !out.syncedPartners.isEmpty,
                       let types = Trash.fileTypesLabel(for: [url] + out.syncedPartners, photoCount: 1, includeFileCount: false) {
                        msg += " · \(types)"
                    }
                    self.flash(msg, seconds: 3)
                    self.rotationJustSaved = url
                    let overwritten = [url] + out.syncedPartners
                    for photo in overwritten { self.loader.evict(url: photo) }
                    NotificationCenter.default.post(name: Self.photosOverwritten, object: overwritten)
                    self.finishOverwrite(url: url, newSize: out.pixelSize)
                } else {
                    // 原图不动：视图回到原样，新文件由文件夹监视加进列表
                    self.imageView.resetRotation()
                    self.flash(asJPEG ? L10n.f("msg.rotSavedAsJPEG", "RAW 不能直接改，已另存为 %@", saved.lastPathComponent)
                               : L10n.f("msg.rotSavedAs", "已另存为 %@", saved.lastPathComponent), seconds: 3)
                    self.folderDidChange()
                }
                self.rotationAutoSave?.cancel()
                self.rotationAutoSave = nil
                self.rotationBar.showPending(false)
                then?()
                queued?()
            }
        }
    }

    /// 覆盖原图写完以后让界面跟上：重新编码的（裁剪、拉直）直接用屏幕上的图，其余走原来的重新载入。缩略图栏里这一格也换成新的
    private func finishOverwrite(url: URL, newSize: CGSize?) {
        guard folder.current?.url == url else { return }
        let target = previewPixelTarget
        #if FLIPIC_PRO
        // 胶片开着时屏幕上是套过的图，不能拿它当新文件的底图：从文件重新载入，套的是新文件的像素
        FilmCache.shared.invalidate(path: url.standardizedFileURL.path)
        let filmOn = FilmState.shared.enabled
        #else
        let filmOn = false
        #endif
        guard let newSize, !filmOn, imageView.adoptSavedEdit(logicalSize: newSize, minPixel: 0) else {
            showImage(resetToFit: false)
            return
        }
        lutSourceRevision = UUID()
        refreshLUTPreview()
        generation += 1
        decodeQueue.cancelAllOperations()
        folder.setCurrentPixelSize(newSize)
        let sharpEnough = CGFloat(max(imageView.pixelSizeOfDisplayedImage.width, imageView.pixelSizeOfDisplayedImage.height))
            >= min(max(newSize.width, newSize.height), target) * 0.85
        if sharpEnough {
            shown = .sharp
            fullRequested = false
        } else {
            // 先用屏幕上这张，清晰预览解好了原位换（和翻页时草图换清晰图是同一条路）
            shown = .draft
            fullRequested = false
            _ = enqueueSharp(url: url, gen: generation)
        }
        updateHUD(); updateExifPanel(); scheduleLiveText(restart: true)
    }

    // MARK: - 关于窗口（简介 / 使用方式 / 快捷键，多语言）

    @objc func showAbout(_ sender: Any?) { AboutWindowController.shared.present() }

    var isPeeking: Bool { peekSaved != nil }
    // MARK: - 批量重命名

    var batchRenameItems: [ImageItem] {
        let selected = Set(actionURLs)
        return folder.items.filter { selected.contains($0.url) }
    }

    private var canBatchRename: Bool {
        !isProcessing && cleanup == nil && mainViewerActive && folder.folderURL != nil && folder.current != nil
    }

    @objc func batchRename(_ sender: Any?) {
        guard !volumeOffline else { return }
        guard canBatchRename, let directory = folder.folderURL else { return }
        let items = batchRenameItems
        guard !items.isEmpty else { return }
        let generation = folderGeneration, focused = folder.current?.url
        isProcessing = true
        Task { @MainActor [weak self] in
            let (reviewed, metas, names) = await Task.detached(priority: .userInitiated) {
                (BatchRenameEngine.review(items), items.prefix(3).map { BatchRenameEngine.readMeta(url: $0.url, fallbackDate: $0.modified) },
                 BatchRenameEngine.ExistingNames(in: directory))
            }.value
            guard let self else { return }
            self.isProcessing = false
            guard self.folderGeneration == generation, self.folder.current?.url == focused,
                  self.actionURLs == items.map(\.url) else { return }
            self.confirmBatchRename(items, in: directory, metas: metas, reviewed: reviewed, names: names)
        }
    }

    private func confirmBatchRename(_ items: [ImageItem], in directory: URL, metas: [BatchRenameEngine.Meta], reviewed: BatchRenameEngine.Review, names: BatchRenameEngine.ExistingNames) {
        let focused = folder.current?.url, generation = folderGeneration
        let alert = NSAlert()
        alert.messageText = L10n.t("br.title", "批量重命名")
        alert.informativeText = L10n.f("msg.picked", "已选中 %d 张", items.count)
        let acc = BatchRenameAccessory(items: items, folderName: directory.lastPathComponent, sampleMetas: metas, existingNames: names)
        alert.accessoryView = acc
        acc.confirmButton = alert.addButton(withTitle: L10n.t("br.button", "重命名"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.window.initialFirstResponder = acc.templateField
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let tpl = acc.templateText
        guard !tpl.isEmpty else {
            flash(L10n.t("msg.prefixEmpty", "前缀不能为空"))
            return
        }
        guard folderGeneration == generation, folder.current?.url == focused, folder.folderURL == directory,
              actionURLs == items.map(\.url), !isProcessing else { return }
        guard let start = acc.startNumber else { flash(BatchRenameEngine.invalidStart); return }
        let known = folder.knownPhotoFiles
        runBatchRename(in: directory) {
            BatchRenameEngine.execute(items: items, template: tpl, startSeq: start, known: known, reviewed: reviewed)
        }
    }

    func runBatchRename(in directory: URL, operation: @escaping () -> BatchRenameEngine.Outcome) {
        batchRenameRunning = true
        isProcessing = true
        let generation = folderGeneration, selected = actionURLs, current = folder.current?.url
        let selectionToken = selectionRevision
        Self.folderWrites.enter()
        Task { @MainActor [weak self] in
            defer { ViewerViewController.folderWrites.leave() }
            let result = await Task.detached(priority: .userInitiated) { operation() }.value
            if !result.undoGroups.isEmpty { Self.lastBatchRename = result.undoGroups }
            guard let self else { return }
            defer { self.batchRenameRunning = false; self.isProcessing = false }
            self.reportBatchRename(result)
            guard self.folderGeneration == generation, self.folder.folderURL == directory else { return }
            if self.photoSearchSelection != nil {
                // Keep the displayed match and any selection made during the operation.
                // The search indices refer to a different projection of the folder.
                let displayed = self.folder.current?.url, picked = self.stripPicked
                self.closePhotoSearchForTransition(keeping: displayed)
                self.reloadPhotoSearchProjection(previous: displayed, picked: picked)
            } else { self.closePhotoSearchForTransition() }
            let items = self.folder.allItems, revision = self.folder.membershipRevision
            let (changes, verified) = await Task.detached(priority: .userInitiated) {
                let changes = FolderModel.scan(folderURL: directory, knownItems: items)
                var verified: [URL: (URL, FolderWatcher.Stamp)] = [:]
                for url in selected {
                    let target = result.newNameMap[url].map { directory.appendingPathComponent($0) } ?? url
                    guard let expected = result.selectionGroups[url], expected[target] != nil,
                          let stamp = FolderWatcher.stamp(of: target),
                          expected.allSatisfy({ $0.value.stillMatches($0.key) }) else { continue }
                    verified[url] = (target, stamp)
                }
                return (changes, verified)
            }.value
            #if DEBUG
            self.debugBeforeRenameScanApply?()
            #endif
            guard self.folderGeneration == generation, self.folder.folderURL == directory else { return }
            let affected = result.rejected.union(result.selectionGroups.keys)
            guard revision == self.folder.membershipRevision, !changes.listingFailed else {
                // A superseding scan can refresh the folder, but cannot verify a
                // rename result. Keep unrelated selections and drop the old inputs.
                self.discardSelection(affected)
                self.requestFolderScan()
                return
            }
            self.session.invalidateScan()
            let focus = self.folder.current?.url
            let unchanged = self.selectionRevision == selectionToken && focus == current
            let requested = unchanged ? selected : self.actionURLs
            let reconcile = !requested.isEmpty && !affected.isDisjoint(with: requested) &&
                (unchanged || Set(requested).isSubset(of: Set(selected)))
            if !reconcile { self.discardSelection(affected) }
            self.applyFolderScan(changes, confirmed: Set(result.newNameMap.keys))
            // A later collapse can still follow its renamed photo. An unrelated new
            // selection is already reconciled by applyFolderScan and wins outright.
            guard reconcile else { return }
            let visible = self.folder.items
            let positions = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element.url, $0.offset) })
            func mapped(_ url: URL) -> Int? {
                guard let (target, stamp) = verified[url], let index = positions[target],
                      visible[index].thumbnailStamp == stamp else { return nil }
                return index
            }
            self.resetSelectionReview()
            let survivors = requested.compactMap { url -> Int? in
                guard let index = mapped(url) else { return nil }
                let item = visible[index]
                self.reviewedVersions[item.url] = item.thumbnailStamp
                self.reviewedGroups[item.url] = result.selectionGroups[url]
                return index
            }
            self.needsReselection = survivors.isEmpty
            if let index = focus.flatMap(mapped) ?? survivors.first, index != self.folder.index {
                self.folder.jump(to: index)
                self.showImage(resetToFit: true)
            }
            self.stripAnchor = nil
            self.filmstrip.collectionView.selectionIndexPaths = Set(survivors.map { IndexPath(item: $0, section: 0) })
            self.refreshExportControl()
        }
    }

    private func reportBatchRename(_ res: BatchRenameEngine.Outcome) {
        var message = L10n.f("msg.renamedCount", "已重命名 %d 张图片", res.renamed)
        if res.failed > 0 { message += " · " + L10n.f("msg.batchFailed", "%d 个文件没能处理", res.failed) }
        if let reason = res.blockedReason { message += " · " + reason }
        flash(message, seconds: res.failed == 0 ? 2.5 : 5)
    }

    // MARK: - 修复错误的图片后缀（如 PNG / WebP 被存成 .jpg）

    private func checkFormatMismatch(for url: URL, gen: Int) {
        currentMismatch = nil
        mismatchBanner.isHidden = true
        guard !Video.isVideo(url), !CleanupUnit.isRaw(url) else { return }
        mismatchQueue.async { [weak self] in
            let found = FormatMismatch.detect(url)
            DispatchQueue.main.async {
                guard let self, self.generation == gen, self.folder.current?.url == url else { return }
                self.currentMismatch = found
                self.updateMismatchBannerVisibility()
            }
        }
    }

    func updateMismatchBannerVisibility() {
        guard let m = currentMismatch,
              !dismissedMismatchURLs.contains(m.url),
              folder.current?.url == m.url,
              mainViewerActive,
              cleanup == nil,
              border == nil,
              !isStraightening,
              peekSaved == nil,
              !slideshowActive,
              !currentIsVideo else {
            mismatchBanner.isHidden = true
            return
        }
        mismatchBanner.configure(info: m, showFolderAction: folder.count > 1)
        mismatchBanner.isHidden = false
    }

    @objc func fixCurrentExtension(_ sender: Any?) {
        guard let m = currentMismatch else { return }
        fixExtension(m)
    }

    func fixExtension(_ info: FormatMismatch.Info) {
        guard !isProcessing else { return }
        switch FormatMismatch.renameToActual(info) {
        case .success(let dest):
            let newName = dest.lastPathComponent
            if folder.current?.url == info.url {
                folder.renameCurrent(to: newName)
                refreshPhotoSearchScope()
                fileNameBar.label.stringValue = newName
                view.window?.title = newName
            } else {
                closePhotoSearchForTransition()
                folder.open(url: dest)
            }
            dismissedMismatchURLs.remove(info.url)
            currentMismatch = nil
            mismatchBanner.isHidden = true
            filmstrip.collectionView.reloadData()
            syncFilmstripSelection()
            updateHUD()
            updateExifPanel()
            view.window?.makeFirstResponder(imageView)
            flash(L10n.f("mm.fixedOne", "已修正后缀为 %@", newName))
        case .failure(let err):
            flash(L10n.f("mm.fixFailed", "修复失败：%@", err.localizedDescription), seconds: 3.5)
        }
    }

    private func reconcileRepairs(_ outcome: FormatMismatch.BatchOutcome) {
        guard !outcome.urlMap.isEmpty else { return }
        let mapping = outcome.urlMap.filter { outcome.stamps[$0.value] != nil }
        func remap(_ url: URL) -> URL { mapping[url] ?? url }
        let current = folder.current?.url, picked = Set(stripPicked.map(remap))
        let viewport = filmstrip.leadingVisibleItem().flatMap { position -> (URL, CGFloat)? in
            guard folder.items.indices.contains(position.index) else { return nil }
            return (remap(folder.items[position.index].url), position.offset)
        }
        if let saved = photoSearchSelection {
            photoSearchSelection = (saved.current.map(remap), saved.picked.map(remap), saved.count)
        }
        deferredPhotoSearchResults = nil
        for url in Set(mapping.keys).union(mapping.values) {
            prefetchedURLs.remove(url)
            dismissedMismatchURLs.remove(url)
            ratingCache[url] = nil
        }
        folder.applyRepairs(mapping, stamps: outcome.stamps)
        refreshPhotoSearchScope(invalidate: true, preservingQuery: true)
        let cv = filmstrip.collectionView
        cv.reloadData()
        if let current, mapping[current] != nil { showImage(resetToFit: false) }
        else { updateHUD() }
        if !picked.isEmpty { cv.selectionIndexPaths = selectionPaths(for: picked) }
        if let (url, offset) = viewport, let index = folder.index(of: url) {
            cv.layoutSubtreeIfNeeded()
            if let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
                filmstrip.cancelCentering()
                filmstrip.restoreViewport(frame.minX + offset, for: folder.index)
            }
        }
        loadCaptureDatesIfNeeded()
        requestFolderScan()
    }

    @objc func fixMismatchedExtensions(_ sender: Any?) {
        guard !isProcessing, mismatchSheet == nil, cleanup == nil, mainViewerActive, !gallery.active,
              let current = folder.current, let host = view.window, host.isVisible,
              let owner = host.windowController as? ViewerWindowController,
              let folderURL = folder.folderURL,
              let directory = RawFileSafety.FileIdentity(at: folderURL.resolvingSymlinksInPath(), directory: true) else { return }
        let retry = L10n.t("mm.retry", "窗口或文件已变化，请重新检查文件夹。")
        guard host.attachedSheet == nil else { flash(retry); return }
        let items = folder.items, revision = folderGeneration, id = UUID()
        let urls = items.map(\.url)
        let matchesSource = { [weak self, weak host, weak owner] in
            guard let self, let host, let owner, owner.window === host, owner.contentViewController === self,
                  self.view.window === host, self.folderGeneration == revision, self.folder.folderURL == folderURL,
                  let now = RawFileSafety.FileIdentity(at: folderURL.resolvingSymlinksInPath(), directory: true) else { return false }
            return directory.isSameFile(as: now)
        }
        let folderName = folderURL.lastPathComponent
        let oldCurrentURL = current.url
        mismatchScan = id
        isProcessing = true
        flash(L10n.t("mm.scanning", "正在检查图片格式…"), seconds: 10)
        #if DEBUG
        let before = beforeMismatchScan
        #endif
        mismatchQueue.async { [weak self, weak host] in
            #if DEBUG
            before?()
            #endif
            let found = FormatMismatch.scan(urls)
            let unchanged = items.allSatisfy { $0.thumbnailStamp == FolderWatcher.stamp(of: $0.url) }
            DispatchQueue.main.async {
                guard let self, self.mismatchScan == id else { return }
                self.mismatchScan = nil
                self.isProcessing = false
                guard let host, matchesSource(), host.isVisible, !host.isMiniaturized else { return }
                guard unchanged, self.folder.items.map(\.url) == urls, self.folder.current?.url == oldCurrentURL,
                      self.mainViewerActive, !self.gallery.active, self.cleanup == nil,
                      self.mismatchSheet == nil, host.attachedSheet == nil, host.sheets.isEmpty else { self.flash(retry); return }
                if found.isEmpty {
                    self.flash(L10n.t("mm.noneFound", "当前文件夹所有图片的后缀均与实际格式一致"), seconds: 2.4)
                    return
                }
                let sheet = FormatMismatchWindowController(items: found, folderName: folderName) { [weak self] outcome, mode in
                    guard let self, matchesSource() else { return }
                    self.reconcileRepairs(outcome)
                    if outcome.failed == 0 {
                        let msg = mode == .renameExtension
                            ? L10n.f("mm.fixedBatchRename", "已修正 %d 张图片的后缀，访达缩略图已恢复", outcome.fixed)
                            : L10n.f("mm.fixedBatchJPEG", "已将 %d 张图片转为标准 JPEG", outcome.fixed)
                        self.flash(msg, seconds: 3.0)
                    } else {
                        let message = L10n.f("mm.fixedBatchPartial", "已修复 %1$d 张，%2$d 张失败", outcome.fixed, outcome.failed)
                        self.flash(outcome.firstError.map { message + " · " + $0 } ?? message, seconds: 5)
                    }
                }
                sheet.canApply = { [weak self, weak host, weak sheet] in
                    guard let self, let host, let sheet, self.mismatchSheet === sheet, host.isVisible,
                          matchesSource(), !self.isProcessing else { self?.flash(retry); return false }
                    return true
                }
                sheet.onClose = { [weak self, weak sheet] in
                    guard let self, self.mismatchSheet === sheet else { return }
                    self.mismatchSheet = nil
                }
                self.mismatchSheet = sheet
                sheet.present(attachedTo: host)
            }
        }
    }

    // MARK: - Temporary folder search scope

    private struct SearchSelection {
        let current: ImageItem?
        let selected: [ImageItem]
        let anchor: ImageItem?
    }
    private var frozenSelection: SearchSelection?

    private func captureSearchSelection() -> SearchSelection {
        let items = folder.items
        func item(_ i: Int) -> ImageItem? { items.indices.contains(i) ? items[i] : nil }
        return SearchSelection(current: folder.current,
                               selected: filmstrip.collectionView.selectionIndexPaths.sorted().compactMap { item($0.item) },
                               anchor: stripAnchor.flatMap(item))
    }

    private func freezeFolderSearch() {
        guard let search = photoSearchController, search.isMounted else { return }
        if folder.hasCleanupSearchScope {
            frozenSelection = captureSearchSelection()
            folder.freezeSearch()
        }
        deferredPhotoSearchResults = nil
        photoSearchGeneration &+= 1
        search.handOffResults()
    }

    private func releaseFolderSearch(useNewSelection: Bool = false) {
        guard let frozenSelection else { return }
        self.frozenSelection = nil
        photoSearchSelection = nil
        let selection = useNewSelection ? captureSearchSelection() : frozenSelection
        let previous = folder.current?.url
        let available = Dictionary(uniqueKeysWithValues: folder.items.map { ($0.url, $0) })
        func survivor(_ item: ImageItem) -> URL? {
            guard let stamp = item.thumbnailStamp, stamp == available[item.url]?.thumbnailStamp,
                  stamp == FolderWatcher.stamp(of: item.url) else { return nil }
            return item.url
        }
        let picked = selection.selected.compactMap(survivor)
        let current = selection.current.flatMap(survivor) ?? picked.first ?? folder.items.lazy.compactMap(survivor).first
        let anchor = selection.anchor.flatMap(survivor)
        folder.setPhotoSearchMatches(nil, keeping: current)
        reloadPhotoSearchProjection(previous: previous, picked: picked)
        stripAnchor = anchor.flatMap(folder.index(of:))
        if current == nil { needsReselection = true }
        refreshExportControl()
        requestFolderScan()
    }
}

// MARK: - 胶片条数据源

extension ViewerViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        folder.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.filmstripID, for: indexPath) as! FilmstripItem
        item.clearFolderThumbnail()
        item.itemIndex = indexPath.item
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        if let cell = item as? FilmstripItem { bindFilmstripCell(cell, at: indexPath.item) }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        (item as? FilmstripItem)?.clearFolderThumbnail()
    }

    /// 滚动停稳后只补可见且缺图的格子；每格持有自己的请求，复用或离屏时立即取消。
    private func loadVisibleFilmstripThumbs() {
        let collection = filmstrip.collectionView
        for case let cell as FilmstripItem in collection.visibleItems() {
            if let index = collection.indexPath(for: cell)?.item { bindFilmstripCell(cell, at: index) }
        }
    }

    private func bindFilmstripCell(_ cell: FilmstripItem, at index: Int, canRetry: Bool = true) {
        cell.itemIndex = index
        guard folder.items.indices.contains(index) else { cell.clearFolderThumbnail(); return }
        let photo = folder.items[index]
        let url = photo.url
        let stamp = photo.thumbnailStamp
        let isVideo = Video.isVideo(url)
        if cell.representedURL != url || cell.representedStamp != stamp {
            cell.clearFolderThumbnail()
            cell.representedURL = url
            cell.representedStamp = stamp
            cell.setDuration(isVideo ? Video.cachedMeta(url)?.duration : nil)
        }
        cell.setMarked(photo.marked)
        cell.setTagColors(photo.tagColors)
        guard !cell.hasThumbnail, cell.thumbnailRequest == nil else { return }
        if let cached = loader.cachedThumb(for: url, stamp: stamp) {
            cell.setThumbnail(cached)
            return
        }
        guard !filmstrip.isFastScrolling else { return }
        let loader = self.loader
        let generation = folderGeneration
        let op = BlockOperation()
        cell.thumbnailRequest = op
        let finish: (CGImage?, Double?) -> Void = { [weak self, weak cell, weak op] image, duration in
            guard let self, let cell, let op, cell.thumbnailRequest === op else { return }
            cell.thumbnailRequest = nil
            guard !op.isCancelled, self.folderGeneration == generation,
                  let current = self.filmstrip.collectionView.indexPath(for: cell)?.item else { return }
            guard current == index, cell.representedURL == url, cell.representedStamp == stamp,
                  self.folder.items.indices.contains(index), self.folder.items[index].url == url,
                  self.folder.items[index].thumbnailStamp == stamp else {
                self.bindFilmstripCell(cell, at: current)
                return
            }
            if image == nil && canRetry {
                self.bindFilmstripCell(cell, at: current, canRetry: false)
                return
            }
            cell.setThumbnail(image)
            if isVideo { cell.setDuration(duration) }
        }
        #if DEBUG
        if let debugRequestThumb { debugRequestThumb(url) { finish($0, nil) }; return }
        #endif
        op.addExecutionBlock { [weak op] in
            guard op?.isCancelled == false else { return }
            let t = DiskIO.run(for: url, priority: .visible, isCancelled: { [weak op] in op?.isCancelled == true }) {
                loader.thumb(for: url, stamp: stamp, isCancelled: { [weak op] in op?.isCancelled == true })
            }
            // 视频出缩略图时顺带读过文件头，时长已经在缓存里
            let d = isVideo ? Video.cachedMeta(url)?.duration : nil
            DispatchQueue.main.async { finish(t, d) }
        }
        thumbQueue.addOperation(op)
    }

    func collectionView(_ collectionView: NSCollectionView, shouldSelectItemsAt indexPaths: Set<IndexPath>) -> Set<IndexPath> {
        if let path = indexPaths.min() { filmstripClicked(path.item, []) }
        return []
    }
}

// MARK: - 拖放

private final class DropView: NSView {
    var onDrop: ([URL]) -> Void = { _ in }
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else {
            return false
        }
        onDrop(urls)
        return true
    }
}

// MARK: - 菜单勾选状态

extension ViewerViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if volumeOffline { return menuItem.action == #selector(openFolderPanel(_:)) }
        if let target = menuItem.representedObject as? OpenWithSelection { return acceptsOpenWith(target) }
        if menuItem.menu?.supermenu != nil, ViewerCommandContext().folder !== self { return false }
        if let valid = gallery.validate(menuItem, canEnter: canEnterGallery) { return valid }
        if menuItem.action == #selector(batchRename(_:)) { return canBatchRename }
        if menuItem.action == #selector(revealInFinder(_:)) { menuItem.title = L10n.t("menu.reveal", "在 Finder 中显示") }
        if menuItem.action == #selector(setWallpaper(_:)) { menuItem.title = L10n.t("menu.wallpaper", "设为桌面壁纸") }
        // A right-click inside a multiple selection preserves it. Single-photo tools
        // must not silently act on whichever member happens to be on the canvas.
        if let parent = menuItem.menu?.supermenu, parent === imageView.menu,
           [#selector(toggleBeforeAfter(_:)), #selector(toggleLUTPanel(_:)), #selector(switchRawJPEGMember(_:))].contains(menuItem.action),
           filmstrip.collectionView.selectionIndexPaths.count > 1 { return false }
        #if !FLIPIC_PRO
        if menuItem.action == #selector(zoomToEye(_:)) { return canZoomToEye }
        if menuItem.action == #selector(compareDelivery(_:)) {
            return DeliveryAvailability.shared.allows(menuItem) && canOpenBeforeAfterComparison && !beforeAfterComparison.isActive && stripPicked.isEmpty
        }
        #endif
        if menuItem.action == #selector(copyToFavorite(_:)) { return DeliveryAvailability.shared.allows(menuItem) && canCopyToFavorite }
        if menuItem.action == #selector(removeFavoriteFolder(_:)) { return true }
        if menuItem.action == #selector(copyByRating(_:)) { return canCopyToFavorite && folder.folderURL != nil }
        if menuItem.action == #selector(reviewFolderCleanup(_:)) { return canReviewFolderCleanup(menuItem) }
        if menuItem.action == #selector(selectByFilename(_:)) {
            return canSelectByFilename && view.window?.attachedSheet == nil
        }
        if menuItem.action == #selector(showPhotoSearch(_:)) {
            menuItem.title = L10n.t("photoSearch.field", "搜索照片")
            return canMountPhotoSearch
        }
        if let cleanup {
            if menuItem.action == #selector(undo(_:)) { return cleanup.canUndo }
            return menuItem.action == #selector(toggleCleanup(_:)) || menuItem.action == #selector(showSettings(_:))
                || menuItem.action == #selector(closePhotosOrWindow(_:))
                || menuItem.action == #selector(showAbout(_:)) || menuItem.action == #selector(showShortcuts(_:))
        }
        if menuItem.action == #selector(toggleCleanup(_:)) {
            menuItem.state = .off
            return canEnter(.cleanup)
        }
        if menuItem.action == #selector(straighten(_:)) { return canEnter(.crop) }
        if [#selector(rotateCW(_:)), #selector(rotateCCW(_:))].contains(menuItem.action) { return canRotateCanvas && folder.current != nil }
        if [#selector(navigateForward(_:)), #selector(navigateBackward(_:)), #selector(goFirst(_:)), #selector(goLast(_:))].contains(menuItem.action) { return canEnter(.page) }
        if menuItem.action == #selector(restoreLastTrash(_:)) {
            return Self.canRestoreTrash && !isProcessing
        }
        if menuItem.action == #selector(revealLastTrash(_:)) {
            return Self.canRestoreTrash
        }
        if menuItem.action == #selector(undo(_:)) {
            if let w = view.window, w.firstResponder is NSText { return w.undoManager?.canUndo ?? false }
            return (!Self.lastBatchRename.isEmpty || Self.canRestoreTrash) && !isProcessing
        }
        if menuItem.action == #selector(NSText.selectAll(_:)) {
            if let w = view.window, w.firstResponder is NSText { return true }
            if liveText?.hasTextSelection == true { return true }
            return compareView == nil && folder.count > 0
        }
        if let mode = ViewerExportCommands.menuMode(for: menuItem.action) {
            return exportCommands(targetCount: exportableTargetCount()).validate(menuItem, mode: mode)
        }
        if menuItem.action == #selector(toggleLUTPanel(_:)) {
            return viewerLUT.panel?.window?.isVisible == true || canUseLUTPanel
        }
        if menuItem.action == #selector(batchConvert(_:)) {
            return !batchTargets().urls.isEmpty && !isProcessing
        }
        if menuItem.action == #selector(setSortKey(_:)) {
            // 跟随访达时打勾的是「跟随访达」，访达里实际用的那种排序标一条短横
            let follows = FolderModel.followsFinder
            menuItem.state = menuItem.tag == -1 ? (follows ? .on : .off)
                : menuItem.tag != folder.sortKey.rawValue ? .off : follows ? .mixed : .on
        } else if menuItem.action == #selector(toggleInfoLevel(_:)) {
            menuItem.state = exifPanel.level == .all ? .on : .off
        } else if menuItem.action == #selector(toggleEscCloses(_:)) {
            menuItem.state = Self.escCloses ? .on : .off
        } else if menuItem.action == #selector(toggleFadeTransition(_:)) {
            menuItem.state = ZoomableImageView.fadeTransition ? .on : .off
        } else if menuItem.action == #selector(setSlideshowInterval(_:)) {
            menuItem.state = menuItem.tag == slideshowInterval ? .on : .off
        } else if menuItem.action == #selector(openInEditor(_:)) {
            // 多选时标题带上张数
            let n = stripPicked.isEmpty ? 1 : editTargetURLs().count
            if let app = editorAppURL {
                menuItem.title = n > 1 ? L10n.f("menu.editInCount", "在%1$@中编辑 %2$d 张", Self.spaced(Self.appName(app)), n)
                    : L10n.f("menu.editIn", "在%@中编辑", Self.spaced(Self.appName(app)))
            } else {
                menuItem.title = n > 1 ? L10n.f("menu.editChooseCount", "在后期软件中编辑 %d 张…", n)
                    : L10n.t("menu.editChoose", "在后期软件中编辑…")
            }
            return folder.current != nil
        } else if menuItem.action == #selector(setWheelAction(_:)) {
            menuItem.state = (menuItem.tag == 1) == ZoomableImageView.wheelNavigates ? .on : .off
        } else if menuItem.action == #selector(toggleWheelZoomInverted(_:)) {
            menuItem.state = ZoomableImageView.wheelZoomInverted ? .on : .off
        } else if menuItem.action == #selector(setRatingMenu(_:)) {
            menuItem.state = menuItem.tag == currentRating ? .on : .off
            return folder.current != nil
        } else if menuItem.action == #selector(toggleSortReversed(_:)) {
            menuItem.state = folder.sortReversed ? .on : .off
        } else if menuItem.action == #selector(toggleCompare(_:)) {
            menuItem.state = (compareView?.panes.count ?? 0) == 2 ? .on : .off
            return menuItem.state == .on || canEnter(.compare)
        } else if menuItem.action == #selector(toggleCompare4(_:)) {
            menuItem.state = compareView?.panes.count == 4 ? .on : .off
            return menuItem.state == .on || canEnter(.compare)
        } else if menuItem.action == #selector(compareCount(_:)) {
            menuItem.state = compareView?.panes.count == menuItem.tag ? .on : .off
            let selected = filmstrip.collectionView.selectionIndexPaths.count
            let available = compareView == nil && selected >= 2 ? selected : folder.count
            return menuItem.state == .on || canEnter(.compare) && CompareView.counts.contains(menuItem.tag) && available >= menuItem.tag
        } else if menuItem.action == #selector(compareSelection(_:)) {
            let count = filmstrip.collectionView.selectionIndexPaths.count
            CompareView.updateSelectionTitle(menuItem, count: count)
            return canEnter(.compare) && compareView == nil && count >= 2
        } else if menuItem.action == #selector(setRatingFilter(_:)) {
            let current: Int = { if case .minRating(let n) = folder.filter { return n }; return folder.filter == nil ? 0 : -1 }()
            menuItem.state = menuItem.tag == current ? .on : .off
            return folder.totalCount > 0
        } else if menuItem.action == #selector(exportToFolder(_:)) {
            if let panel = gallery.panel { return panel.canExportSelection && !isProcessing }
            return folder.count > 0 && !needsReselection && !isProcessing
        } else if menuItem.action == #selector(toggleCompareSync(_:)) {
            menuItem.state = compareSynced ? .on : .off
            return validPane(at: compareActive) != nil
        } else if menuItem.action == #selector(closePhotosOrWindow(_:)) {
            menuItem.title = folder.totalCount > 0 ? L10n.t("menu.closePhotos", "关闭照片") : L10n.t("menu.close", "关闭窗口")
        } else if menuItem.action == #selector(togglePinned(_:)) {
            menuItem.state = isPinned ? .on : .off
        } else if menuItem.action == #selector(shareLivePhoto(_:)) {
            return liveSharePhoto != nil && view.window?.attachedSheet == nil
        } else if menuItem.action == #selector(shareCurrent(_:)) {
            return folder.current != nil && cleanup == nil
        } else if menuItem.action == #selector(toggleToolbar(_:)) {
            menuItem.state = Self.showToolbar ? .on : .off
        } else if menuItem.action == #selector(setTagColorMenu(_:)) {
            return validateTagColorItem(menuItem)
        } else if menuItem.action == #selector(clearTagColors(_:)) {
            return folder.current != nil && cleanup == nil
        } else if menuItem.action == #selector(setTagFilter(_:)) {
            let current = { if case .colorTag(let c) = folder.filter { return c.index }; return folder.filter == nil ? 0 : -1 }()
            menuItem.state = menuItem.tag == current ? .on : .off
            return folder.totalCount > 0
        } else if menuItem.action == #selector(copyFileNames(_:)) {
            return folder.current != nil && cleanup == nil
        } else if menuItem.action == #selector(copyMarkedFileNames(_:)) {
            return folder.markedCount > 0 && cleanup == nil
        } else if menuItem.action == #selector(toggleMark(_:)) {
            menuItem.title = menuItem.menu === cornerBar.rating.menu ? Self.markMenuTitle(folder.current?.marked ?? false) : markMenuTitle
            return folder.current != nil
        } else if menuItem.action == #selector(toggleMarkedOnly(_:)) {
            menuItem.state = folder.markedOnly ? .on : .off
            return folder.totalCount > 0
        } else if menuItem.action == #selector(copy(_:)) {
            return liveText?.hasTextSelection == true || (cleanup == nil && folder.current != nil)
        } else if menuItem.action == #selector(copyImage(_:)) {
            return folder.current != nil
        } else if menuItem.action == #selector(toggleSlideshow(_:)) {
            // 右键菜单里的那一项放映中改叫「停止」；主菜单里的标题不变
            if menuItem.menu === imageView.menu {
                menuItem.title = slideshowActive ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : L10n.t("menu.slideshow", "幻灯片放映")
            }
            return slideshowActive || canEnter(.slideshow)
        } else if menuItem.action == #selector(addBorder(_:)) {
            menuItem.state = border != nil ? .on : .off
            return border != nil || canAddBorder
        } else if menuItem.action == #selector(toggleHistogram(_:)) {
            menuItem.state = inspect.showHistogram ? .on : .off
            return canInspectCanvas
        } else if menuItem.action == #selector(toggleClipping(_:)) {
            menuItem.state = inspect.showClipping ? .on : .off
            return canInspectCanvas
        } else if menuItem.action == #selector(toggleFocusPeaking(_:)) {
            menuItem.state = inspect.showPeaking ? .on : .off
            return canInspectCanvas
        } else if menuItem.action == #selector(toggleAFPoint(_:)) {
            menuItem.state = inspect.showAF ? .on : .off
            return canInspectCanvas
        } else if menuItem.action == #selector(copyAllText(_:)) {
            return folder.current != nil && imageView.debugHasImage && mainViewerActive
        } else if menuItem.action == #selector(fixCurrentExtension(_:)) {
            if let m = currentMismatch, cleanup == nil, !currentIsVideo, folder.current?.url == m.url {
                menuItem.isHidden = false
                menuItem.title = L10n.f("mm.menuFixOne", "修正后缀为 .%1$@（实际为 %2$@）", m.suggestedExt, m.actual.displayName)
                return !isProcessing
            }
            menuItem.isHidden = true
            return false
        } else if menuItem.action == #selector(fixMismatchedExtensions(_:)) {
            return folder.count > 0 && !isProcessing && cleanup == nil
        } else if menuItem.action == #selector(toggleRawJPEGMerge(_:)) {
            menuItem.state = FolderModel.mergeRawJPEG ? .on : .off
        } else if menuItem.action == #selector(switchRawJPEGMember(_:)) {
            return canSwitchRawJPEG
        }
        #if FLIPIC_PRO
        if let r = validateFilmMenuItem(menuItem) { return r }
        if menuItem.action == #selector(toggleBeforeAfter(_:)) {
            menuItem.state = beforeAfter != nil ? .on : .off
            return folder.current != nil
        } else if menuItem.action == #selector(sendToSlot(_:)) {
            menuItem.title = SendTo.menuTitle(menuItem.tag)
            return folder.current != nil && !isProcessing
        } else if menuItem.action == #selector(runPresetMenu(_:)) {
            return folder.totalCount > 0 && !isProcessing && cleanup == nil
        } else if menuItem.action == #selector(toggleSendToMoves(_:)) {
            menuItem.state = SendTo.moves ? .on : .off
        } else if menuItem.action == #selector(splitByRating(_:)) {
            return folder.totalCount > 0 && !isProcessing
        } else if menuItem.action == #selector(trashUnpicked(_:)) {
            return folder.totalCount > 0 && !isProcessing
        } else if menuItem.action == #selector(openAllInEditor(_:)) {
            return folder.count > 0
        } else if menuItem.action == #selector(searchContent(_:)) {
            menuItem.state = contentSearch?.isOpen == true ? .on : .off
            return folder.totalCount > 0
        } else if menuItem.action == #selector(matchNameList(_:)) {
            if case .nameList = folder.filter { menuItem.state = .on } else { menuItem.state = .off }
            return folder.totalCount > 0 && cleanup == nil
        }
        #else
        if menuItem.action == #selector(toggleBeforeAfter(_:)) {
            let active = beforeAfterComparison.isActive
            menuItem.state = active ? .on : .off
            return active || canOpenBeforeAfterComparison
        }
        #endif
        return true
    }
}

// MARK: - 右键「打开方式」子菜单

extension ViewerViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) { populateOpenWithMenu(menu) }
}

extension ViewerViewController: PHLivePhotoViewDelegate {
    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        livePhotoView.isHidden = true
    }
}

#if DEBUG
// MARK: - 诊断与截图模式的状态和操作

extension ViewerViewController {
    @MainActor
    struct ViewerDiagnostics {
        private let owner: ViewerViewController
        fileprivate init(_ owner: ViewerViewController) { self.owner = owner }

        // Visibility of chrome, for logs and screenshot sequencing.
        var hudHidden: Bool { owner.hudView.isHidden }
        var toolbarHidden: Bool { owner.toolbarView.isHidden }
        var toolbarAlpha: CGFloat { owner.toolbarView.alphaValue }
        var cornerInfoToolTip: String? { owner.cornerBar.info.toolTip }
        var ratingLabelText: String { owner.ratingLabel.stringValue }
        var ratingLabelHidden: Bool { owner.ratingLabel.isHidden }
        var ratingBadgeHidden: Bool { owner.ratingBadge.isHidden }
        var ratingBadgeText: String { owner.ratingBadge.label.stringValue }
        var markMenuTitle: String { owner.markMenuTitle }
        var markBadgeHidden: Bool { owner.markBadge.isHidden }
        var markedOnlyPillHidden: Bool { owner.markedOnlyPill.isHidden }
        var hudNameText: String { owner.hudNameLabel.stringValue }
        var liveBadgeHidden: Bool { owner.liveBadge.isHidden }
        func hoverLiveBadge(_ inside: Bool) { owner.liveBadge.onHover?(inside) }
        var liveViewHidden: Bool { owner.liveView?.isHidden ?? true }
        var liveViewPresent: Bool { owner.liveView != nil }
        var liveViewHasPhoto: Bool { owner.liveView?.livePhoto != nil }
        var liveViewMatchesImageFrame: Bool { owner.liveView?.frame == owner.imageView.frame }
        var liveMoviePresent: Bool { owner.liveMovie != nil }
        var recentCount: Int { owner.recentList.arrangedSubviews.count }
        var trashToolTip: String? { owner.shortcutTips.first { $0.action == .trash }?.button.toolTip }

        // Modes.
        var compareActive: Int { owner.compareActive }
        var rapidPaging: Bool { owner.rapidPaging }
        var slideshowPaused: Bool { owner.slideshow.paused }
        var slideshowTimerRunning: Bool { owner.slideshow.playing }
        var peekActive: Bool { owner.peekSaved != nil }
        var peekOpenedFromOpen: Bool { owner.peekFromOpen }
        var batchAlertWindow: NSWindow? { owner.shotBatchAlert?.window }
        func dragURLs(from index: Int) -> [URL] { owner.filmstripDragURLs(from: index) }
        var editTarget: URL? { owner.editTargetURL() }

        /// Treats Option as held for one synchronous operation, matching a user dragging a pane.
        func withOptionHeld(_ body: () -> Void) {
            let previous = owner.debugOptionHeld
            owner.debugOptionHeld = true
            defer { owner.debugOptionHeld = previous }
            body()
        }

        // Entry points the diagnostics sequence through the same code paths as the UI.
        func startSlideshow() { owner.startSlideshow() }
        func beginPeek() -> Bool { owner.beginPeek() }
        func endPeek() { owner.endPeek() }
        func restartLiveText() { owner.scheduleLiveText(restart: true) }
        func scheduleSlideshowTimer() { owner.scheduleSlideshowTimer() }
        func pointerExitedControls() { owner.controlVisibility.pointerExited() }
        func open(with app: URL) {
            let item = NSMenuItem()
            item.representedObject = app
            owner.openWithMenuItem(item)
        }
        func setSlideshowInterval(_ seconds: Int) { owner.slideshowInterval = seconds }
        func setEditorApp(_ url: URL?) { owner.editorAppURL = url }
    }
}
#endif
