import AppKit
import QuartzCore
import CoreImage

extension NSEvent {
    /// Drop queued wheel ticks before they can start more work on a busy main thread.
    /// Preserve gesture phases so AppKit sees the start and end of trackpad scrolling.
    var isBackloggedWheelTick: Bool {
        isBackloggedWheelTick(at: ProcessInfo.processInfo.systemUptime)
    }

    func isBackloggedWheelTick(at now: TimeInterval) -> Bool {
        phase.isEmpty && momentumPhase.isEmpty && timestamp > 0 && now - timestamp > 0.15
    }
}

/// 以 CALayer 承载 CGImage 的可缩放平移视图。
/// scale 是「每个原图像素对应多少屏幕点」，origin 是图像左上角在视图（翻转坐标系）里的位置。
/// 坐标按原图逻辑尺寸计算，图层里放的可以是降采样预览：换成全分辨率图时画面不跳、比例不变。
final class ZoomableImageView: NSView {

    var onZoomChange: ((CGFloat) -> Void)?
    var onNavigate: ((Int) -> Void)?
    var onMouseWheelNavigate: ((Int) -> Void)?
    var onFirst: (() -> Void)?
    var onLast: (() -> Void)?
    var onToggleInfo: (() -> Void)?
    var onToggleFilmstrip: (() -> Void)?
    var onToggleGallery: (() -> Void)?
    private var galleryInputEnded = false
    private var galleryKey: UInt16?
    func endGalleryInput() {
        galleryInputEnded = true
        galleryKey = NSApp.currentEvent.flatMap { $0.type == .keyDown ? $0.keyCode : nil }
    }

    func consumesGalleryRepeat(_ event: NSEvent) -> Bool {
        if !event.isARepeat { galleryKey = nil }
        return event.isARepeat && galleryKey == event.keyCode
    }
    var onToggleFullscreen: (() -> Void)?
    var onTrash: (() -> Void)?
    var onEscape: (() -> Void)?
    var onSlideshow: (() -> Void)?
    var onRename: (() -> Void)?
    /// 其余自定义快捷键交给看图界面处理
    var onCommand: ((ShortcutAction) -> Void)?
    var onActivity: (() -> Void)?
    var onFirstFrame: ((CGSize) -> Void)?
    /// 放大到当前图层图片分辨率不够用时触发一次（每张图最多一次），由上层去解码全分辨率图
    var onNeedsDetail: (() -> Void)?
    /// 空格开 / 关「窗口贴合图片」预览（同访达空格预览）；onPeekBegin 返回 false 表示当前不能进入（如全屏）
    var onPeekBegin: (() -> Bool)?
    var onPeekEnd: (() -> Void)?
    /// 并排对比：鼠标按下（用来切换当前格）、缩放或位置变了（同步给其他格）
    var onMouseDown: (() -> Void)?
    var onComparePane: (() -> Void)?
    var onViewChange: ((ViewState, Bool) -> Void)?
    /// 照片在视图里的位置变了（缩放、平移、换图、视图变大小）：叠在照片上的实况文本跟着对齐
    var onImageFrameChange: (() -> Void)?
    /// 旋转了视图：显示的图换了，之前识别出的文字位置作废
    var onRotate: (() -> Void)?

    var allowsZoom = true

    private enum Mode { case fit, free }

    private let imageLayer = CALayer()
    /// 过曝/死黑警示与焦点峰值叠加层（贴在 imageLayer 正上方，缩放平移自动同步）
    private let inspectLayer = CALayer()
    /// 相机对焦框取景器角标（暗底描边 + 亮绿前景，任何背景都清晰）
    private let afShadowLayer = CAShapeLayer()
    private let afLayer = CAShapeLayer()
    private var afBoxes: [CGRect] = []
    /// 照片没铺满时露出来的底：这张照片缩成几十像素再模糊、压暗后铺满整个视图
    private let backdropLayer = CALayer()
    private var backdropGeneration = 0
    private var backdropOpaque = false
    /// 只有主看图界面用磨砂底；并排对比、修图前后对比要比颜色，保持纯黑
    var allowsBackdrop = false { didSet { refreshBackdrop() } }
    /// 全屏时的「磨砂玻璃」：窗口后面没东西可透，改用照片的明暗（去掉颜色）模糊出来当底
    var monoBackdrop = false { didSet { if oldValue != monoBackdrop { refreshBackdrop() } } }
    /// 固定的底图（全屏时模糊过的桌面壁纸），设了就不再按照片生成
    var backdropOverride: CGImage? { didSet { refreshBackdrop() } }
    /// 当前是视频：底不按第一帧（封面）的颜色做。视频一播画面就变了，按封面模糊出来的底会一直留在视频四周，
    /// 看起来像第一帧垫在视频后面；视频照用纯色底（全屏磨砂玻璃时的壁纸底照常）
    var showingVideo = false { didSet { if oldValue != showingVideo { refreshBackdrop() } } }
    private var image: CGImage? {        // 当前显示（已应用旋转）的图
        didSet {
            lutPreviewImage = nil
            setLUTPreviewHUDVisible(false)
            if !animationActive { onLUTSourceChange?() }
        }
    }
    private var baseImage: CGImage?      // 未旋转原图
    var onLUTSourceChange: (() -> Void)?
    var onLUTPreviewChange: (() -> Void)?
    private(set) var lutPreviewImage: CGImage?
    private var lutPreviewHUD: ViewerLUTPreviewHUD?
    private var quarterTurns = 0
    /// 拉直的角度（顺时针为正，±45°），在 90° 旋转之后再转；转完居中裁成同比例的正矩形
    private(set) var fineDegrees: Double = 0
    /// 没保存的手动裁剪框（CropGeometry 的坐标，原图像素）；nil = 没裁过，拉直时自动取同比例的最大框
    private(set) var crop: CropGeometry.Crop?
    /// 裁剪时选的比例和横竖互换，再进裁剪时还在
    private(set) var cropAspect = CropGeometry.Aspect.original
    private(set) var cropAspectSwapped = false
    /// 裁剪与拉直进行中：盖在照片上的裁剪框（非 nil 就是在这个模式里）
    private var cropOverlay: CropOverlayView?
    /// 用户想要的框（上次拖出来或选比例定下的）；角度变了从它重新放进照片，角度调回来框也回来
    private var cropWanted = CropGeometry.Crop(center: .zero, size: .zero)
    /// 框是「这个中心、这个比例能放下的最大」，角度变了跟着变大变小；手动拖过就不再自动变大
    private var cropGrows = true
    /// 现在画在屏幕上的框
    private var cropNow = CropGeometry.Crop(center: .zero, size: .zero)
    /// 进裁剪前的状态，取消时回到这里
    private var cropEntry: (turns: Int, degrees: Double, crop: CropGeometry.Crop?, aspect: CropGeometry.Aspect, swapped: Bool)?
    private struct CropState: Equatable {
        let turns: Int
        let degrees: Double
        let frame: CropGeometry.Crop
        let aspect: CropGeometry.Aspect
        let swapped: Bool
        let split: CropSplitSpec?
    }
    private var initialCrop: CropState?
    private var cropState: CropState {
        // During automatic positioning compare the destination, never an animation frame.
        let frame = cropTween == nil ? cropNow : CropGeometry.fitted(cropWanted, image: turnedSize, degrees: fineDegrees, grow: cropGrows)
        return CropState(turns: quarterTurns, degrees: fineDegrees, frame: frame, aspect: cropAspect,
                         swapped: cropAspectSwapped, split: splitSpec)
    }
    var hasCropChanges: Bool { isCropping && initialCrop != cropState }
    private var fineGridHide: DispatchWorkItem?
    /// 切图（Pro）：设了就是在切图模式，框按整体比例锁定、框上画分格；nil = 普通裁剪
    private(set) var splitSpec: CropSplitSpec?
    var isSplitMode: Bool { splitSpec != nil }
    /// 这一次裁剪里用户有没有亲手拖过框（拖动或拉手柄）。没拖过，换比例、换分格时框都放在主体上；拖过就照原来的规矩
    private(set) var cropTouched = false
    /// 找主体用的缓存键（照片路径 + 修改时间），看图界面进裁剪前设；nil 就不找，框居中
    var cropSubjectKey: String?
    /// 主体：归一化、左上原点、相对没转过的照片。nil = 还没找到或者没有
    private var subjectNorm: CGRect?
    private(set) var cropSession = 0
    private var cropTween: Timer?
    /// 框、比例或角度变了（底部那条跟着更新尺寸和比例）
    var onCropChange: (() -> Void)?
    /// 在框里双击 = 完成
    var onCropApply: (() -> Void)?
    /// 底部被裁剪条挡住的高度：裁剪时照片和手柄让开它
    var cropBottomInset: CGFloat = 0 { didSet { if oldValue != cropBottomInset, isCropping { layoutCrop() } } }
    private var logicalSize: CGSize = .zero   // 原图（已校正方向、未旋转）像素尺寸
    private var detailRequested = false
    /// Recheck detail on the next layout or zoom when the comparison grid changes resolution limits.
    func resetDetailRequest() { detailRequested = false }
    /// 正在显示快速连翻时的低清草图：清晰预览马上就来，这时不按草图的分辨率去要原图
    private var showingDraft = false
    private var spacePeeking = false
    private var animationID: UUID?
    private var animationActive: Bool { animationID != nil }
    private var mode: Mode = .fit
    private var scale: CGFloat = 1
    private var origin: CGPoint = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        backdropLayer.contentsGravity = .resizeAspectFill
        backdropLayer.magnificationFilter = .linear
        backdropLayer.isHidden = true
        layer?.addSublayer(backdropLayer)
        layer?.addSublayer(imageLayer)
        imageLayer.isHidden = true
        inspectLayer.contentsGravity = .resize
        inspectLayer.isHidden = true
        imageLayer.addSublayer(inspectLayer)
        for (l, color, lw) in [(afShadowLayer, NSColor.black.withAlphaComponent(0.65).cgColor, CGFloat(3.5)),
                               (afLayer, NSColor(srgbRed: 0.20, green: 0.92, blue: 0.48, alpha: 0.95).cgColor, CGFloat(1.8))] {
            l.fillColor = nil
            l.strokeColor = color
            l.lineWidth = lw
            l.lineCap = .square
            l.isHidden = true
            imageLayer.addSublayer(l)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsDidChange(_:)),
                                               name: SettingsWindowController.didChange, object: nil)
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(doubleClicked(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        addGestureRecognizer(doubleClick)
    }

    /// 单击（不是双击、不是拖动）：幻灯片放映时用来暂停 / 继续。
    /// 松开鼠标后等过系统的双击间隔还没有第二下才算，免得双击缩放时先暂停了
    var onSingleClick: (() -> Void)? {
        didSet { pendingSingleClick?.cancel(); pendingSingleClick = nil }
    }
    private var pendingSingleClick: DispatchWorkItem?
    private var mouseMovedSinceDown = false

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 屏幕上这张图自己的像素尺寸（预览可能比原图小）
    var pixelSizeOfDisplayedImage: CGSize { image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero }

    /// 当前显示内容的原图像素尺寸（含视图旋转）
    var pixelSize: CGSize { image == nil ? .zero : contentSize }

    /// 转好 90° 的原图尺寸
    private var turnedSize: CGSize {
        quarterTurns % 2 == 0 ? logicalSize : CGSize(width: logicalSize.height, height: logicalSize.width)
    }

    /// 输出（保存后）的像素尺寸；裁剪进行中是按当前的框算的
    private var contentSize: CGSize {
        Straighten.outputSize(turned: turnedSize, degrees: fineDegrees, crop: isCropping ? cropForOutput : crop)
    }

    /// 有没有改过还没保存（90° 旋转、拉直或裁剪）
    var hasPendingRotation: Bool { quarterTurns != 0 || fineDegrees != 0 || crop != nil }

    private var editRenderSucceeded = false

    /// The Photos editor supplies a full-size source. Only a complete, committed crop may be used as output.
    var completedEditImage: CGImage? {
        guard !isCropping, editRenderSucceeded, let image,
              CGSize(width: image.width, height: image.height) == contentSize else { return nil }
        return image
    }

    /// During an interactive crop the layer shows the rotated source. A failed render can also paint that fallback.
    private func displayed(from src: CGImage) -> CGImage {
        if !isCropping, fineDegrees != 0 || crop != nil {
            // The crop is in full-size pixels and the displayed source may be a smaller preview.
            let width = quarterTurns % 2 == 0 ? src.width : src.height
            let scale = turnedSize.width > 0 ? CGFloat(width) / turnedSize.width : 1
            let edited = Straighten.render(src, quarterTurns: quarterTurns, degrees: fineDegrees, crop: crop?.scaled(by: scale))
            editRenderSucceeded = edited != nil
            return edited ?? ImageLoader.rotated(src, quarterTurns: quarterTurns)
        }
        let turned = ImageLoader.renderedQuarterTurn(src, quarterTurns: quarterTurns)
        editRenderSucceeded = turned != nil
        return turned ?? src
    }

    /// 当前显示图的旋转状态（导出时保持所见即所得）
    var rotationTurns: Int { quarterTurns }

    func restoreGeometry(_ recipe: LibraryEditRecipe) {
        guard let baseImage else { return }
        quarterTurns = recipe.turns
        fineDegrees = recipe.degrees
        let q = turnedSize
        crop = recipe.crop.map { rect in
            CropGeometry.Crop(rect: rect.applying(.init(scaleX: q.width, y: q.height))
                .offsetBy(dx: -q.width / 2, dy: -q.height / 2))
        }
        set(image: baseImage, logicalSize: logicalSize, resetToFit: true, isNew: false)
    }

    func recordGeometry(in recipe: inout LibraryEditRecipe) {
        recipe.turns = quarterTurns
        recipe.degrees = fineDegrees
        let q = turnedSize
        recipe.crop = crop.map {
            CropGeometry.pixelRect($0, image: q, degrees: fineDegrees)
                .applying(.init(scaleX: 1 / q.width, y: 1 / q.height))
        }
    }

    var displayedScale: CGFloat { scale }
    /// 测试用：图像当前位置
    var debugOrigin: CGPoint { origin }

    /// 诊断用：当前缩放是否等于适应窗口、图片中心偏离视图中心多少点
    var fitDiagnostics: String {
        let c = contentSize
        let center = CGPoint(x: origin.x + c.width * scale / 2, y: origin.y + c.height * scale / 2)
        return String(format: "scale=%.4f fit=%.4f centerOffset=(%.1f,%.1f)", scale, min(fitScale, 4),
                      center.x - bounds.midX, center.y - bounds.midY)
    }

    /// 测试用：每次换图都先通知一下（图、是不是换了新照片）
    var debugOnSet: ((CGImage?, Bool) -> Void)?
    /// 换完图（新照片、草图换清晰图）之后：加边框的预览跟着换
    var onImageSet: (() -> Void)?

    /// resetToFit 时重置为适应窗口；isNew 标记换了新图（重置旋转角度）。
    /// logicalSize 是原图尺寸，newSrc 可以是它的降采样版本；不传则按 newSrc 本身尺寸。
    /// draft：低清草图，随后会被同一张的清晰图（isNew = false）原位替换
    func set(image newSrc: CGImage?, logicalSize size: CGSize? = nil, resetToFit: Bool, isNew: Bool, draft: Bool = false,
             fadeFrom previousFrame: FadeFrame? = nil, initialViewState: ViewState? = nil,
             manualFadeDuration: TimeInterval? = nil) {
        stopAnimation()
        debugOnSet?(newSrc, isNew)
        showingDraft = draft
        if isNew {
            quarterTurns = 0
            fineDegrees = 0
            crop = nil
            cropAspect = .original
            cropAspectSwapped = false
            removeCropOverlay()
            detailRequested = false
            setInspectMask(nil)
            setAFBoxes([])
        }
        let displayed = newSrc.flatMap { self.displayed(from: $0) }
        if let newSrc {
            logicalSize = size ?? CGSize(width: newSrc.width, height: newSrc.height)
        }
        baseImage = newSrc
        image = displayed
        // 草图换清晰图时草图没有标记，保留上一次的判断，免得棋盘格闪一下
        if isNew || ImageLoader.isTransparent(newSrc) || newSrc == nil {
            imageIsTransparent = ImageLoader.isTransparent(newSrc)
            updateTransparencyGrid()
        }
        // 换图默认直接切换；打开「翻页渐变」或幻灯片放映时淡入淡出
        // nil inherits the setting, zero removes the old layer without scheduling an animation.
        let duration = pendingFadeDuration ?? (Self.fadeTransition ? (manualFadeDuration ?? 0.25) : 0)
        let fade: TimeInterval? = isNew && duration > 0 ? duration : nil
        if isNew { pendingFadeDuration = nil }
        // 草图换清晰图是同一张照片原位替换：翻页渐变还没走完就让它接着走
        let heldPage = previousFrame != nil && fade != nil ? fadeGhost : nil
        if heldPage == nil && (isNew || newSrc == nil) { endFade() }
        let outgoing = fade == nil ? nil : previousFrame ?? fadeFrame()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = ImageLoader.surface(for: displayed) ?? displayed
        setEDR(imageLayer, ImageLoader.isHDR(displayed))
        imageLayer.isHidden = (displayed == nil)
        CATransaction.commit()
        if let fade, let heldPage {
            // On glass the old page has no backing to cover the incoming photo's edges.
            if !heldPage.isOpaque { fadeIn(duration: fade) }
            fadeOut(heldPage, duration: fade)
        } else if let fade, let outgoing {
            crossfade(from: outgoing, duration: fade)
        }
        if isNew || displayed == nil { refreshBackdrop(fade: fade) }
        // 同步对比使用已有视口。其他新图默认适应窗口，预览换原图时保留当前缩放。
        if let initialViewState, displayed != nil {
            lastLayoutSize = bounds.size
            applyViewState(initialViewState)
        } else if resetToFit || isNew || mode == .fit || displayed == nil {
            fit()
        } else {
            apply()
        }
        onImageSet?()
    }

    // MARK: - 磨砂底

    /// 照片没铺满窗口时周围露出来的底：纯黑、磨砂玻璃（透出窗口后面的桌面再模糊，系统材质）、照片色磨砂
    enum BackdropStyle: Int { case black, glass, photo }

    /// 设置 › 通用 › 背景：带透明的图（PNG、GIF 等）透明的地方垫棋盘格，看得出哪里是空的。默认开
    static var showsTransparencyGrid: Bool {
        get { UserDefaults.standard.object(forKey: "transparencyGrid") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "transparencyGrid") }
    }

    /// 8 点一格的浅灰棋盘格，按屏幕点固定大小，放大缩小格子都不变（和 Photoshop 一样）
    private static let checkerColor: CGColor = {
        let cell: CGFloat = 8
        let img = NSImage(size: NSSize(width: cell * 2, height: cell * 2), flipped: false) { r in
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1).setFill(); r.fill()
            NSColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: cell, height: cell).fill()
            NSRect(x: cell, y: cell, width: cell, height: cell).fill()
            return true
        }
        return NSColor(patternImage: img).cgColor
    }()

    /// 缩略图用的小一号棋盘格（4 点一格）：格子小，几十点的缩略图里也看得出是透明
    private static let thumbCheckerColor: CGColor = {
        let cell: CGFloat = 4
        let img = NSImage(size: NSSize(width: cell * 2, height: cell * 2), flipped: false) { r in
            NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1).setFill(); r.fill()
            NSColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: cell, height: cell).fill()
            NSRect(x: cell, y: cell, width: cell, height: cell).fill()
            return true
        }
        return NSColor(patternImage: img).cgColor
    }()

    /// 缩略图垫在下面的底：带透明的图（ImageIO 解出来带 alpha 通道）垫棋盘格，跟大图一样受设置开关管；其余不垫
    static func thumbBackground(for img: CGImage?) -> CGColor? {
        guard showsTransparencyGrid, let img, ImageLoader.hasAlphaChannel(img) else { return nil }
        return thumbCheckerColor
    }

    /// 当前这张是不是带透明（动图的帧单独判断）
    private var imageIsTransparent = false

    private func updateTransparencyGrid() {
        let on = Self.showsTransparencyGrid && imageIsTransparent
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.backgroundColor = on ? Self.checkerColor : nil
        CATransaction.commit()
    }

    /// 测试用：现在是否垫着棋盘格
    var debugTransparencyGrid: Bool { imageLayer.backgroundColor != nil }

    @objc private func settingsDidChange(_ n: Notification) {
        if ViewerSettingsChange.read(n) == .transparencyGrid { updateTransparencyGrid() }
    }

    /// 设置 › 通用 › 背景，默认照片色磨砂
    static var backdropStyle: BackdropStyle {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: "backdropStyle") != nil, let s = BackdropStyle(rawValue: d.integer(forKey: "backdropStyle")) { return s }
            return .photo
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "backdropStyle") }
    }

    private static let backdropQueue = DispatchQueue(label: "flipic.backdrop", qos: .utility)
    /// 在 sRGB（非线性）里算：压暗的系数就是看起来的亮度比例，不会像线性空间那样一压就灰
    private static let ciContext = CIContext(options: [.cacheIntermediates: false,
                                                       .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    /// 换图、旋转、改设置时重做底图。只处理一张几十像素的小图，在后台做，不影响翻页
    func refreshBackdrop(fade: TimeInterval? = nil) {
        backdropGeneration += 1
        let gen = backdropGeneration
        if allowsBackdrop, let fixed = backdropOverride {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.contents = fixed
            backdropOpaque = Self.isOpaqueBackdrop(fixed)
            backdropLayer.isHidden = false
            CATransaction.commit()
            return
        }
        guard allowsBackdrop, !showingVideo, Self.backdropStyle == .photo || monoBackdrop, let src = image else {
            backdropLayer.isHidden = true
            backdropLayer.contents = nil
            backdropOpaque = false
            return
        }
        let mono = monoBackdrop
        Self.backdropQueue.async { [weak self] in
            let blurred = Self.makeBackdrop(src, mono: mono)
            let opaque = blurred.map(Self.isOpaqueBackdrop) ?? false
            DispatchQueue.main.async {
                guard let self, self.backdropGeneration == gen else { return }
                if let fade, fade > 0, !self.backdropLayer.isHidden {
                    let t = CATransition()
                    t.type = .fade
                    t.duration = fade
                    self.backdropLayer.add(t, forKey: "fade")
                }
                CATransaction.begin()
                CATransaction.setDisableActions(fade == nil)
                self.backdropLayer.contents = blurred
                self.backdropOpaque = opaque
                self.backdropLayer.isHidden = blurred == nil
                CATransaction.commit()
            }
        }
    }

    private static func isOpaqueBackdrop(_ image: CGImage) -> Bool {
        guard ImageLoader.hasAlphaChannel(image) else { return true }
        let w = image.width, h = image.height
        guard w > 0, h > 0, w * h <= 65_536,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let base = ctx.data else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for offset in stride(from: 3, to: w * h * 4, by: 4) {
            if bytes[offset] < 255 { return false }
        }
        return true
    }

    /// 缩到 64 像素宽，高斯模糊，保留六成五亮度、略加饱和（和 iPhone 上照片模糊做背景的感觉接近）；
    /// mono 时去掉颜色、压暗到两成
    static func makeBackdrop(_ src: CGImage, mono: Bool = false) -> CGImage? {
        let w = 64, h = max(1, Int((CGFloat(src.height) / CGFloat(max(src.width, 1)) * 64).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = ctx.makeImage() else { return nil }
        let input = CIImage(cgImage: small)
        let out = input.clampedToExtent()
            .applyingGaussianBlur(sigma: 2.6)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: 0, kCIInputSaturationKey: mono ? 0 : 1.1])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: mono ? 0.22 : 0.65, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: mono ? 0.22 : 0.65, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: mono ? 0.22 : 0.65, w: 0),
            ])
            .cropped(to: input.extent)
        return ciContext.createCGImage(out, from: input.extent)
    }

    var debugBackdropVisible: Bool { !backdropLayer.isHidden && backdropLayer.contents != nil }

    // MARK: - 渐变

    /// 旧图单独放一层，按它原来的位置和尺寸淡出，新图按自己的比例淡入。
    /// 不能在同一个图层上换内容做渐变：竖图换横图时旧图会被塞进变宽的框里，人脸被横向拉宽
    private var fadeGhost: CALayer?

    struct FadeFrame {
        fileprivate let contents: Any
        fileprivate let frame: CGRect
        fileprivate let usesEDR: Bool
        fileprivate let backdrop: Any?
        fileprivate let backdropOpaque: Bool
        fileprivate let background: CGColor?
    }

    /// Retains the rendered contents without keeping the photo on the canvas.
    func fadeFrame() -> FadeFrame? {
        guard !imageLayer.isHidden, let contents = imageLayer.contents else { return nil }
        var usesEDR = false
        if #available(macOS 14, *) { usesEDR = imageLayer.wantsExtendedDynamicRangeContent }
        return FadeFrame(contents: contents, frame: imageLayer.frame, usesEDR: usesEDR,
                         backdrop: backdropLayer.isHidden ? nil : backdropLayer.contents, backdropOpaque: backdropOpaque,
                         background: imageLayer.backgroundColor)
    }

    private func outgoingPhoto(_ previous: FadeFrame) -> CALayer {
        let ghost = CALayer()
        ghost.frame = previous.frame
        ghost.contents = previous.contents
        ghost.backgroundColor = previous.background
        ghost.contentsScale = imageLayer.contentsScale
        ghost.magnificationFilter = imageLayer.magnificationFilter
        ghost.minificationFilter = imageLayer.minificationFilter
        setEDR(ghost, previous.usesEDR)
        return ghost
    }

    /// A display-only layer. Zoom, sharing and analysis must never read the last photo as the new one.
    func holdPage(_ previous: FadeFrame) {
        guard let host = imageLayer.superlayer else { return }
        let page = CALayer()
        page.frame = bounds
        page.contents = previous.backdrop
        page.contentsGravity = .resizeAspectFill
        page.masksToBounds = true
        if previous.backdrop == nil && Self.backdropStyle != .glass { page.backgroundColor = NSColor.black.cgColor }
        page.isOpaque = previous.backdrop == nil ? page.backgroundColor != nil : previous.backdropOpaque
        page.addSublayer(outgoingPhoto(previous))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.insertSublayer(page, above: imageLayer)
        CATransaction.commit()
        fadeGhost = page
    }

    private func crossfade(from previous: FadeFrame, duration: TimeInterval) {
        guard let host = imageLayer.superlayer else { return }
        let ghost = outgoingPhoto(previous)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.insertSublayer(ghost, above: imageLayer)
        CATransaction.commit()
        fadeGhost = ghost
        fadeOut(ghost, duration: duration)
        fadeIn(duration: duration)
    }

    private func fadeIn(duration: TimeInterval) {
        let inn = CABasicAnimation(keyPath: "opacity")
        inn.fromValue = 0
        inn.toValue = 1
        inn.duration = duration
        inn.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        imageLayer.add(inn, forKey: "fade")
    }

    private func fadeOut(_ ghost: CALayer, duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ghost.opacity = 0
        let out = CABasicAnimation(keyPath: "opacity")
        out.fromValue = 1
        out.toValue = 0
        out.duration = duration
        out.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ghost.add(out, forKey: "fade")
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak ghost] in
            guard let ghost, self?.fadeGhost === ghost else { return }
            self?.endFade()
        }
    }

    /// HDR 照片要让图层申请高光余量，屏幕才会把亮部推到普通白以上
    private func setEDR(_ layer: CALayer, _ on: Bool) {
        if #available(macOS 14, *) { layer.wantsExtendedDynamicRangeContent = on }
    }

    var inspectedImage: CGImage? { lutPreviewImage ?? image }
    var unfilteredDisplayImage: CGImage? { image }
    var debugImage: CGImage? { unfilteredDisplayImage }

    func installLUTPreviewHUD(showsSavedVersion: Bool = false, onClose: @escaping () -> Void) -> ViewerLUTPreviewHUD {
        let hud = ViewerLUTPreviewHUD(showsSavedVersion: showsSavedVersion, onClose: onClose)
        lutPreviewHUD = hud
        addSubview(hud)
        let center = hud.centerXAnchor.constraint(equalTo: centerXAnchor)
        center.priority = .defaultHigh
        NSLayoutConstraint.activate([
            center,
            hud.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 6),
            hud.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
        ])
        return hud
    }

    private func setLUTPreviewHUDVisible(_ visible: Bool) {
        guard let hud = lutPreviewHUD else { return }
        if !visible, !isHiddenOrHasHiddenAncestor, let window, window.firstResponder === hud.closeButton {
            window.makeFirstResponder(self)
        }
        hud.isHidden = !visible
    }

    func setLUTPreview(_ preview: CGImage?, for source: CGImage, intensity: Double = 1) {
        guard image === source else { return }
        setLUTPreviewHUDVisible(preview != nil && intensity != 0)
        guard preview !== lutPreviewImage else { return }
        lutPreviewImage = preview
        let displayed = preview ?? source
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = ImageLoader.surface(for: displayed) ?? displayed
        setEDR(imageLayer, ImageLoader.isHDR(displayed))
        CATransaction.commit()
        onLUTPreviewChange?()
    }

    /// 未旋转的底图和它是不是草图（胶片滤镜在开关时用它当原图）
    var unrotatedImage: CGImage? { baseImage }
    var isShowingDraft: Bool { showingDraft }
    var debugEDR: Bool {
        if #available(macOS 14, *) { return imageLayer.wantsExtendedDynamicRangeContent }
        return false
    }

    /// 渐变途中又换图（比如幻灯片放映时手动翻页）：直接收掉，不接着淡
    func endFade() {
        imageLayer.removeAnimation(forKey: "fade")
        fadeGhost?.removeFromSuperlayer()
        fadeGhost = nil
    }

    /// 播放动图：ImageIO 在主队列按每帧时长驱动回调，我们只把帧放到当前图层上
    /// （支持 GIF / APNG；缩放、平移、旋转在播放期间全部可用）。
    /// 注意：调用本身可能阻塞直至动画停止，必须放在后台队列，帧回调仍走主队列
    func startAnimatedPlayback(url: URL) {
        let playback = UUID()
        animationID = playback
        var gotFirst = false
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let status = CGAnimateImageAtURLWithBlock(url as CFURL, nil as CFDictionary?) { [weak self] _, frame, stop in
                guard let self, self.animationID == playback else {
                    stop.pointee = true
                    return
                }
                let display = self.quarterTurns != 0
                    ? ImageLoader.rotated(frame, quarterTurns: self.quarterTurns)
                    : frame
                self.image = display
                self.imageLayer.contents = display
                let clear = ImageLoader.hasAlphaChannel(frame)
                if clear != self.imageIsTransparent { self.imageIsTransparent = clear; self.updateTransparencyGrid() }
                if !gotFirst {
                    gotFirst = true
                    self.logicalSize = CGSize(width: frame.width, height: frame.height)
                    if self.mode == .fit { self.fit() } else { self.apply() }
                    self.onFirstFrame?(CGSize(width: frame.width, height: frame.height))
                } else {
                    self.apply()
                }
            }
            if status != noErr {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.animationID == playback else { return }
                    self.stopAnimation()
                }
            }
        }
    }

    var isAnimated: Bool { animationActive }

    func stopAnimation() {
        animationID = nil
    }

    /// 顺时针旋转 turns 个 90°（turns 为负即逆时针），旋转后回到适应窗口
    func rotate(clockwise turns: Int) {
        if animationActive {
            // 播放中的动图：记下角度，下一帧起按新角度渲染
            quarterTurns = ((quarterTurns + turns) % 4 + 4) % 4
            return
        }
        guard baseImage != nil else { return }
        quarterTurns = ((quarterTurns + turns) % 4 + 4) % 4
        // 裁剪框跟着照片一起转，框住的还是同一块画面；固定比例也跟着横竖互换
        crop = crop.map { CropGeometry.turned($0, clockwise: turns) }
        if turns % 2 != 0, cropAspect.swappable, cropAspect != .original { cropAspectSwapped.toggle() }
        if isCropping {
            cropWanted = CropGeometry.turned(cropWanted, clockwise: turns)
            cropNow = CropGeometry.turned(cropNow, clockwise: turns)
        }
        image = baseImage.flatMap { displayed(from: $0) }
        imageLayer.contents = image
        refreshBackdrop()
        fit(animate: !isCropping)
        if isCropping {
            // 切图时「原比例」的整体比例跟着照片方向变
            if let spec = splitSpec {
                cropWanted = CropGeometry.Crop(center: cropWanted.center, size: CGSize(width: spec.overallAspect(image: turnedSize), height: 1))
                cropGrows = true
            }
            refitCrop()
        }
        onRotate?()
    }

    /// 撤掉没保存的旋转、拉直和裁剪，回到原图
    func resetRotation() {
        guard hasPendingRotation, !animationActive, let baseImage else { return }
        removeCropOverlay()
        quarterTurns = 0
        fineDegrees = 0
        crop = nil
        cropAspect = .original
        cropAspectSwapped = false
        image = displayed(from: baseImage)
        imageLayer.contents = image
        refreshBackdrop()
        fit(animate: true)
        onRotate?()
    }

    /// 旋转、拉直、裁剪已经写进文件：现在显示的这张图就是新文件的内容，直接当新的底图，不再重新解码。
    /// 显示的图比新文件小很多（比窗口还不清晰）时不收，返回 false 让调用方重新载入
    func adoptSavedEdit(logicalSize size: CGSize, minPixel: CGFloat) -> Bool {
        guard hasPendingRotation, !isCropping, !animationActive, let shown = image, size.width > 0, size.height > 0,
              CGFloat(max(shown.width, shown.height)) >= minPixel else { return false }
        baseImage = shown
        logicalSize = size
        quarterTurns = 0
        fineDegrees = 0
        crop = nil
        cropAspect = .original
        cropAspectSwapped = false
        detailRequested = false
        showingDraft = false
        return true
    }

    // MARK: - 裁剪与拉直

    var canStraighten: Bool { baseImage != nil && !animationActive }
    var isCropping: Bool { cropOverlay != nil }

    /// 现在的框就是「没手动裁」的默认框（居中、原比例、最大）：保存和显示都走原来的拉直路径
    private var cropIsAutomatic: Bool {
        cropGrows && cropAspect == .original && !cropAspectSwapped && cropWanted.center == .zero
    }

    /// 按现在的框出图时用的裁剪框；nil = 不用手动裁（默认框，或者没拉直而且框住了整张）
    private var cropForOutput: CropGeometry.Crop? {
        if cropIsAutomatic { return nil }
        let q = turnedSize
        if fineDegrees == 0, CropGeometry.pixelRect(cropNow, image: q, degrees: 0) == CGRect(origin: .zero, size: q) { return nil }
        return cropNow
    }

    /// 保存时用：手动裁剪框和它所在的尺寸
    var cropSpec: Straighten.CropSpec? { crop.map { Straighten.CropSpec(crop: $0, space: turnedSize) } }

    /// 进入裁剪与拉直：照片整张缩进窗口（四周留出手柄的位置），上面盖裁剪框。
    /// 之前有没保存的裁剪框和角度就接着调
    func beginCrop(initialAspect: CropGeometry.Aspect? = nil) {
        guard let baseImage, !animationActive, cropOverlay == nil else { return }
        cropEntry = (quarterTurns, fineDegrees, crop, cropAspect, cropAspectSwapped)
        cropSession += 1
        cropTouched = crop != nil
        subjectNorm = nil
        splitSpec = nil
        if let crop {
            cropWanted = crop
            cropGrows = false
        } else {
            cropWanted = CropGeometry.Crop(center: .zero, size: turnedSize)
            cropGrows = true
            // 没有改过的照片：从上次裁剪用的比例开始（原比例、自由还是和以前一样的默认框）
            if fineDegrees == 0 {
                let start = initialAspect.map { (aspect: $0, swapped: false) } ?? CropMemory.start(for: turnedSize)
                if start.aspect != .original {
                    cropAspect = start.aspect
                    cropAspectSwapped = start.swapped
                    if let r = start.aspect.ratio(image: turnedSize, swapped: start.swapped) {
                        cropWanted = CropGeometry.Crop(center: .zero, size: CGSize(width: r, height: 1))
                    }
                }
            }
        }
        let overlay = CropOverlayView()
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.onChange = { [weak self] c in
            guard let self else { return }
            self.cropTween?.invalidate()
            self.cropTween = nil
            self.cropTouched = true
            self.cropWanted = c
            self.cropNow = c
            self.cropGrows = false
            self.onCropChange?()
        }
        overlay.onApply = { [weak self] in self?.onCropApply?() }
        addSubview(overlay)
        cropOverlay = overlay
        image = displayed(from: baseImage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = ImageLoader.surface(for: image) ?? image
        imageLayer.allowsEdgeAntialiasing = true
        CATransaction.commit()
        mode = .fit
        refitCrop()
        initialCrop = cropState
        if !cropTouched { requestSubject() }
    }

    /// 拖滑块或按 ← →：照片在框下面转，框按需要缩小 / 变大，始终留在照片里
    func setStraighten(degrees: Double) {
        guard isCropping else { return }
        fineDegrees = max(-Straighten.maxDegrees, min(Straighten.maxDegrees, degrees))
        cropOverlay?.showsFineGrid = true
        fineGridHide?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.cropOverlay?.showsFineGrid = false }
        fineGridHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
        refitCrop()
    }

    /// 选比例：以现在的框为中心，换成这个比例能放下的最大框。自由比例不动框
    func setCropAspect(_ aspect: CropGeometry.Aspect, swapped: Bool) {
        guard isCropping else { return }
        cropAspect = aspect
        cropAspectSwapped = swapped && aspect.swappable
        splitSpec = nil
        cropOverlay?.split = nil
        if let r = aspect.ratio(image: turnedSize, swapped: cropAspectSwapped) {
            cropWanted = CropGeometry.Crop(center: framePlacement(ratio: r, keeping: cropNow.center, original: aspect == .original), size: CGSize(width: r, height: 1))
            cropGrows = true
        } else {
            cropWanted = cropNow
        }
        refitCrop()
    }

    /// 切图（Pro）：spec 非 nil 进切图模式（框按整体比例放，居中在主体上），nil 回到普通裁剪
    func setSplit(_ spec: CropSplitSpec?) {
        guard isCropping else { return }
        guard let spec else {
            guard splitSpec != nil else { return }
            setCropAspect(cropAspect, swapped: cropAspectSwapped)
            return
        }
        splitSpec = spec
        let r = spec.overallAspect(image: turnedSize)
        cropWanted = CropGeometry.Crop(center: framePlacement(ratio: r, keeping: cropNow.center, original: false), size: CGSize(width: r, height: 1))
        cropGrows = true
        refitCrop()
    }

    /// 现在的框（切图要用）和转好 90° 的照片尺寸
    var currentCrop: CropGeometry.Crop { cropNow }
    var turnedPhotoSize: CGSize { turnedSize }

    // MARK: 主体居中

    /// 转好 90° 的照片里的主体框（归一化）
    private var turnedSubject: CGRect? { subjectNorm.map { CropSubject.turned($0, clockwise: quarterTurns) } }

    /// 新比例的框放在哪（中心）：没手动拖过、主体已知就放在主体上；没拖过但主体还没找到就居中；拖过沿用 keeping（原来的规矩）。
    /// original = 原比例：框就是整张照片，不挪（保持默认框的样子）
    private func framePlacement(ratio: CGFloat, keeping: CGPoint, original: Bool) -> CGPoint {
        guard !cropTouched else { return keeping }
        if original { return .zero }
        return CropSubject.place(ratio: ratio, image: turnedSize, degrees: fineDegrees, subject: turnedSubject).center
    }

    /// 异步找主体：缓存里有马上放；没有就后台算，算完框还没被用户碰过就滑到主体上
    private func requestSubject() {
        guard isCropping, !CropSubject.disabledForTest, let key = cropSubjectKey, let baseImage else { return }
        if let hit = CropSubject.cached(key) {
            subjectNorm = hit
            recenterOnSubject(animated: false)
            return
        }
        let session = cropSession
        CropSubject.find(key: key, image: baseImage) { [weak self] rect in
            guard let self, self.isCropping, self.cropSession == session else { return }
            self.subjectNorm = rect
            self.recenterOnSubject(animated: true)
        }
    }

    private func recenterOnSubject(animated: Bool) {
        guard isCropping, !cropTouched, subjectNorm != nil else { return }
        let automatic = !hasCropChanges
        let ratio: CGFloat
        if let spec = splitSpec {
            ratio = spec.overallAspect(image: turnedSize)
        } else if cropAspect != .original, let r = cropAspect.ratio(image: turnedSize, swapped: cropAspectSwapped) {
            ratio = r
        } else { return }
        cropWanted = CropGeometry.Crop(center: framePlacement(ratio: ratio, keeping: cropNow.center, original: false), size: CGSize(width: ratio, height: 1))
        cropGrows = true
        refitCrop(animated: animated)
        if automatic { initialCrop = cropState }
    }

    /// 结束裁剪与拉直：apply = false 回到进来之前的样子。之后显示裁好的图，和拉直一样算「改了还没保存」
    func endCrop(apply: Bool) {
        guard isCropping else { return }
        if apply {
            CropMemory.remember(aspect: cropAspect, swapped: cropAspectSwapped, photo: turnedSize)
            crop = cropForOutput
            if crop == nil, cropIsAutomatic || fineDegrees == 0 {
                cropAspect = .original
                cropAspectSwapped = false
            }
        } else if let e = cropEntry {
            quarterTurns = e.turns
            fineDegrees = e.degrees
            crop = e.crop
            cropAspect = e.aspect
            cropAspectSwapped = e.swapped
        }
        removeCropOverlay()
        guard let baseImage else { return }
        image = displayed(from: baseImage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = ImageLoader.surface(for: image) ?? image
        CATransaction.commit()
        refreshBackdrop()
        fit()
        onRotate?()
    }

    private func removeCropOverlay() {
        guard let overlay = cropOverlay else { return }
        cropTween?.invalidate()
        cropTween = nil
        splitSpec = nil
        cropSubjectKey = nil
        subjectNorm = nil
        fineGridHide?.cancel()
        fineGridHide = nil
        overlay.removeFromSuperview()
        cropOverlay = nil
        cropEntry = nil
        initialCrop = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.setAffineTransform(.identity)
        imageLayer.allowsEdgeAntialiasing = false
        CATransaction.commit()
    }

    /// 角度、比例或照片方向变了：从用户想要的框重新放进照片，再重画
    private func refitCrop(animated: Bool = false) {
        guard isCropping else { return }
        cropTween?.invalidate()
        cropTween = nil
        let target = CropGeometry.fitted(cropWanted, image: turnedSize, degrees: fineDegrees, grow: cropGrows)
        guard animated, target != cropNow, cropNow.size.width > 0 else {
            cropNow = target
            layoutCrop()
            onCropChange?()
            return
        }
        // 框滑到新位置：0.25 秒，慢出
        let from = cropNow, began = CACurrentMediaTime(), duration = 0.25
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self, self.isCropping else { t.invalidate(); return }
            let p = min(1, (CACurrentMediaTime() - began) / duration)
            let e = CGFloat(1 - pow(1 - p, 3))
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
            self.cropNow = p >= 1 ? target : CropGeometry.Crop(center: CGPoint(x: mix(from.center.x, target.center.x), y: mix(from.center.y, target.center.y)),
                                                                size: CGSize(width: mix(from.size.width, target.size.width), height: mix(from.size.height, target.size.height)))
            self.layoutCrop()
            self.onCropChange?()
            if p >= 1 { t.invalidate(); self.cropTween = nil }
        }
        RunLoop.main.add(timer, forMode: .common)
        cropTween = timer
    }

    /// 裁剪时的布局：转过的整张照片（连四个角）缩进窗口，四周留边给手柄，底部让开裁剪条。
    /// 这个模式下不缩放、不平移
    private func layoutCrop() {
        guard let overlay = cropOverlay, image != nil else { return }
        let q = turnedSize
        guard q.width > 0, q.height > 0 else { return }
        let t = abs(fineDegrees) * .pi / 180
        let c = CGFloat(cos(t)), s = CGFloat(sin(t))
        let margin: CGFloat = 30
        let avail = CGRect(x: margin, y: margin, width: max(40, bounds.width - 2 * margin),
                           height: max(40, bounds.height - 2 * margin - cropBottomInset))
        scale = min(avail.width / (q.width * c + q.height * s), avail.height / (q.width * s + q.height * c), 4)
        let center = CGPoint(x: avail.midX.rounded(), y: avail.midY.rounded())
        origin = CGPoint(x: center.x - q.width * scale / 2, y: center.y - q.height * scale / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.setAffineTransform(.identity)
        imageLayer.frame = CGRect(origin: origin, size: CGSize(width: q.width * scale, height: q.height * scale))
        // 视图是翻转坐标（y 朝下），正角度就是顺时针
        imageLayer.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(fineDegrees * .pi / 180)))
        CATransaction.commit()
        overlay.imageSize = q
        overlay.degrees = fineDegrees
        overlay.scale = scale
        overlay.imageCenter = center
        overlay.lockedAspect = splitSpec.map { $0.overallAspect(image: q) } ?? cropAspect.ratio(image: q, swapped: cropAspectSwapped)
        overlay.split = splitSpec.map { ($0.cols, $0.rows) }
        if !overlay.isDragging { overlay.crop = cropNow }
        overlay.refresh()
        onImageFrameChange?()
        onZoomChange?(scale)
    }

    /// 测试用
    var debugCropOverlay: CropOverlayView? { cropOverlay }
    var debugCropNow: CropGeometry.Crop { cropNow }
    var debugTurnedSize: CGSize { turnedSize }
    var debugImageTransform: CGAffineTransform { imageLayer.affineTransform() }

    // MARK: - 缩放

    private var fitScale: CGFloat {
        let c = contentSize
        guard image != nil, c.width > 0, c.height > 0, bounds.width > 1 else { return 1 }
        let sx = bounds.width / c.width, sy = bounds.height / c.height
        guard fillsNow else { return min(sx, sy) }
        // 铺满按照片的长边：横图让宽度铺满（太高的话上下裁一点），竖图让高度铺满（两边留边，不裁）。
        // 以前按「盖满整个窗口」算，竖图在横屏上被裁掉一大半（用户反馈「按短边铺满了」）
        return c.width >= c.height ? sx : sy
    }

    /// 设置里的「照片铺满」：0 不铺满（默认），1 只在全屏时铺满，2 始终铺满。铺满时按长边放大，比例不同时裁掉多出的边。
    /// 老版本存的是开关 fitFills，开着的当作「始终」
    static var fillMode: Int {
        get {
            let d = UserDefaults.standard
            if let v = d.object(forKey: "fitFillMode") as? Int { return min(max(v, 0), 2) }
            return d.bool(forKey: "fitFills") ? 2 : 0
        }
        set { UserDefaults.standard.set(newValue, forKey: "fitFillMode") }
    }
    /// 自测和旧代码用：true = 始终铺满，false = 不铺满
    static var fitFills: Bool {
        get { fillMode == 2 }
        set { fillMode = newValue ? 2 : 0 }
    }
    /// 只有看图主窗口跟着「铺满」走；对比格子、工作台、前后对比照旧整张放下
    var allowsFill = false
    /// 现在适应窗口是不是铺满：裁剪、拉直时照旧整张放下，四个角都看得到
    var fillsNow: Bool {
        guard allowsFill, !isCropping else { return false }
        switch Self.fillMode {
        case 2: return true
        case 1: return window?.styleMask.contains(.fullScreen) == true
        default: return false
        }
    }

    func fit(animate: Bool = false) {
        if isCropping { mode = .fit; layoutCrop(); return }
        mode = .fit
        scale = min(fitScale, 4)
        centerOrigin()
        apply(animated: animate)
    }

    private func centerOrigin() {
        let c = contentSize
        guard image != nil, c.width > 0 else { return }
        origin = CGPoint(x: (bounds.width - c.width * scale) / 2,
                         y: (bounds.height - c.height * scale) / 2)
    }

    func actualSize() {
        guard image != nil else { return }
        zoom(to: 1, anchor: CGPoint(x: bounds.midX, y: bounds.midY), animated: true)
    }

    func zoomIn() {
        guard image != nil else { return }
        zoom(to: scale * 1.3, anchor: CGPoint(x: bounds.midX, y: bounds.midY), animated: true)
    }

    func zoomOut() {
        guard image != nil else { return }
        zoom(to: scale / 1.3, anchor: CGPoint(x: bounds.midX, y: bounds.midY), animated: true)
    }

    /// 翻页时新旧两张图淡入淡出，默认关
    static var fadeTransition: Bool {
        get { UserDefaults.standard.bool(forKey: "fadeTransition") }
        set { UserDefaults.standard.set(newValue, forKey: "fadeTransition") }
    }

    /// 下一次换图用的渐变时长（幻灯片自己设，和手动翻页的渐变开关分开）；用一次就清掉
    var pendingFadeDuration: TimeInterval?
    var debugFadeDuration: CFTimeInterval { fadeGhost?.animation(forKey: "fade")?.duration ?? 0 }
    /// 渐变时旧图那一层的尺寸（测试用：应保持旧图自己的比例）
    var debugGhostFrame: CGRect? { fadeGhost?.sublayers?.first?.frame ?? fadeGhost?.frame }
    var debugImageFrame: CGRect { imageLayer.frame }
    /// 照片在视图里的位置（翻转坐标，左上原点）
    var imageFrame: CGRect { imageLayer.frame }
    #if DEBUG
    var debugInspectMaskBytes: Data? {
        guard let contents = inspectLayer.contents else { return nil }
        return (contents as! CGImage).dataProvider?.data as Data?
    }
    #endif
    var debugInspectHasMask: Bool { !inspectLayer.isHidden && inspectLayer.contents != nil }
    var debugAFVisible: Bool { !afLayer.isHidden && !afBoxes.isEmpty }
    var debugAFBounds: CGRect { afLayer.path?.boundingBoxOfPath ?? .zero }

    /// 设过曝/死黑与焦点峰值遮罩（nil = 隐藏）
    func setInspectMask(_ mask: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inspectLayer.contents = mask
        inspectLayer.isHidden = (mask == nil)
        inspectLayer.frame = imageLayer.bounds
        CATransaction.commit()
    }

    /// 设相机对焦框（归一化左上原点坐标，空数组 = 隐藏）
    func setAFBoxes(_ boxes: [CGRect]) {
        afBoxes = boxes
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncInspectOverlays()
        CATransaction.commit()
    }

    private func syncInspectOverlays() {
        let b = imageLayer.bounds
        inspectLayer.frame = b
        // 视频画面和照片框严格一样大：不靠图层的 autoresizing（每次按差值加减，几次缩放、贴边、收放缩略图栏以后差出一两个像素，封面从边上露出来）
        overlayLayer?.frame = b
        afShadowLayer.frame = b
        afLayer.frame = b
        guard !afBoxes.isEmpty, b.width > 8, b.height > 8 else {
            afShadowLayer.isHidden = true
            afLayer.isHidden = true
            return
        }
        let path = CGMutablePath()
        for raw in afBoxes {
            let r = AFPointReader.rotated(raw, quarterTurns: quarterTurns)
            // ZoomableImageView isFlipped = true，sublayer 继承翻转坐标（y 朝下，左上原点），直接映射并居中
            let bw = max(18, r.width * b.width), bh = max(18, r.height * b.height)
            let cx = r.midX * b.width, cy = r.midY * b.height
            let box = CGRect(x: cx - bw / 2, y: cy - bh / 2, width: bw, height: bh)
            let arm = max(6, min(box.width, box.height) * 0.28)
            let corners: [(CGPoint, CGPoint, CGPoint)] = [
                (CGPoint(x: box.minX, y: box.minY + arm), CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.minX + arm, y: box.minY)),
                (CGPoint(x: box.maxX - arm, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.minY + arm)),
                (CGPoint(x: box.maxX, y: box.maxY - arm), CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.maxX - arm, y: box.maxY)),
                (CGPoint(x: box.minX + arm, y: box.maxY), CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY - arm)),
            ]
            for (p1, p2, p3) in corners {
                path.move(to: p1); path.addLine(to: p2); path.addLine(to: p3)
            }
            let cross: CGFloat = 4
            path.move(to: CGPoint(x: box.midX - cross, y: box.midY)); path.addLine(to: CGPoint(x: box.midX + cross, y: box.midY))
            path.move(to: CGPoint(x: box.midX, y: box.midY - cross)); path.addLine(to: CGPoint(x: box.midX, y: box.midY + cross))
        }
        afShadowLayer.path = path
        afLayer.path = path
        afShadowLayer.isHidden = false
        afLayer.isHidden = false
    }
    var debugGhostPresentation: Float { fadeGhost?.presentation()?.opacity ?? -1 }
    var debugImagePresentationOpacity: Float { imageLayer.presentation()?.opacity ?? imageLayer.opacity }

    /// 适应窗口 ⇄ 100%，以 point 为中心放大；小图本来就不到窗口大小时放大到 200%
    /// 翻到头时照片朝按键方向挪一点再弹回来（只动照片，背景不动）
    func bounce(direction: Int) {
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, CGFloat(-direction) * 26, 0]
        a.keyTimes = [0, 0.35, 1]
        a.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        a.duration = 0.28
        a.isAdditive = true
        imageLayer.add(a, forKey: "endBounce")
    }

    /// 当前显示的图（已应用旋转），给人脸检测这类需要读画面的功能用
    var currentImage: CGImage? { image }

    /// 以照片上的某一点（归一化，左上原点）为中心放大到 100%（照片本身比窗口小时放到 200%）
    func zoomActual(centeredOn p: CGPoint, animated: Bool = true, minimumScale: CGFloat = 0) {
        guard image != nil, contentSize.width > 0, !isCropping else { return }
        let c = contentSize
        mode = .free
        scale = min(maxScale, max(minimumScale, fitScale >= 0.999 ? 2 : 1))
        origin = CGPoint(x: bounds.midX - p.x * c.width * scale, y: bounds.midY - p.y * c.height * scale)
        apply(animated: animated)
    }

    func toggleFitActual(at point: CGPoint?) {
        guard image != nil, !isCropping else { return }
        if mode == .fit {
            let target: CGFloat = fitScale >= 0.999 ? 2 : 1
            zoom(to: target, anchor: point ?? CGPoint(x: bounds.midX, y: bounds.midY), animated: true)
        } else {
            fit(animate: true)
        }
    }

    /// 鼠标在图片区域里就返回它的位置，否则 nil（按窗口中心）
    private var mouseInView: CGPoint? {
        guard let window else { return nil }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) ? p : nil
    }

    private var maxScale: CGFloat { 12 }
    private var minScale: CGFloat { min(fitScale, 1) / 8 }

    private func zoom(to target: CGFloat, anchor p: CGPoint, animated: Bool = false, clamping: Bool = true) {
        guard allowsZoom, image != nil, contentSize.width > 0, !isCropping else { return }
        // 捏合过程中放开钳制（回弹手感），其余路径钳制在 [适应窗口/8, 12倍]
        let s = clamping ? min(max(target, minScale), maxScale) : target
        let imgPoint = CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale)
        mode = .free
        scale = s
        origin = CGPoint(x: p.x - imgPoint.x * s, y: p.y - imgPoint.y * s)
        apply(animated: animated)
    }

    private func apply(animated: Bool = false) {
        if isCropping { layoutCrop(); return }
        let c = contentSize
        guard let image, c.width > 0 else { return }
        let w = c.width * scale
        let h = c.height * scale
        // 拖到照片边缘就停：比窗口大的方向不留黑边，比窗口小的方向居中；捏合过程中放开，松手后再归位
        if mode != .fit && !isPinching {
            origin.x = w <= bounds.width ? (bounds.width - w) / 2 : min(0, max(bounds.width - w, origin.x))
            origin.y = h <= bounds.height ? (bounds.height - h) / 2 : min(0, max(bounds.height - h, origin.y))
        }
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.22)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        imageLayer.frame = CGRect(origin: origin, size: CGSize(width: w, height: h))
        syncInspectOverlays()
        CATransaction.commit()
        onImageFrameChange?()
        onZoomChange?(scale)
        if !applyingViewState { onViewChange?(viewState, animated) }

        // 图层图片的像素少于屏幕实际要显示的像素、且原图还有更多细节时，请求全分辨率
        if !detailRequested, !animationActive, !showingDraft, CGFloat(image.width) < c.width - 1 {
            let devicePixels = w * (window?.backingScaleFactor ?? 2)
            if CGFloat(image.width) < devicePixels * 0.95 {
                detailRequested = true
                onNeedsDetail?()
            }
        }
    }

    /// 上次布局时的尺寸：放大状态下窗口或格子变大变小，保持画面中心看的还是同一处
    private var lastLayoutSize: CGSize = .zero

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
        if isCropping { lastLayoutSize = bounds.size; layoutCrop(); return }
        if mode == .fit {
            scale = min(fitScale, 4)
            centerOrigin()
        } else if lastLayoutSize.width > 0 {
            origin.x += (bounds.width - lastLayoutSize.width) / 2
            origin.y += (bounds.height - lastLayoutSize.height) / 2
        }
        lastLayoutSize = bounds.size
        apply()
    }

    // MARK: - 手势

    private var gestureAnchor = CGPoint.zero
    private var isPinching = false
    private var pinchEndTime = Date.distantPast
    private var dragStartOrigin: CGPoint?
    private var dragStartPoint: CGPoint?
    /// 照片适应窗口时按住拖动是移动窗口（不用非得拖顶栏）；放大后才是平移照片。全屏时窗口不能动，照旧平移
    private var windowDragStart: (frame: CGPoint, mouse: CGPoint)?
    /// 测试用：合成的鼠标事件没法让系统拖窗口，测试时还是自己挪
    static var debugManualWindowDrag = false
    /// 适应窗口时拖动照片是否移动窗口；嵌在别的窗口里（工作台）时关掉，适应窗口时拖动什么都不动，放大后照旧平移
    var dragsWindowWhenFit = true
    /// Embedded comparisons permit a fitted window drag only beneath their floating title row.
    weak var windowDragHandle: NSView?

    /// 触控板捏合：magnification 是相对上一事件的增量，(1 + delta) 乘当前缩放即严格跟手
    override func magnify(with event: NSEvent) {
        if galleryInputEnded {
            guard event.phase.isEmpty || event.phase.contains(.began) else { return }
            galleryInputEnded = false
        }
        wheelPaging.interrupt()
        if isCropping { return }
        let phase = event.phase
        if phase == .ended || phase == .cancelled {
            isPinching = false
            pinchEndTime = Date()
            // 松手回弹：把超出限位的缩放平滑拉回
            if scale < minScale {
                zoom(to: minScale, anchor: gestureAnchor, animated: true)
            } else if scale > maxScale {
                zoom(to: maxScale, anchor: gestureAnchor, animated: true)
            } else {
                apply(animated: true)   // 捏合时拖出边缘的部分平滑归位
            }
            return
        }
        if !isPinching {
            isPinching = true
            gestureAnchor = convert(event.locationInWindow, from: nil)
        }
        guard event.magnification != 0 else { return }
        zoom(to: scale * (1 + event.magnification), anchor: gestureAnchor, clamping: false)
    }

    /// 触控板双击轻拍
    override func smartMagnify(with event: NSEvent) {
        toggleFitActual(at: convert(event.locationInWindow, from: nil))
    }

    /// 触控板双指上下滚动是否翻页（默认缩放）
    static var wheelNavigates: Bool {
        get { UserDefaults.standard.bool(forKey: "wheelNavigates") }
        set { UserDefaults.standard.set(newValue, forKey: "wheelNavigates") }
    }
    static var mouseWheelZooms: Bool {
        get { UserDefaults.standard.bool(forKey: "mouseWheelZooms") }
        set { UserDefaults.standard.set(newValue, forKey: "mouseWheelZooms") }
    }
    /// 滚轮缩放方向反转（用 Mos 之类工具改过滚轮方向的用户需要）
    static var wheelZoomInverted: Bool {
        get { UserDefaults.standard.bool(forKey: "wheelZoomInverted") }
        set { UserDefaults.standard.set(newValue, forKey: "wheelZoomInverted") }
    }
    /// 滚轮 / 触控板翻页方向反转：默认手指往下 = 下一张；反转后像刷手机，照片跟着手指走，往下滑回到上一张
    static var wheelNavInverted: Bool {
        get { UserDefaults.standard.bool(forKey: "wheelNavInverted") }
        set { UserDefaults.standard.set(newValue, forKey: "wheelNavInverted") }
    }
    /// 鼠标横向滚轮（如罗技 MX Master 拇指轮）：true = 切换上一张 / 下一张（默认），false = 左右移动图片
    static var hWheelNavigates: Bool {
        get { UserDefaults.standard.object(forKey: "hWheelNavigates") == nil ? true : UserDefaults.standard.bool(forKey: "hWheelNavigates") }
        set { UserDefaults.standard.set(newValue, forKey: "hWheelNavigates") }
    }
    private var wheelAccum: CGFloat = 0
    private var wheelFlippedInGesture = false
    /// A free-spinning wheel can keep sending ordinary ticks after another device takes over.
    /// Only suppress the interrupted direction, until the ticks stop or the user reverses.
    private struct WheelPaging {
        private var lastTick = -TimeInterval.infinity
        private var lastPage = -TimeInterval.infinity
        private var direction = 0
        private var interrupted = false

        mutating func interrupt() { interrupted = true }

        mutating func accepts(_ delta: Int, at time: TimeInterval) -> Bool {
            guard time >= lastTick else { return false }
            let reversed = direction != delta
            if reversed || time - lastTick >= 0.18 { interrupted = false }
            lastTick = time
            guard !interrupted, reversed || time - lastPage >= 0.06 else { return false }
            direction = delta
            lastPage = time
            return true
        }
    }
    private var wheelPaging = WheelPaging()
    #if DEBUG
    var debugWheelUptime: TimeInterval?
    #endif
    private var wheelUptime: TimeInterval {
        #if DEBUG
        if let debugWheelUptime { return debugWheelUptime }
        #endif
        return ProcessInfo.processInfo.systemUptime
    }

    override func scrollWheel(with event: NSEvent) {
        if galleryInputEnded {
            if !event.momentumPhase.isEmpty || event.phase.contains(.ended) { return }
            galleryInputEnded = false
        }
        if event.isBackloggedWheelTick(at: wheelUptime) { return }
        if event.hasPreciseScrollingDeltas && event.phase.contains(.began) { wheelPaging.interrupt() }
        onActivity?()
        // 裁剪时不缩放、不平移、不翻页
        if isCropping { return }
        // 捏合进行中忽略夹带的滚动事件；捏合刚结束的短暂惯性也忽略，避免跳变
        if isPinching { return }
        if !event.momentumPhase.isEmpty, Date().timeIntervalSince(pinchEndTime) < 0.35 { return }
        let cmd = event.modifierFlags.contains(.command)
        let gesture = event.hasPreciseScrollingDeltas && (!event.phase.isEmpty || !event.momentumPhase.isEmpty)
        if !gesture, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            if cmd != Self.mouseWheelZooms { zoomByWheel(event) } else { flipByWheel(event, gesture: false) }
            return
        }
        if gesture, !cmd, handleHorizontalSwipe(event) { return }
        // 鼠标横向滚轮（非触控板）：翻页或平移，不走下面按纵向滚动处理的逻辑
        if !cmd, !gesture, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            if Self.hWheelNavigates {
                flipByHorizontalWheel(event)
            } else if mode != .fit {
                panByWheel(event)
            }
            return
        }
        if Self.wheelNavigates {
            if cmd {
                zoomByWheel(event)
            } else if mode == .fit {
                flipByWheel(event, gesture: gesture)
            } else {
                panByWheel(event)   // 放大后滚动用来看图片别处，回到适应窗口再翻页
            }
            return
        }
        // 双指上下滚动默认缩放，按住 ⌘ 则平移
        if cmd { panByWheel(event) } else { zoomByWheel(event) }
    }

    // MARK: - 触控板左右滑翻页

    /// 一次手势只认一个方向：开头几个点的位移看是横向还是纵向，横向就整次手势都当翻页
    private enum SwipeAxis { case undecided, horizontal, vertical }
    private var swipeAxis = SwipeAxis.vertical
    private var swipeStart = CGSize.zero
    /// 方向还没定时内容往哪边走（scrollingDeltaX 累计，和平移同号）
    private var swipeStartDX: CGFloat = 0
    private var swipeAccum: CGFloat = 0
    private var swipeFlipped = false

    /// 放大着的照片还能不能往这边拖：contentDX 是内容要移动的方向（和平移同号）。
    /// 只剩不到 24 点也算拖到头了：稍微放大一点时左右只多出一小条，不用先拖一下才能翻
    private func canPanHorizontally(_ contentDX: CGFloat) -> Bool {
        let w = contentSize.width * scale
        guard w > bounds.width + 0.5 else { return false }
        let room = contentDX < 0 ? origin.x - (bounds.width - w) : -origin.x
        return room >= 24
    }

    /// 触控板双指左右滑一次翻一张：往左滑下一张、往右滑上一张（跟着手指走）。
    /// 滚动设成缩放（默认）时，横向滑动放大后也没别的用处，照样翻页；
    /// 滚动设成翻页时放大后横向滑动是平移，已经拖到这一边的边上（或左右没超出窗口）再滑一次才翻页，
    /// 只看手势开头，拖着拖着到边不会顺势翻走。鼠标滚轮没有横向，不受影响。处理了就返回 true
    private func handleHorizontalSwipe(_ event: NSEvent) -> Bool {
        guard event.hasPreciseScrollingDeltas else { return false }
        if event.phase == .began {
            swipeAxis = .undecided
            swipeStart = .zero
            swipeStartDX = 0
            swipeAccum = 0
            swipeFlipped = false
        }
        // 手指离开后的惯性：横向手势的惯性整段吞掉，避免顺带缩放或平移
        if !event.momentumPhase.isEmpty { return swipeAxis == .horizontal }
        switch swipeAxis {
        case .vertical:
            return false
        case .undecided:
            swipeStart.width += abs(event.scrollingDeltaX)
            swipeStart.height += abs(event.scrollingDeltaY)
            swipeStartDX += event.scrollingDeltaX
            // 还没看出方向：「开始」事件照常往下传（上下翻页靠它重置计数），之后的先不动；
            // 放大后滚动是平移的，照常平移，到了边上平移本来就不动
            let pans = mode != .fit && Self.wheelNavigates
            guard max(swipeStart.width, swipeStart.height) >= 6 else { return pans ? false : event.phase != .began }
            swipeAxis = swipeStart.width > swipeStart.height * 1.5 ? .horizontal : .vertical
            if swipeAxis == .horizontal, pans, canPanHorizontally(swipeStartDX) { swipeAxis = .vertical }
            if swipeAxis == .vertical { return false }
            fallthrough
        case .horizontal:
            // 换算成手指方向：自然滚动时 delta 跟着内容走，反过来就是手指方向
            var dx = event.scrollingDeltaX
            if event.isDirectionInvertedFromDevice { dx = -dx }
            guard !swipeFlipped else { return true }
            swipeAccum += dx
            if abs(swipeAccum) >= 40 {
                swipeFlipped = true
                onNavigate?(swipeAccum > 0 ? 1 : -1)
            }
            return true
        }
    }

    /// 和系统滚动视图同向（跟「预览」一样）：开着自然滚动时照片跟着手指走，关掉时反过来；
    /// scrollingDeltaY 为正是内容往下移，视图是翻转坐标，origin.y 加上它就是往下
    private func panByWheel(_ event: NSEvent) {
        let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
        origin.x += event.scrollingDeltaX * k
        origin.y += event.scrollingDeltaY * k
        mode = .free
        apply()
    }

    private func zoomByWheel(_ event: NSEvent) {
        if event.momentumPhase.isEmpty {
            gestureAnchor = convert(event.locationInWindow, from: nil)
        }
        var dy = event.scrollingDeltaY
        guard dy != 0 else { return }
        if Self.wheelZoomInverted { dy = -dy }
        let step: Double = event.hasPreciseScrollingDeltas ? 1.004 : 1.25
        let factor = CGFloat(pow(step, -Double(dy)))
        zoom(to: scale * factor, anchor: gestureAnchor)
    }

    /// 滚轮往下（手指方向，不受「自然滚动」设置影响）= 下一张；触控板一次滑动只翻一张
    private func flipByWheel(_ event: NSEvent, gesture: Bool) {
        if !event.momentumPhase.isEmpty { return }          // 惯性滚动不翻页
        if event.phase == .began { wheelAccum = 0; wheelFlippedInGesture = false }
        var dy = event.scrollingDeltaY
        if event.isDirectionInvertedFromDevice { dy = -dy }
        if Self.wheelNavInverted { dy = -dy }
        guard dy != 0 else { return }
        if gesture {
            // 触控板 / 妙控鼠标：同一次滑动累计够距离翻一张，手指抬起前不再翻
            guard !wheelFlippedInGesture else { return }
            wheelAccum += dy
            guard abs(wheelAccum) >= 30 else { return }
            dy = wheelAccum
            wheelFlippedInGesture = true
            onNavigate?(dy < 0 ? 1 : -1)
        } else {
            pageByMouseWheel(dy, event)
        }
    }

    /// 鼠标横向滚轮一格一张，限速同纵向滚轮；往左滚（deltaX 为负）= 下一张
    private func flipByHorizontalWheel(_ event: NSEvent) {
        var dx = event.scrollingDeltaX
        if event.isDirectionInvertedFromDevice { dx = -dx }
        if Self.wheelNavInverted { dx = -dx }
        pageByMouseWheel(dx, event)
    }

    private func pageByMouseWheel(_ distance: CGFloat, _ event: NSEvent) {
        guard distance != 0, event.momentumPhase.isEmpty else { return }
        let delta = distance < 0 ? 1 : -1
        let time = event.timestamp > 0 ? event.timestamp : wheelUptime
        guard wheelPaging.accepts(delta, at: time) else { return }
        (onMouseWheelNavigate ?? onNavigate)?(delta)
    }

    /// 鼠标侧键：后退（3）= 上一张，前进（4）= 下一张
    override func otherMouseDown(with event: NSEvent) {
        wheelPaging.interrupt()
        onActivity?()
        guard !isCropping else { super.otherMouseDown(with: event); return }
        switch event.buttonNumber {
        case 3: onNavigate?(-1)
        case 4: onNavigate?(1)
        default: super.otherMouseDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        wheelPaging.interrupt()
        onMouseDown?()
        mouseMovedSinceDown = false
        if event.clickCount >= 2 { pendingSingleClick?.cancel(); pendingSingleClick = nil }
        dragStartOrigin = origin
        dragStartPoint = convert(event.locationInWindow, from: nil)
        let inHandle = windowDragHandle.map { !$0.isHiddenOrHasHiddenAncestor && $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) } ?? false
        if dragsWindowWhenFit || inHandle, mode == .fit, let w = window, !w.styleMask.contains(.fullScreen) {
            windowDragStart = (w.frame.origin, w.convertPoint(toScreen: event.locationInWindow))
        } else {
            windowDragStart = nil
            if !dragsWindowWhenFit, mode == .fit { dragStartOrigin = nil }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let start = windowDragStart, let w = window {
            let m = w.convertPoint(toScreen: event.locationInWindow)
            if hypot(m.x - start.mouse.x, m.y - start.mouse.y) > 3 { mouseMovedSinceDown = true }
            guard mouseMovedSinceDown else { return }
            // 动过 3 点以后交给系统拖窗口，和拖标题栏一样顺，也能拖到屏幕边上分屏。
            // 原来每次自己 setFrameOrigin：事件里的窗口内坐标按事件发生时的窗口位置算，窗口已经挪过了再换算到屏幕会来回偏，窗口跟着抖
            if Self.debugManualWindowDrag {
                w.setFrameOrigin(CGPoint(x: start.frame.x + m.x - start.mouse.x, y: start.frame.y + m.y - start.mouse.y))
                return
            }
            windowDragStart = nil
            dragStartOrigin = nil
            w.performDrag(with: event)
            return
        }
        guard let o = dragStartOrigin, let s = dragStartPoint else { return }
        let p = convert(event.locationInWindow, from: nil)
        if hypot(p.x - s.x, p.y - s.y) > 3 { mouseMovedSinceDown = true }
        origin = CGPoint(x: o.x + (p.x - s.x), y: o.y + (p.y - s.y))
        mode = .free
        onActivity?()
        apply()
    }

    override func mouseUp(with event: NSEvent) {
        windowDragStart = nil
        dragStartOrigin = nil
        dragStartPoint = nil
        pendingSingleClick?.cancel()
        pendingSingleClick = nil
        if event.clickCount == 1, !mouseMovedSinceDown, onSingleClick != nil {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingSingleClick = nil
                self?.onSingleClick?()
            }
            pendingSingleClick = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
    }

    /// 双击处是不是留给别的用途（实况文本里双击文字是选中词），是就不缩放
    var ignoresDoubleClick: ((CGPoint) -> Bool)?

    @objc private func doubleClicked(_ recognizer: NSClickGestureRecognizer) {
        let p = recognizer.location(in: self)
        if isCropping || ignoresDoubleClick?(p) == true { return }
        toggleFitActual(at: p)
    }

    // MARK: - 并排对比同步

    /// 缩放用「相对适应窗口的倍数」，位置用照片上归一化的中心点，分辨率不同的连拍也能对到同一处
    struct ViewState: Equatable {
        var fit: Bool
        var zoom: CGFloat
        var center: CGPoint
    }

    /// A viewport for the same image, whose fit scale may change as the canvas resizes.
    struct ImageViewport {
        let viewState: ViewState
        fileprivate let pixelScale: CGFloat
    }

    var imageViewport: ImageViewport { ImageViewport(viewState: viewState, pixelScale: scale) }

    private var applyingViewState = false
    var viewStateUsesEffectiveFitScale = false

    private var viewStateFitScale: CGFloat {
        viewStateUsesEffectiveFitScale ? min(fitScale, 4) : fitScale
    }

    var viewStateZoomRange: ClosedRange<CGFloat> {
        let referenceScale = viewStateFitScale
        return (minScale / referenceScale)...(maxScale / referenceScale)
    }

    func viewStateCenterInsets(at zoom: CGFloat) -> CGPoint {
        let size = contentSize
        let scale = viewStateFitScale * zoom
        return CGPoint(x: size.width > 0 ? min(0.5, bounds.width / (2 * size.width * scale)) : 0.5,
                       y: size.height > 0 ? min(0.5, bounds.height / (2 * size.height * scale)) : 0.5)
    }

    var viewState: ViewState {
        let c = contentSize
        guard image != nil, c.width > 0, scale > 0 else { return ViewState(fit: true, zoom: 1, center: CGPoint(x: 0.5, y: 0.5)) }
        return ViewState(fit: mode == .fit, zoom: scale / viewStateFitScale,
                         center: CGPoint(x: (bounds.midX - origin.x) / (c.width * scale),
                                         y: (bounds.midY - origin.y) / (c.height * scale)))
    }

    /// 测试用：模拟拖动
    func debugPan(dx: CGFloat, dy: CGFloat) {
        origin.x += dx
        origin.y += dy
        mode = .free
        apply()
    }

    /// 照搬别的格子的缩放和位置，不再回传
    func applyViewState(_ s: ViewState, animated: Bool = false) {
        applyViewState(s, pixelScale: nil, animated: animated)
    }

    func applyImageViewport(_ viewport: ImageViewport) {
        // The saved center is placed in the current bounds, so layout should only offset later size changes.
        lastLayoutSize = bounds.size
        applyViewState(viewport.viewState, pixelScale: viewport.pixelScale, animated: false)
    }

    private func applyViewState(_ s: ViewState, pixelScale: CGFloat?, animated: Bool) {
        guard image != nil, contentSize.width > 0, !isCropping else { return }
        applyingViewState = true
        defer { applyingViewState = false }
        if s.fit {
            fit(animate: animated)
            return
        }
        let c = contentSize
        mode = .free
        scale = pixelScale ?? min(max(viewStateFitScale * s.zoom, minScale), maxScale)
        origin = CGPoint(x: bounds.midX - s.center.x * c.width * scale,
                         y: bounds.midY - s.center.y * c.height * scale)
        apply(animated: animated)
    }

    // MARK: - 视频画面

    private var overlayLayer: CALayer?

    /// 视频画面放进照片图层里，跟着照片一起缩放、平移；传 nil 拿掉
    func setOverlayLayer(_ l: CALayer?) {
        overlayLayer?.removeFromSuperlayer()
        overlayLayer = l
        guard let l else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        l.frame = imageLayer.bounds
        imageLayer.addSublayer(l)
        CATransaction.commit()
    }

    /// 测试用：视频画面图层在照片图层里的位置（没挂视频时 nil）
    var debugOverlayFrame: CGRect? { overlayLayer?.frame }
    var debugOverlayLayer: CALayer? { overlayLayer }
    var debugPresentedImageFrame: CGRect? { imageLayer.presentation()?.frame }

    /// 键盘事件先给上层看一眼（看视频时回车播放、⇧← ⇧→ 快退快进），处理了就不再往下走
    var onKeyIntercept: ((NSEvent) -> Bool)?

    // MARK: - 键盘

    var isPeeking: Bool { spacePeeking }
    var isFit: Bool { mode == .fit }
    var debugHasImage: Bool { image != nil }
    var debugContentsAnimating: Bool { imageLayer.animation(forKey: "fade") != nil }
    func debugToggle(at p: CGPoint) { toggleFitActual(at: p) }
    var debugScale: CGFloat { scale }
    func zoom(toFitMultiple m: CGFloat) { zoom(to: min(fitScale, 4) * m, anchor: CGPoint(x: bounds.midX, y: bounds.midY), animated: true) }
    func debugImagePoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale)
    }

    /// 打开照片时直接进入贴合预览（和按空格一样，再按空格或 Esc 退出）
    func enterPeek() {
        guard !spacePeeking else { return }
        spacePeeking = onPeekBegin?() ?? false
    }

    /// Esc、进入全屏等需要先退出预览时由上层调用
    func endPeek() {
        if spacePeeking {
            spacePeeking = false
            onPeekEnd?()
        }
    }

    /// 按住放大键：按下时从适应窗口放大的那次，记下键码和时间
    private var heldZoomKey: (code: UInt16, at: CFTimeInterval)?
    /// 按住超过这么久才算「按住看一眼」，松手还原；短按照旧是切换
    static let springHoldSeconds: CFTimeInterval = 0.3

    /// 松开某个键时先问上层：按住才生效的操作（比如胶片滤镜的「按住看原图」）在这里收尾，返回 true 表示已处理
    var onKeyUp: ((NSEvent) -> Bool)?

    override func keyUp(with event: NSEvent) {
        if onKeyUp?(event) == true { return }
        if let held = heldZoomKey, held.code == event.keyCode {
            heldZoomKey = nil
            if CACurrentMediaTime() - held.at >= Self.springHoldSeconds, mode != .fit {
                // 按住时可以拖着看别处；拖到一半松开 0，这次拖动作废，不然鼠标再动会把还原后的整张图拖走
                dragStartOrigin = nil
                dragStartPoint = nil
                fit(animate: true)
            }
            return
        }
        super.keyUp(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if consumesGalleryRepeat(event) { return }
        wheelPaging.interrupt()
        if event.isARepeat, event.keyCode == 53 || Shortcuts.action(for: event)?.allowsViewerRepeat == false { return }
        onActivity?()
        if onKeyIntercept?(event) == true { return }
        if let action = Shortcuts.action(for: event), action != .comparePane || onComparePane != nil {
            perform(action, event)
            return
        }
        if event.keyCode == 48, let window {
            switch event.modifierFlags.intersection(KeyCombo.relevantMods) {
            case []:
                if let close = lutPreviewHUD?.closeButton, close.acceptsFirstResponder,
                   window.makeFirstResponder(close) { return }
                window.selectNextKeyView(self)
                return
            case .shift:
                window.selectPreviousKeyView(self)
                return
            default: break
            }
        }
        // 固定按键：= / - 同 ↑ / ↓ 缩放，Esc 逐级退出
        switch event.charactersIgnoringModifiers ?? "" {
        case "=", "+": zoomIn()
        case "-", "_": zoomOut()
        case "\u{1B}": onEscape?()
        default: super.keyDown(with: event)
        }
    }

    private func perform(_ action: ShortcutAction, _ event: NSEvent) {
        switch action {
        case .prev: onNavigate?(-1)
        case .next: onNavigate?(1)
        case .first: onFirst?()
        case .last: onLast?()
        case .zoomIn: zoomIn()
        case .zoomOut: zoomOut()
        case .zoomAtPointer:
            // 同 Lyn：在鼠标处放大到 100%，再按恢复。按住不放时系统会连发，只认第一次按下；
            // 按住超过一会儿再松开算「看一眼」，松手就回到适应窗口（弹簧式，见 keyUp）
            guard !event.isARepeat else { return }
            let zoomingIn = mode == .fit
            toggleFitActual(at: mouseInView)
            heldZoomKey = zoomingIn ? (event.keyCode, CACurrentMediaTime()) : nil
        case .actualSize: actualSize()
        case .peek:
            // 按住不放时系统会连发重复事件，只认第一次按下
            guard !event.isARepeat else { return }
            if spacePeeking {
                endPeek()
            } else {
                spacePeeking = onPeekBegin?() ?? false
            }
        case .fullscreen: onToggleFullscreen?()
        case .info: onToggleInfo?()
        case .filmstrip: onToggleFilmstrip?()
        case .thumbnailGallery: onToggleGallery?()
        case .lutPanel, .zoomEye:
            if !event.isARepeat { onCommand?(action) }
        case .slideshow: onSlideshow?()
        case .rotateCW: rotate(clockwise: 1)
        case .rotateCCW: rotate(clockwise: -1)
        case .rename: onRename?()
        case .trash: onTrash?()
        case .comparePane: onComparePane?()
        default: onCommand?(action)
        }
    }
}
