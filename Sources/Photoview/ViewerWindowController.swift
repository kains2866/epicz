import AppKit

final class ViewerWindowController: NSWindowController, NSOpenSavePanelDelegate, NSWindowDelegate {
    private final class ViewerWindow: NSWindow {
        override func close() {
            guard (contentViewController as? ViewerViewController)?.repairWriting != true else { return }
            super.close()
        }
    }
    private(set) lazy var libraryPresentation = window.map(LibraryPresentationWindow.init)

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        inFullScreenTransition = false
        libraryPresentation?.failedToEnter()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        inFullScreenTransition = false
        libraryPresentation?.failedToExit()
    }
    /// 记窗口大小位置用的名字：沿用改名前的，保留老用户的窗口
    static let frameName = "PixDeckMainWindow"

    convenience init() {
        let window = ViewerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.isOpaque = true
        window.minSize = NSSize(width: 640, height: 420)
        self.init(window: window)
        window.delegate = self
        shouldCascadeWindows = false
        contentViewController = ViewerViewController()
        // 用上次的大小，位置每次都放在屏幕正中（左右对称最要紧）。系统的 center() 会偏上三分之一，用户觉得不正。
        // 要放在装内容之后：装内容时窗口会按内容视图的默认大小重设一次
        _ = window.setFrameUsingName(Self.frameName)
        Self.centerOnScreen(window)
        // 自己存，不用系统的自动保存：一个名字同一时间只归一个窗口，关掉的窗口没释放前名字还占着，
        // 后开的窗口（访达里每双击一张就新开一个）改了大小也存不下来，下次双击又是默认大小
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(sourceWindowClosing), name: NSWindow.willCloseNotification, object: window)
        nc.addObserver(self, selector: #selector(retryAfterSettings), name: NSApplication.didBecomeActiveNotification, object: nil)
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification] {
            nc.addObserver(self, selector: #selector(rememberFrame(_:)), name: name, object: window)
        }
        nc.addObserver(self, selector: #selector(fullScreenTransition(_:)), name: NSWindow.willEnterFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(fullScreenTransition(_:)), name: NSWindow.willExitFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(fullScreenTransition(_:)), name: NSWindow.didEnterFullScreenNotification, object: window)
        nc.addObserver(self, selector: #selector(fullScreenTransition(_:)), name: NSWindow.didExitFullScreenNotification, object: window)
    }

    /// 进出全屏的动画过程中也会发调整大小，那时的大小不记
    private var inFullScreenTransition = false
    @objc private func fullScreenTransition(_ note: Notification) {
        inFullScreenTransition = note.name == NSWindow.willEnterFullScreenNotification || note.name == NSWindow.willExitFullScreenNotification
    }

    /// 放到所在屏幕可用区域的正中：左右严格对称，上下也居中；窗口比屏幕大时先缩到放得下
    static func centerOnScreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let v = screen.visibleFrame
        var f = window.frame
        f.size.width = min(f.width, v.width)
        f.size.height = min(f.height, v.height)
        f.origin.x = (v.midX - f.width / 2).rounded()
        f.origin.y = (v.midY - f.height / 2).rounded()
        window.setFrame(f, display: false)
    }

    /// 记下普通窗口的大小和位置，下次打开沿用。全屏、最小化不记；
    /// 贴合照片比例的预览也不记（进入预览前的大小在那之前已经记过了）
    @objc private func rememberFrame(_ note: Notification) {
        guard let w = window, w.isVisible, !inFullScreenTransition, !w.styleMask.contains(.fullScreen), !w.isMiniaturized,
              (contentViewController as? ViewerCommandHandling)?.isPeeking != true else { return }
        w.saveFrame(usingName: Self.frameName)
    }

    private var viewerVC: ViewerViewController? { contentViewController as? ViewerViewController }
    private var peekCanvas: ZoomableImageView? {
        guard !inFullScreenTransition, (contentViewController as? ViewerCommandHandling)?.isPeeking == true else { return nil }
        return viewerVC?.imageView ?? (contentViewController as? SystemPhotoLibraryViewController)?.canvas
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender.inLiveResize, let canvas = peekCanvas, let screen = sender.screen,
              let sizing = ViewerPeekSlideshowCoordinator.PreviewSizing(pixels: canvas.pixelSize, scale: screen.backingScaleFactor,
                  visible: screen.visibleFrame.size, chrome: sender.frameRect(forContentRect: .zero).size) else { return frameSize }
        return sizing.resized(from: sender.frame.size, to: frameSize)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window, let screen = window.screen, let canvas = peekCanvas, !window.styleMask.contains(.fullScreen) else { return }
        ViewerPeekSlideshowCoordinator.fitPreviewWindow(window, pixels: canvas.pixelSize, anchor: window.frame,
                                                        screen: screen, animate: false)
    }
    var isEmptyFolderViewer: Bool { viewerVC?.isEmpty == true }

    /// 正在看的照片，工作台从它所在的文件夹打开
    var currentPhotoURL: URL? { viewerVC?.folder.current?.url }

    /// 焦点停在窗口本身（如关闭 sheet / 点击空白区后）时，把 ⌘A、⌘S 等菜单命令继续路由给看图控制器
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if sender is NSMenuItem, NSApp.keyWindow !== window || window?.attachedSheet != nil { return nil }
        if let vc = contentViewController, vc.responds(to: action) { return vc }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    #if DEBUG
    func runSelfTest() { viewerVC?.runSelfTest() }
    func runShotSequence(outDir: String) { viewerVC?.runShotSequence(outDir: outDir) }
    func runBrowseShots(outDir: String) { viewerVC?.runBrowseShots(outDir: outDir) }
    func runPeekTest(outDir: String) { viewerVC?.runPeekTest(outDir: outDir) }
    func runCleanupTest(outDir: String) { viewerVC?.runCleanupTest(outDir: outDir) }
    func runWheelTest() { viewerVC?.runWheelTest() }
    func runZoomFadeTest() { viewerVC?.runZoomFadeTest() }
    func runHUDTest(outDir: String) { viewerVC?.runHUDTest(outDir: outDir) }
    func runEscTest() { viewerVC?.runEscTest() }
    func runThumbTest(outDir: String) { viewerVC?.runThumbTest(outDir: outDir) }
    func runPanTest() { viewerVC?.runPanTest() }
    func runPauseTest() { viewerVC?.runPauseTest() }
    func runWindowDragTest() { viewerVC?.runWindowDragTest() }
    func runPeekKeepTest() { viewerVC?.runPeekKeepTest() }
    func runLiveTest(outDir: String) { viewerVC?.runLiveTest(outDir: outDir) }
    func runHDRTest() { viewerVC?.runHDRTest() }
    func runSlideStripTest(outDir: String) { viewerVC?.runSlideStripTest(outDir: outDir) }
    func runFadeSequence(outDir: String) { viewerVC?.runFadeSequence(outDir: outDir) }
    func runSlideFadeTest() { viewerVC?.runSlideFadeTest() }
    func runRatingTest() { viewerVC?.runRatingTest() }
    func runStarToggleTest() { viewerVC?.runStarToggleTest() }
    func runMarkTest(outDir: String) { viewerVC?.runMarkTest(outDir: outDir) }
    func runMultiSelectTest(outDir: String) { viewerVC?.runMultiSelectTest(outDir: outDir) }
    #if FLIPIC_PRO
    func runWorkbenchEntryTest(outDir: String) { viewerVC?.runWorkbenchEntryTest(outDir: outDir) }
    func runWorkbenchViewerTest(outDir: String) { viewerVC?.runWorkbenchViewerTest(outDir: outDir) }
    func runWorkbenchFocusTest(outDir: String) { viewerVC?.runWorkbenchFocusTest(outDir: outDir) }
    func runWorkbenchTrashRaceTest(outDir: String) { viewerVC?.runWorkbenchTrashRaceTest(outDir: outDir) }
    func runWorkbenchNoViewerTest(outDir: String) { viewerVC?.runWorkbenchNoViewerTest(outDir: outDir) }
    func runThemeShots(outDir: String) { viewerVC?.runThemeShots(outDir: outDir) }
    #endif
    func runCompareTest(outDir: String) { viewerVC?.runCompareTest(outDir: outDir) }
    func runPNGTest(outDir: String, folder: String) { viewerVC?.runPNGTest(outDir: outDir, folder: folder) }
    func runStraightenTest(outDir: String, folder: String) { viewerVC?.runStraightenTest(outDir: outDir, folder: folder) }
    func runPickedNavTest(outDir: String) { viewerVC?.runPickedNavTest(outDir: outDir) }
    func runRawTest(outDir: String) { viewerVC?.runRawTest(outDir: outDir) }
    func runZoomKeyTest() { viewerVC?.runZoomKeyTest() }
    func runExportTest(outDir: String) { viewerVC?.runExportTest(outDir: outDir) }
    func runRatingShot(outDir: String) { viewerVC?.runRatingShot(outDir: outDir) }
    func runSettingsTest(outDir: String) { viewerVC?.runSettingsTest(outDir: outDir) }
    func runXhsShots(outDir: String) { viewerVC?.runXhsShots(outDir: outDir) }
    func runSlideAndEditorTest(appPath: String) { viewerVC?.runSlideAndEditorTest(appPath: appPath) }

    func runBench(folder: String) {
        guard let vc = viewerVC else { return }
        BenchProbe.run(folder: folder, open: { url in
                           vc.open(url: url)
                           #if FLIPIC_PRO
                           // BENCH_INDEX=1：打开的同时开始按内容查找的后台分析（不读缓存），看翻页受不受影响
                           if ProcessInfo.processInfo.environment["BENCH_INDEX"] != nil { vc.startContentIndexIfNeeded(readCache: false) }
                           #endif
                       },
                       forward: { vc.navigateForward(nil) }, backward: { vc.navigateBackward(nil) },
                       zoomActual: { vc.zoomActual(nil) },
                       state: { vc.debugZoomState }, hasImage: { vc.debugHasImage },
                       capture: { vc.debugCapture(to: $0) }, shownLevel: { vc.debugShownLevel })
    }
    #endif

    var makeSystemLibrarySource: () -> SystemLibraryProviding = { SystemPhotoLibrarySource() }

    private var folderPreparation: DispatchWorkItem?
    private var sourceRevision = 0 {
        didSet {
            folderPreparation?.cancel()
            folderPreparation = nil
        }
    }
    private weak var sourcePanel: NSOpenPanel?
    private weak var packagePromptPanel: NSOpenPanel?
    private var promptedPackage: URL?
    private var settingsRetry: (() -> Void)?

    @objc private func retryAfterSettings() {
        let retry = settingsRetry
        settingsRetry = nil
        retry?()
    }

    @objc private func sourceWindowClosing() {
        sourceRevision += 1
        libraryVC?.stop()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let viewerVC {
            guard !viewerVC.repairWriting else { return false }
            return !viewerVC.holdForWindowExit { [weak sender] in sender?.performClose(nil) }
        }
        return libraryVC?.allowWindowClose() ?? true
    }

    private var libraryVC: SystemPhotoLibraryViewController? {
        contentViewController as? SystemPhotoLibraryViewController
    }

    private func display(_ controller: NSViewController) {
        viewerVC?.stopFolderSession()
        window?.appearance = NSAppearance(named: .darkAqua)
        let frame = window?.frame
        contentViewController = controller
        if let frame { window?.setFrame(frame, display: true) }
    }

    nonisolated static func isPhotosPackage(_ url: URL) -> Bool {
        LibraryPhotoPackage.contains(url)
    }

    func explainLibraryPackage() {
        presentMessage(L10n.t("library.packageHint", "请通过「文件 → 打开系统照片图库」浏览这台 Mac 的系统照片图库。"))
    }

    private func openFolder(_ urls: [URL], multiple: Bool = false, reveal: Bool = false) {
        guard viewerVC?.mismatchSheet == nil, let first = urls.first else { return }
        if let libraryVC, libraryVC.isEditingLibraryPhoto {
            let revision = sourceRevision
            libraryVC.requestQuit { [weak self, weak libraryVC] in
                guard let self, let libraryVC, self.libraryVC === libraryVC, self.sourceRevision == revision else { return }
                self.openFolder(urls, multiple: multiple, reveal: reveal)
            }
            return
        }
        sourceRevision += 1
        guard !urls.contains(where: Self.isPhotosPackage) else { explainLibraryPackage(); return }
        if reveal, let viewerVC { viewerVC.show(photo: first); return }
        if let libraryVC, let panel = libraryVC.gallery.panel {
            let revision = sourceRevision
            let explicit = multiple ? Set(urls.map(\.standardizedFileURL)) : []
            let work = DispatchWorkItem { [weak self, weak libraryVC, weak panel] in
                let prepared = ViewerViewController.prepareFolder(first, preferring: explicit)
                DispatchQueue.main.async {
                    guard let self, self.sourceRevision == revision, let libraryVC, self.libraryVC === libraryVC,
                          let panel, libraryVC.gallery.panel === panel, !libraryVC.isEditingLibraryPhoto else {
                        prepared?.closePhotoSearchIndexSource()
                        return
                    }
                    self.folderPreparation = nil
                    guard let prepared else { NSSound.beep(); return }
                    self.installFolder(urls, multiple: multiple, prepared: prepared)
                }
            }
            folderPreparation = work
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
            return
        }
        installFolder(urls, multiple: multiple, prepared: nil)
    }

    private func installFolder(_ urls: [URL], multiple: Bool, prepared: FolderModel?) {
        let viewer = viewerVC ?? ViewerViewController()
        if viewerVC == nil {
            libraryVC?.stop()
            display(viewer)
        }
        if multiple { viewer.open(urls: urls, prepared: prepared) }
        else if let first = urls.first { viewer.open(url: first, prepared: prepared) }
    }

    func open(_ url: URL) { openFolder([url]) }
    func open(urls: [URL]) { openFolder(urls, multiple: true) }
    func show(photo url: URL) { openFolder([url], reveal: true) }

    func makeSourcePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = currentPhotoURL?.deletingLastPathComponent()
        panel.delegate = self
        updateSourcePrompt(panel, selection: nil)
        return panel
    }

    func panelSelectionDidChange(_ sender: Any?) {
        guard let panel = sender as? NSOpenPanel else { return }
        updateSourcePrompt(panel, selection: panel.urls.first)
    }

    func panel(_ sender: Any, didChangeToDirectoryURL url: URL?) {
        guard let panel = sender as? NSOpenPanel else { return }
        updateSourcePrompt(panel, selection: nil)
    }

    func updateSourcePrompt(_ panel: NSOpenPanel, selection: URL?) {
        let package = selection?.standardizedFileURL
        if let package, package.pathExtension.lowercased() == "photoslibrary",
           !Self.isPhotosPackage(package.deletingLastPathComponent()) {
            promptedPackage = package
            packagePromptPanel = panel
            panel.prompt = L10n.t("library.open", "打开系统照片图库")
            panel.message = L10n.t("library.packageSelection", "此操作将打开这台 Mac 指定的系统照片图库。其他图库暂不支持。")
        } else {
            promptedPackage = nil
            packagePromptPanel = nil
            panel.prompt = ""
            panel.message = L10n.t("library.openHint", "选择图片、文件夹或照片图库。")
        }
    }

    func openPanelSelection(_ url: URL, from panel: NSOpenPanel) {
        if packagePromptPanel === panel, promptedPackage == url.standardizedFileURL {
            openSystemPhotoLibrary(nil)
        } else {
            open(url)
        }
    }

    @objc func openSystemPhotoLibrary(_ sender: Any?) {
        openSystemLibrary(using: makeSystemLibrarySource())
    }

    func openFolderPanel() {
        if let libraryVC, libraryVC.isEditingLibraryPhoto {
            libraryVC.requestQuit { [weak self] in self?.openFolderPanel() }
            return
        }
        guard let window, window.attachedSheet == nil else { return }
        sourceRevision += 1
        let revision = sourceRevision
        let panel = makeSourcePanel()
        sourcePanel = panel
        weak let previousFocus = window.firstResponder
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, self.sourcePanel === panel else { return }
            self.sourcePanel = nil
            defer {
                if self.packagePromptPanel === panel {
                    self.packagePromptPanel = nil
                    self.promptedPackage = nil
                }
            }
            guard self.sourceRevision == revision else { return }
            if response == .OK, let url = panel.url {
                self.openPanelSelection(url, from: panel)
            } else {
                window.makeFirstResponder(previousFocus)
            }
        }
    }

    func openSystemLibrary(using source: SystemLibraryProviding) {
        guard viewerVC?.mismatchSheet == nil else { return }
        if let libraryVC, libraryVC.isEditingLibraryPhoto {
            let revision = sourceRevision
            libraryVC.requestQuit { [weak self, weak libraryVC] in
                guard let self, let libraryVC, self.libraryVC === libraryVC, self.sourceRevision == revision else { return }
                self.openSystemLibrary(using: source)
            }
            return
        }
        sourceRevision += 1
        let revision = sourceRevision
        let folderRevision = viewerVC?.folderGeneration
        source.authorize { [weak self] permission in
            guard let self, self.sourceRevision == revision, self.viewerVC?.folderGeneration == folderRevision,
                  self.viewerVC?.mismatchSheet == nil,
                  self.libraryVC?.isEditingLibraryPhoto != true else { return }
            guard permission == .allowed else {
                self.explainPermission(permission, using: source)
                return
            }
            let enter = { [weak self] in
                guard let self, self.sourceRevision == revision, self.viewerVC?.folderGeneration == folderRevision,
                      self.viewerVC?.mismatchSheet == nil,
                      self.libraryVC?.isEditingLibraryPhoto != true else { return }
                let currentPermission = source.permission
                guard currentPermission == .allowed else {
                    self.explainPermission(currentPermission, using: source)
                    return
                }
                self.viewerVC?.leaveForLibrary()
                self.libraryVC?.stop()
                let library = SystemPhotoLibraryViewController(source: source)
                library.onOpen = { [weak self] in self?.openFolderPanel() }
                library.onClose = { [weak self, weak library] in
                    guard let self, let library, self.libraryVC === library else { return }
                    self.closeLibrary(library)
                }
                library.onAccessLost = { [weak self, weak library] permission in
                    guard let self, let library, self.libraryVC === library else { return }
                    self.closeLibrary(library)
                    if self.window?.attachedSheet != nil {
                        // The revoked editor's sheet is still detaching. Keep the reason visible on the new canvas.
                        self.viewerVC?.flash(permission == .restricted ? L10n.t("library.restricted", "照片图库访问受系统限制。")
                                             : L10n.t("library.denied", "请在系统设置中允许 epicz 访问照片图库。"))
                    } else { self.explainPermission(permission, using: source) }
                }
                self.display(library)
                self.window?.isOpaque = true
                self.window?.backgroundColor = .windowBackgroundColor
            }
            if let viewer = self.viewerVC { viewer.prepareToLeaveForLibrary(enter) } else { enter() }
        }
    }

    private func closeLibrary(_ library: SystemPhotoLibraryViewController) {
        sourceRevision += 1
        library.stop()
        display(ViewerViewController())
        window?.title = AppInfo.name
    }

    private func explainPermission(_ permission: LibraryPermission, using source: SystemLibraryProviding) {
        if permission == .restricted {
            presentMessage(L10n.t("library.restricted", "照片图库访问受系统限制。"))
        } else {
            let revision = sourceRevision
            let folderRevision = viewerVC?.folderGeneration
            presentMessage(L10n.t("library.denied", "请在系统设置中允许 epicz 访问照片图库。")) { [weak self] in
                self?.settingsRetry = { [weak self] in
                    guard let self, self.sourceRevision == revision, self.viewerVC?.folderGeneration == folderRevision,
                          source.permission == .allowed else { return }
                    // The previous source may have stopped after access was revoked.
                    self.openSystemLibrary(using: self.makeSystemLibrarySource())
                }
                Self.openPhotosSettings()
            }
        }
    }

    static func openPhotosSettings() {
        if let privacy = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(privacy)
        }
    }

    private func presentMessage(_ message: String, openSettings: (() -> Void)? = nil) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: L10n.t("trashhelp.ok", "好"))
        if openSettings != nil { alert.addButton(withTitle: L10n.t("library.settings", "系统设置…")) }
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { openSettings?() }
        }
    }
}
