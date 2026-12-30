import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// 最近一个在前面的看图窗口（测试入口和只需要一个窗口的地方用它）
    var windowController: ViewerWindowController?
    /// 所有打开着的看图窗口；关掉的从这里移除
    private var controllers: [ViewerWindowController] = []

    /// 从访达打开照片时开新窗口（可以同时开几个），关掉就换掉当前窗口的内容；默认开
    /// 关掉最后一个窗口后留在后台（Dock 上还在，再打开图片不用重新启动），默认打开
    static var keepRunning: Bool {
        get { UserDefaults.standard.object(forKey: "keepRunningWhenClosed") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepRunningWhenClosed") }
    }

    static var openInNewWindow: Bool {
        get { !UserDefaults.standard.bool(forKey: "openInSameWindow") }
        set { UserDefaults.standard.set(!newValue, forKey: "openInSameWindow") }
    }

    /// 当前在前面的看图窗口
    private var activeController: ViewerWindowController? {
        (NSApp.keyWindow?.windowController as? ViewerWindowController)
            ?? (NSApp.mainWindow?.windowController as? ViewerWindowController)
            ?? windowController
    }

    var activeViewer: ViewerViewController? { activeController?.contentViewController as? ViewerViewController }

    @MainActor private var keyPhotosViewer: SystemPhotoLibraryViewController? {
        let context = ViewerCommandContext()
        return context.browsing ? context.photos : nil
    }

    @MainActor @objc func setRatingMenu(_ sender: NSMenuItem) {
        let context = ViewerCommandContext()
        guard sender.target === self, context.canRate else { return }
        (context.target as? ViewerCommandHandling)?.applyRatingCommand(sender)
    }

    @MainActor @objc func toggleFavoriteMenu(_ sender: NSMenuItem) { keyPhotosViewer?.toggleFavoriteMenu(sender) }

    @MainActor @objc func deleteFromPhotosLibrary(_ sender: NSMenuItem?) {
        keyPhotosViewer?.deleteFromPhotosLibrary(sender)
    }

    /// 新开一个看图窗口：沿用记住的大小，放在屏幕正中
    @discardableResult
    func newViewerWindow() -> ViewerWindowController {
        let wc = ViewerWindowController()
        if let ref = activeController?.window, ref.isVisible, let w = wc.window {
            // 和当前窗口一样大，也放在屏幕正中（以前往右下错开，越开越偏）
            w.setFrame(ref.frame, display: false)
            ViewerWindowController.centerOnScreen(w)
        }
        controllers.append(wc)
        NotificationCenter.default.addObserver(self, selector: #selector(viewerWindowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: wc.window)
        wc.showWindow(nil)
        windowController = wc
        return wc
    }

    @objc private func viewerWindowWillClose(_ note: Notification) {
        guard let w = note.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: w)
        controllers.removeAll { $0.window === w }
        if windowController?.window === w { windowController = controllers.last }
    }

    @objc func newWindowAction(_ sender: Any?) {
        newViewerWindow().openFolderPanel()
    }

    /// 这个看图窗口还开着（关掉的会从列表里移除）
    func isOpen(_ wc: ViewerWindowController) -> Bool { controllers.contains { $0 === wc } }

    // 下面几项平时由看图窗口接；只有工作台在前面、或看图窗口都关了时，菜单顺着响应链落到这里

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.shared.show() }
    @objc func showShortcuts(_ sender: Any?) { SettingsWindowController.shared.show(.shortcuts) }
    #if FLIPIC_PRO
    @objc func showProSettings(_ sender: Any?) { SettingsWindowController.shared.show(.pro) }
    #endif
    @objc func openFolderPanel(_ sender: Any?) { newViewerWindow().openFolderPanel() }
    @MainActor @objc func openIngestWindow(_ sender: Any?) { IngestWindowController.shared.showWindowAndRefresh() }

    @MainActor @objc func openSystemPhotoLibrary(_ sender: Any?) {
        let controller = ViewerCommandContext().target?.view.window?.windowController as? ViewerWindowController ?? newViewerWindow()
        controller.openSystemPhotoLibrary(sender)
    }

    @MainActor @objc func showAbout(_ sender: Any?) { AboutWindowController.shared.present() }

    /// 启动完成前从访达打开的文件（选中几张一起打开时有好几个），启动完一起打开
    private var pendingURLs: [URL] = []
    private var launched = false
    @MainActor private(set) var cleanupBackgroundScanner: CleanupBackgroundScanner?
    private var searchIndexMaintenance: Timer?
    private var lastSearchIndexMaintenance: TimeInterval?
    private var maintainingSearchIndex = false

    @MainActor @objc private func screensChanged(_ notification: Notification) {
        ImageLoader.refreshHDRSupport()
    }

    private func installVolumeNotifications() {
        VolumeRecovery.install()
    }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        AppUpdate.preflight = { Self.updateBlocker(in: NSApp) }
        ImageLoader.refreshHDRSupport()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        CleanupStorage.resetDecisions = { try CleanupReviewState.reset() }
        Theme.apply()
        #if DEBUG
        if dispatchSelfTests() { return }
        #endif
        // 上次删掉的照片（可能是退出或升级前删的）如果还在废纸篓里，读回来，菜单里的「放回」「显示」照样可用
        do { try RawRestoreJournal.recoverPending() }
        catch { NSLog("%@", error.localizedDescription) }
        ViewerViewController.reloadTrashRecord()

        buildMenu()
        #if FLIPIC_PRO
        License.install()
        Pairs.install()
        BurstEyes.install()
        FilmEffect.install()
        NotificationCenter.default.addObserver(forName: License.didChange, object: nil, queue: .main) { _ in Pairs.install(); BurstEyes.install() }
        #endif
        // Finder URLs stay queued until crash recovery and the first window are ready.
        CrashReporter.checkOnLaunch()
        let initialWindow = newViewerWindow()
        installVolumeNotifications()
        ExtDiskCache.shared.scheduleStartupTrim()
        NSApp.activate(ignoringOtherApps: true)
        #if DEBUG
        if dispatchViewerTests() { return }
        #endif
        launched = true
        scheduleAutoUpdateCheck()
        if !pendingURLs.isEmpty {
            let pending = pendingURLs
            pendingURLs = []
            application(NSApp, open: pending)
        } else if let path = CommandLine.arguments.dropFirst().first(where: { !$0.hasPrefix("-") }),
                  FileManager.default.fileExists(atPath: path) {
            initialWindow.open(URL(fileURLWithPath: path))
        }
        startSearchIndexMaintenance()
        if !QuietTest.on && !CommandLine.arguments.contains("--selftest") {
            let scanner = CleanupBackgroundScanner()
            cleanupBackgroundScanner = scanner
            scanner.start()
        }
        #if DEBUG
        if CommandLine.arguments.contains("--selftest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.windowController?.runSelfTest()
            }
        }
        #endif
    }

    /// Command-line self-tests, screenshot modes and diagnostic dumps. Debug builds only; the
    /// Release app starts from the production path above.
    #if DEBUG
    @MainActor
    private func dispatchSelfTests() -> Bool {
        if CommandLine.arguments.contains("--volumerecoverytest") {
            guard StabilitySandbox.valid else { exit(2) }
            installVolumeNotifications()
            Task { @MainActor in await VolumeRecoverySelfTest.run() }
            return true
        }
        if CommandLine.arguments.contains("--memorysoaktest") {
            guard StabilitySandbox.valid else { exit(2) }
            Task { @MainActor in await MemorySoakSelfTest.run() }
            return true
        }
        #if !FLIPIC_PRO
        if CommandLine.arguments.contains("--project-desk-test") {
            buildMenu()
            Task { @MainActor in exit(await ProjectDeskTest.run()) }
            return true
        }
        #endif
        if dispatchPhotoWorkflowSelfTest(buildMenu: buildMenu) { return true }
        if let root = RawPairSelfTest.requestedFixtures {
            buildMenu()
            let window = newViewerWindow()
            guard let viewer = window.contentViewController as? ViewerViewController else { exit(1) }
            Task { @MainActor in exit(await viewer.runRawPairTest(in: root, app: self)) }
            return true
        }
        if let test = CommandLine.arguments.firstIndex(of: "--languagetest") {
            guard QuietTest.on, Bundle.main.bundleIdentifier?.hasPrefix("io.github.kains2866.epicz.language-test.") == true,
                  test + 1 < CommandLine.arguments.count else { exit(2) }
            buildMenu()
            LanguageSelfTest.run(Array(CommandLine.arguments.dropFirst(test + 1)))
        }
        if CommandLine.arguments.contains("--watermarktest"),
           Bundle.main.bundleIdentifier != WatermarkSelfTest.bundleIdentifier {
            WatermarkSelfTest.finish("watermark self-test requires the \(WatermarkSelfTest.bundleIdentifier) bundle identifier")
        }
        if dispatchPhotoSearchSelfTest(buildMenu: buildMenu) { return true }
        #if DEBUG && !FLIPIC_PRO
        if CommandLine.arguments.contains("--beforeafterviewertest") {
            guard QuietTest.on, Bundle.main.bundleIdentifier == EpiczBeforeAfterViewerSelfTest.bundleIdentifier else {
                fputs("BEFOREAFTERVIEWER requires quiet mode and the dedicated test bundle identifier.\n", stderr)
                exit(2)
            }
            buildMenu()
            let window = newViewerWindow()
            guard let viewer = window.contentViewController as? ViewerViewController else { exit(1) }
            Task { @MainActor in
                exit(await EpiczBeforeAfterViewerSelfTest.run(viewer: viewer, menu: NSApp.mainMenu))
            }
            return true
        }
        #endif
        // 删除落点自测：--trashtest <文件夹>，跑完自己退出
        if let i = CommandLine.arguments.firstIndex(of: "--trashtest"), i + 1 < CommandLine.arguments.count {
            TrashSelfTest.run(folder: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            return true
        }
        // 崩溃报告自测：--crashreporttest <工作文件夹>，不碰真实报告文件夹、偏好设置和网络，最后一行 CRASHTEST summary
        if let i = CommandLine.arguments.firstIndex(of: "--crashreporttest") {
            CrashReportSelfTest.run(outDir: i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : nil)
        }
        // 打开文件夹耗时：--listbench <文件夹>
        if let i = CommandLine.arguments.firstIndex(of: "--listbench"), i + 1 < CommandLine.arguments.count {
            TagSelfTest.listBench(folder: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        // 废纸篓浏览窗口截图：--trashbrowseshot <png>
        if let i = CommandLine.arguments.firstIndex(of: "--trashbrowseshot"), i + 1 < CommandLine.arguments.count {
            TrashBrowserWindowController.shared.debugShot(to: CommandLine.arguments[i + 1])
            return true
        }
        // 只扫废纸篓里的照片：--trashscan [数量]，给排查用
        if let i = CommandLine.arguments.firstIndex(of: "--trashscan") {
            let limit = i + 1 < CommandLine.arguments.count ? (Int(CommandLine.arguments[i + 1]) ?? 100) : 100
            TrashSelfTest.scanOnly(limit: limit)
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--peekopentest"), i + 1 < CommandLine.arguments.count {
            // --peekopentest <照片>：按设置打开单张照片，记录是否直接进入贴合预览；再按空格回到普通窗口
            let file = CommandLine.arguments[i + 1]
            buildMenu()
            windowController = ViewerWindowController()
            windowController?.showWindow(nil)
            let vc = windowController?.contentViewController as? ViewerViewController
            windowController?.open(URL(fileURLWithPath: file))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                NSLog("PEEKOPEN setting=%d after open: %@", ViewerViewController.openInPeek ? 1 : 0, vc?.debugPeekState ?? "-")
                if CommandLine.arguments.contains("--press-next") {
                    vc?.debugPressNext()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        NSLog("PEEKOPEN after → (next photo): %@", vc?.debugPeekState ?? "-")
                        vc?.debugPressNext()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            NSLog("PEEKOPEN after → again: %@", vc?.debugPeekState ?? "-")
                            NSApp.terminate(nil)
                        }
                    }
                    return
                }
                if CommandLine.arguments.contains("--press-esc") {
                    vc?.debugPressEsc()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        NSLog("PEEKOPEN after Esc: windowVisible=%d", self.windowController?.window?.isVisible == true ? 1 : 0)
                        NSApp.terminate(nil)
                    }
                    return
                }
                vc?.debugPressSpace()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    NSLog("PEEKOPEN after Space: %@", vc?.debugPeekState ?? "-")
                    NSApp.terminate(nil)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--setrating"), i + 2 < CommandLine.arguments.count, let n = Int(CommandLine.arguments[i + 1]) {
            // --setrating <星级> <文件...>：测试前准备星级
            for path in CommandLine.arguments[(i + 2)...] where !path.hasPrefix("-") {
                NSLog("SETRATING %@ %d ok=%d", (path as NSString).lastPathComponent, n, Rating.write(n, to: URL(fileURLWithPath: path)) ? 1 : 0)
            }
            NSApp.terminate(nil)
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--bothtest"), i + 1 < CommandLine.arguments.count {
            // --bothtest <文件...>：同一张照片上标记和评星互不影响（评星改写文件后标签还在）
            for path in CommandLine.arguments[(i + 1)...] where !path.hasPrefix("-") {
                let url = URL(fileURLWithPath: path)
                func tags() -> String { ((try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []).joined(separator: ",") }
                NSLog("BOTH %@ start tags=[%@] rating=%d", url.lastPathComponent, tags(), Rating.read(url))
                NSLog("BOTH %@ mark ok=%d tags=[%@]", url.lastPathComponent, Marks.set(true, for: url) ? 1 : 0, tags())
                NSLog("BOTH %@ rate3 ok=%d tags=[%@] rating=%d", url.lastPathComponent, Rating.write(3, to: url) ? 1 : 0, tags(), Rating.read(url))
                NSLog("BOTH %@ unmark ok=%d tags=[%@] rating=%d", url.lastPathComponent, Marks.set(false, for: url) ? 1 : 0, tags(), Rating.read(url))
                NSLog("BOTH %@ mark ok=%d, rate0 ok=%d tags=[%@] rating=%d", url.lastPathComponent, Marks.set(true, for: url) ? 1 : 0,
                      Rating.write(0, to: url) ? 1 : 0, tags(), Rating.read(url))
            }
            NSApp.terminate(nil)
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--winsizecold"), i + 1 < CommandLine.arguments.count {
            // --winsizecold <文件> [宽x高]：冷启动打开一张，报窗口大小；给了大小就改成它再退出，下一次冷启动看是否沿用
            let file = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            let target = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2].split(separator: "x").compactMap { Double($0) } : []
            buildMenu()
            launched = true
            application(NSApp, open: [file])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let w = self.activeController?.window else { NSApp.terminate(nil); return }
                NSLog("WSC open -> %dx%d", Int(w.frame.width), Int(w.frame.height))
                if target.count == 2 { w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - target[1], width: target[0], height: target[1]), display: true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--winsizetest"), i + 2 < CommandLine.arguments.count {
            // --winsizetest <文件1> <文件2>：从访达双击打开、拖窗口大小、关窗，下次双击要沿用上次的大小。
            // 窗口全关了 App 还在后台；同时开两个窗口时，改的是后开的那个
            let a = URL(fileURLWithPath: CommandLine.arguments[i + 1]), b = URL(fileURLWithPath: CommandLine.arguments[i + 2])
            let key = "NSWindow Frame " + ViewerWindowController.frameName
            let savedFrame = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
            buildMenu()
            launched = true
            func size() -> String {
                guard let w = self.activeController?.window else { return "-" }
                return "\(Int(w.frame.width))x\(Int(w.frame.height))"
            }
            func resize(_ w: CGFloat, _ h: CGFloat) {
                guard let win = self.activeController?.window else { return }
                win.setFrame(NSRect(x: win.frame.minX, y: win.frame.maxY - h, width: w, height: h), display: true)
            }
            var t = 0.0
            func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
            at(0.5) { self.application(NSApp, open: [a]) }
            at(1.0) { NSLog("WS 1-first open -> %@ (default 1280x860)", size()); resize(900, 600) }
            at(0.3) { NSLog("WS 1b-saved=%@", UserDefaults.standard.string(forKey: key) ?? "nil"); self.activeController?.window?.performClose(nil) }
            at(0.5) { NSLog("WS 1c-saved after close=%@", UserDefaults.standard.string(forKey: key) ?? "nil"); self.application(NSApp, open: [b]) }
            at(1.0) { NSLog("WS 2-reopen after close -> %@ (want 900x600)", size()); resize(1000, 700) }
            at(0.3) { self.activeController?.window?.performClose(nil) }
            at(0.5) { self.application(NSApp, open: [a]) }
            at(1.0) { NSLog("WS 3-reopen again -> %@ (want 1000x700)", size()) }
            // 第一个窗口还开着时再双击一张：新窗口和前面的一样大；改它的大小，两个都关掉，下次用它的大小
            at(0.2) { self.application(NSApp, open: [b]) }
            at(1.0) { NSLog("WS 4-second window -> %@ windows=%d (want 1000x700, 2)", size(), self.controllers.count); resize(1100, 750) }
            at(0.3) { self.controllers.first?.window?.performClose(nil) }
            at(0.3) { self.controllers.first?.window?.performClose(nil) }
            at(0.5) { self.application(NSApp, open: [a]) }
            at(1.0) { NSLog("WS 5-after two windows -> %@ (want 1100x750)", size()) }
            // 全屏的大小不记：全屏时关掉，下次还是全屏前的窗口
            at(0.2) { self.activeController?.window?.toggleFullScreen(nil) }
            at(2.0) { NSLog("WS 6-fullscreen -> %@", size()); self.activeController?.window?.performClose(nil) }
            at(1.5) { self.application(NSApp, open: [b]) }
            at(1.5) { NSLog("WS 7-after fullscreen close -> %@ (want 1100x750)", size()) }
            // 空格预览时窗口变成照片的形状，这时关掉，下次也还是普通窗口的大小
            at(0.2) { (self.activeController?.contentViewController as? ViewerViewController)?.debugEnterPeek() }
            at(1.0) { NSLog("WS 8-peek -> %@", size()); self.activeController?.window?.performClose(nil) }
            at(0.5) { self.application(NSApp, open: [a]) }
            at(1.0) { NSLog("WS 9-after peek close -> %@ (want 1100x750)", size()) }
            at(0.3) {
                if let savedFrame { UserDefaults.standard.set(savedFrame, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
                NSApp.terminate(nil)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--multiwintest"), i + 1 < CommandLine.arguments.count {
            // --multiwintest <文件...>：模拟从访达逐个打开、一次打开多张、关掉一个、改设置、关掉开关后替换
            let files = CommandLine.arguments[(i + 1)...].filter { !$0.hasPrefix("-") && !$0.hasPrefix("(") }.map { URL(fileURLWithPath: $0) }
            buildMenu()
            newViewerWindow()
            let saved = UserDefaults.standard.object(forKey: "openInSameWindow")
            let savedThumb = UserDefaults.standard.object(forKey: "thumbSize")
            AppDelegate.openInNewWindow = true
            func report(_ tag: String) {
                let ws = controllers.compactMap { $0.window }.filter { $0.isVisible }
                NSLog("MULTI %@ windows=%d titles=[%@]", tag, ws.count, ws.map { $0.title }.joined(separator: " | "))
            }
            var t = 0.0
            func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
            at(1.0) { self.application(NSApp, open: [files[0]]); }
            at(1.0) { report("1-open first (expect 1, reuses empty window)") }
            at(0.2) { self.application(NSApp, open: [files[1]]) }
            at(1.0) { report("2-open second (expect 2)") }
            at(0.2) { self.application(NSApp, open: Array(files[2...])) }
            at(1.5) { report("3-open several at once (expect 2 + rest)") }
            at(0.2) { self.controllers.first?.window?.performClose(nil) }
            at(0.6) { report("4-closed one (expect one fewer)") }
            at(0.2) { FilmstripView.thumbSize = 96; SettingsWindowController.notify(.thumbs) }
            at(0.8) {
                let heights = self.controllers.compactMap { ($0.contentViewController as? ViewerViewController)?.debugFilmstripHeight }
                NSLog("MULTI 5-thumb size 96 in every window: heights=%@", heights.map { "\(Int($0))" }.joined(separator: ","))
            }
            at(0.2) { AppDelegate.openInNewWindow = false; self.application(NSApp, open: [files[0]]) }
            at(1.0) { report("6-setting off: open replaces (expect same count)") }
            at(0.3) {
                if let saved { UserDefaults.standard.set(saved, forKey: "openInSameWindow") } else { UserDefaults.standard.removeObject(forKey: "openInSameWindow") }
                if let savedThumb { UserDefaults.standard.set(savedThumb, forKey: "thumbSize") } else { UserDefaults.standard.removeObject(forKey: "thumbSize") }
                NSApp.terminate(nil)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--listtest"), i + 1 < CommandLine.arguments.count {
            // --listtest <文件>：打开一个文件，列出同文件夹里能翻到的图片，逐张确认解码出画面
            buildMenu()
            windowController = ViewerWindowController()
            windowController?.showWindow(nil)
            windowController?.open(URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            let vc = windowController?.contentViewController as? ViewerViewController
            vc?.runListTest()
            return true
        }
        if CommandLine.arguments.contains("--selfupdatetest") || CommandLine.arguments.contains("--selfupdatenow") {
            guard UpdateChecker.feedURL?.isFileURL == true else {
                NSLog("SELFUPDATE requires a local GitHub release fixture in FLIPIC_UPDATE_FEED")
                exit(1)
            }
            // 用 FLIPIC_UPDATE_FEED 指向的版本信息走一遍自动更新。
            // --selfupdatetest：只到替换完成，打印结果后退出；--selfupdatenow：完整流程，包括显示进度窗口和重新打开
            let realRun = CommandLine.arguments.contains("--selfupdatenow")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSLog("SELFUPDATE running=%@ version=%@ team=%@", Bundle.main.bundleURL.path, UpdateChecker.currentVersion,
                      Updater.teamID(of: Bundle.main.bundleURL) == nil ? "none" : "present")
                if !realRun {
                    Updater.shared.onFinishedForTest = { result in
                        switch result {
                        case .success(let app):
                            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
                            let v = info?["CFBundleShortVersionString"] as? String ?? "?"
                            let assessment = Updater.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
                            NSLog("SELFUPDATE result=success installed=%@ version=%@ spctl=%d", app.path, v,
                                  assessment)
                            guard assessment == 0 else { exit(1) }
                            NSApp.terminate(nil)
                        case .failure(let f):
                            NSLog("SELFUPDATE result=failure %@", "\(f)")
                            exit(1)
                        }
                    }
                }
                UpdateChecker.check { result in
                    switch result {
                    case .newer(let r): Updater.shared.install(r)
                    case .upToDate: NSLog("SELFUPDATE feed says no newer version"); exit(1)
                    case .failed(let reason): NSLog("SELFUPDATE feed failed: %@", reason); exit(1)
                    }
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--exifdump") {
            // --exifdump <文件...>：打印照片信息面板会显示的各项（诊断用）
            Task {
                for path in CommandLine.arguments[(i + 1)...] where !path.hasPrefix("-") && !path.hasPrefix("(") {
                    let url = URL(fileURLWithPath: path)
                    print("== " + (path as NSString).lastPathComponent)
                    // 底部信息条用的摘要：拍摄时间要和面板里的一致
                    print("  [summary date] \(ExifReader.summary(url: url).date ?? "-")")
                    for e in await ExifReader.read(url: url) {
                        print("  \(e.label): \(e.value)" + (e.link != nil ? "  [link]" : ""))
                    }
                }
                exit(0)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--crashprompttest"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { CrashPromptShot.run(outDir: out) }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--settingstabtest"), i + 1 < CommandLine.arguments.count {
            buildMenu()
            #if FLIPIC_PRO
            License.install()
            #endif
            SettingsWindowController.shared.debugTabTest(outDir: CommandLine.arguments[i + 1])
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--settingspanes"), i + 1 < CommandLine.arguments.count {
            buildMenu()
            #if FLIPIC_PRO
            License.install()
            #endif
            SettingsWindowController.shared.debugShotAllPanes(outDir: CommandLine.arguments[i + 1])
            return true
        }
        #if FLIPIC_PRO
        if let i = CommandLine.arguments.firstIndex(of: "--clipsettingstest"), i + 1 < CommandLine.arguments.count {
            // --clipsettingstest <截图文件夹>：设置里中文识别的开关、下载、删除，各状态截图
            buildMenu()
            License.install()
            ClipSettingsTest.run(outDir: CommandLine.arguments[i + 1])
            return true
        }
        #endif
        if let i = CommandLine.arguments.firstIndex(of: "--cleanup-report"), i + 1 < CommandLine.arguments.count {
            // 默认按 Pro 的连拍比对出结果；加 --free 看免费版（固定阈值）的结果
            #if FLIPIC_PRO
            if !CommandLine.arguments.contains("--free") { BurstEyes.install() }
            NSLog("CLEANUP-REPORT pro=%d unlocked=%d", CleanupResult.burstClosedEyes != nil ? 1 : 0, License.isUnlocked ? 1 : 0)
            #endif
            CleanupDebug.report(folder: CommandLine.arguments[i + 1])
            return true
        }
        return false
    }

    private func dispatchViewerTests() -> Bool {
        #if FLIPIC_PRO
        if let i = CommandLine.arguments.firstIndex(of: "--stripsel-shot"), i + 2 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runStripSelShot(out: out)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--strip-shot"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runStripShot(outDir: outDir)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--lens-shots"), i + 3 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: args[i + 2]))
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runLensShots(outDir: args[i + 1], edited: args[i + 3])
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--trip-shots"), i + 3 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: args[i + 2]))
                DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runTripShots(outDir: args[i + 1], keysPath: args[i + 3])
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--zang-shots"), i + 4 < CommandLine.arguments.count {
            let args = CommandLine.arguments
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: args[i + 2]))
                DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runZangShots(outDir: args[i + 1], keysPath: args[i + 3], edited: args[i + 4])
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--zang-wb"), i + 2 < CommandLine.arguments.count {
            let a1 = CommandLine.arguments[i + 1], a2 = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { WorkbenchTest.runZang(outDir: a1, spec: a2) }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--info-dump") {
            // 测试用：把信息面板里的字段打出来
            Task {
                for path in CommandLine.arguments[(i + 1)...] where !path.hasPrefix("-") {
                    for e in await ExifReader.read(url: URL(fileURLWithPath: path)) {
                        NSLog("INFODUMP %@ | %@ | %@", (path as NSString).lastPathComponent, e.label, e.value)
                    }
                }
                NSApp.terminate(nil)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--feedback-test"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runFeedbackTest()
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--video-test"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runVideoTest()
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--swipe-test"), i + 1 < CommandLine.arguments.count {
            let file = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: file))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runSwipeTest()
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--reload-test"), i + 1 < CommandLine.arguments.count {
            let file = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: file))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runReloadTest()
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--eye-toggle-test"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runEyeToggleTest()
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--vs-shots"), i + 3 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2], zp = CommandLine.arguments[i + 3]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runVsShots(outDir: outDir, zoomPoint: zp)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--cull-shots"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runCullShots(outDir: outDir)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--iomeasure"), i + 3 < CommandLine.arguments.count {
            // --iomeasure <文件夹> <viewer|viewer-date|viewer-bigthumb|workbench> <输出目录> [秒数]：量打开文件夹读了多少磁盘，最后一行 IOMEASURE summary
            let a = CommandLine.arguments
            let folder = a[i + 1], mode = a[i + 2], outDir = a[i + 3]
            let secs = i + 4 < a.count ? Double(a[i + 4]) ?? 90 : 90
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                IOMeasure.run(folder: folder, mode: mode, outDir: outDir, seconds: secs,
                              viewer: self?.windowController?.contentViewController as? ViewerViewController)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--workbenchtest"), i + 2 < CommandLine.arguments.count {
            // --workbenchtest <输出目录> <文件夹…>：工作台第 1 期的主要操作走一遍，每步截图
            let outDir = CommandLine.arguments[i + 1]
            let folders = CommandLine.arguments[(i + 2)...].filter { !$0.hasPrefix("-") && !$0.hasPrefix("(") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { WorkbenchTest.run(outDir: outDir, folders: folders) }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wbentrytest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWorkbenchEntryTest(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--themeshot"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runThemeShots(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wbnoviewertest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWorkbenchNoViewerTest(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wbtrashracetest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWorkbenchTrashRaceTest(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wbfocustest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWorkbenchFocusTest(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wbviewertest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWorkbenchViewerTest(outDir: outDir) }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--eyezoomtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runEyeZoomTest(outDir: outDir)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--contentsearchtest"), i + 1 < CommandLine.arguments.count {
            // --contentsearchtest <文件夹> [截图文件夹]：按内容查找（分析计时、各个查询的结果、结果里翻页、Esc、缓存）
            let folder = CommandLine.arguments[i + 1]
            let outDir = i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("-") ? CommandLine.arguments[i + 2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runContentSearchTest(outDir: outDir)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--contentpreparetest"), i + 3 < CommandLine.arguments.count {
            // --contentpreparetest <大文件夹> <小文件夹> <截图文件夹>：用过按内容查找的人，闲下来后在后台提前分析
            let big = CommandLine.arguments[i + 1], small = CommandLine.arguments[i + 2], outDir = CommandLine.arguments[i + 3]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runContentPrepareTest(big: big, small: small, outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--film-shots"), i + 3 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2], wide = CommandLine.arguments[i + 3]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runFilmShots(outDir: outDir, wideFolder: wide)
                }
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--revoketest"), i + 1 < CommandLine.arguments.count {
            RevokeTest.run(keyFile: CommandLine.arguments[i + 1])
            return true
        }
        #if DEBUG
        if let i = CommandLine.arguments.firstIndex(of: "--licensebindtest"), i + 2 < CommandLine.arguments.count {
            // --licensebindtest <激活码文件> <另一个激活码文件>：绑定 Mac；FLIPIC_LICENSE_SERVER、FLIPIC_LICENSE_PUBKEY 指向本地测试服务器和测试公钥
            LicenseBindingTest.run(keyFile: CommandLine.arguments[i + 1], otherKeyFile: CommandLine.arguments[i + 2])
            return true
        }
        #endif
        if let i = CommandLine.arguments.firstIndex(of: "--protest2"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runProTest2()
                }
            }
            return true
        }
        #if FLIPIC_PRO
        if let i = CommandLine.arguments.firstIndex(of: "--splittest"), i + 2 < CommandLine.arguments.count {
            // --splittest <输出文件夹> <照片文件夹>：切图（Pro）和框放在主体上；只能在测试 bundle id 下跑，最后一行 SPLITTEST end 是汇总
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runSplitTest(outDir: outDir, folder: folder)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--filmtest"), i + 1 < CommandLine.arguments.count {
            // --filmtest <工作文件夹> [RAW 文件夹] [--ui-only]：胶片滤镜的自测，最后一行 FILMTEST checks=N failures=M
            let outDir = CommandLine.arguments[i + 1]
            let raw = i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("-") ? CommandLine.arguments[i + 2] : nil
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runFilmTest(outDir: outDir, rawDir: raw)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--namematchtest"), i + 1 < CommandLine.arguments.count {
            // --namematchtest <工作文件夹>：客户文件名清单匹配（Pro）自测，最后一行 NAMEMATCH summary
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runNameMatchTest(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--luttest"), i + 1 < CommandLine.arguments.count {
            // --luttest <工作文件夹>：自定义 .cube 3D LUT（Pro）自测，最后一行 LUTTEST summary
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCustomLUTTest(outDir: outDir)
            }
            return true
        }
        #endif
        if let i = CommandLine.arguments.firstIndex(of: "--presettest"), i + 1 < CommandLine.arguments.count {
            // --presettest <工作文件夹> [RAW 文件夹]：导出预设的存取、改名模板、批量导出、存储卡回退、管理窗口和菜单，最后一行 PRESETTEST checks=N failures=M
            let outDir = CommandLine.arguments[i + 1]
            let raw = i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("-") ? CommandLine.arguments[i + 2] : nil
            // 定时器回调里跑（不是主队列的块里）：测试里要转运行循环等后台线程回到主队列，在主队列的块里转，回来的块不会执行
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runPresetTest(outDir: outDir, rawDir: raw)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--protest"), i + 3 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            let keyFile = CommandLine.arguments[i + 3]
            for (name, stars) in [("a.jpg", 5), ("b.jpg", 4), ("c.jpg", 4)] {
                _ = Rating.write(stars, to: URL(fileURLWithPath: folder).appendingPathComponent(name))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runProTest(outDir: outDir, keyFile: keyFile)
                }
            }
            return true
        }
        #endif
        if let i = CommandLine.arguments.firstIndex(of: "--xmplabeltest"), i + 1 < CommandLine.arguments.count {
            // --xmplabeltest <工作文件夹>：XMP 颜色标签、序列号脱敏、水印序号自测，最后一行 XMPLABEL summary
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runXmpLabelTest(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--inspecttest"), i + 1 < CommandLine.arguments.count {
            // --inspecttest <工作文件夹>：直方图/过曝警示/焦点峰值/对焦框/EXIF模板改名/外接盘快开自测，最后一行 INSPECT summary
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runInspectTest(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--mismatchtest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runFormatMismatchTest(outDir: outDir)
            }
            return true
        }
        #if FLIPIC_PRO
        if let i = CommandLine.arguments.firstIndex(of: "--pairvtest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { _ in
                WorkbenchPairSwitchTest.run(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--batchexporttest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { _ in
                BatchExportSelectAllTest.run(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--filmstriprottest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let cr3 = (i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("--"))
                ? CommandLine.arguments[i + 2] : nil
            Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { _ in
                FilmstripRotateSelfTest.run(outDir: outDir, cr3Sample: cr3)
            }
            return true
        }
        #endif
        if let i = CommandLine.arguments.firstIndex(of: "--extcachetest"), i + 1 < CommandLine.arguments.count {
            // --extcachetest <工作文件夹>：外接硬盘本机 SSD 持久化缓存与慢盘单通道调度自测，最后一行 EXTCACHE summary
            let outDir = CommandLine.arguments[i + 1]
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runExtCacheTest(outDir: outDir)
            }
            return true
        }
        if let i = CommandLine.arguments.firstIndex(of: "--xhs-shots"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.windowController?.runXhsShots(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--infoshot"), i + 2 < CommandLine.arguments.count {
            // --infoshot <截图路径> <文件夹>：打开照片信息面板截图
            let out = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    let vc = self?.windowController?.contentViewController as? ViewerViewController
                    vc?.toggleInfoPanel(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { vc?.debugCapture(to: out); NSApp.terminate(nil) }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--thumbtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runThumbTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--pantest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runPanTest() }
            }
        } else if CommandLine.arguments.contains("--menutest") {
            // 菜单结构、窗口菜单挂对没有，以及输入框里 ⌘V / ⌘A 是否通过「编辑」菜单生效
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                for top in NSApp.mainMenu?.items ?? [] {
                    let items = (top.submenu?.items ?? []).map { $0.isSeparatorItem ? "|" : $0.title }
                    NSLog("MENU [%@] %@", top.submenu?.title ?? "-", items.joined(separator: " · "))
                }
                NSLog("MENU windowsMenu=%@ helpMenu=%@", NSApp.windowsMenu?.title ?? "nil", NSApp.helpMenu?.title ?? "nil")
                // 默认快捷键不能撞车（实况照片曾经和对比同步撞在 ⇧L 上）
                var seen: [String: ShortcutAction] = [:]
                for a in ShortcutAction.allCases {
                    guard let c = Shortcuts.combo(for: a) else { continue }
                    let k = "\(c.keyCode)-\(c.mods)"
                    if let other = seen[k] { NSLog("MENU DUPLICATE shortcut %@ %@ / %@", c.display, a.rawValue, other.rawValue) }
                    seen[k] = a
                }
                NSLog("MENU shortcuts checked=%d", seen.count)
                // 菜单上实际挂着的组合键也不能重复（新加的菜单项要过这一关）
                var menuKeys: [String: String] = [:]
                func walkKeys(_ menu: NSMenu) {
                    for it in menu.items {
                        if let sub = it.submenu { walkKeys(sub) }
                        guard !it.keyEquivalent.isEmpty else { continue }
                        let mods = it.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift]).rawValue
                        let k = "\(it.keyEquivalent.lowercased())-\(mods)-\(it.keyEquivalent != it.keyEquivalent.lowercased() ? 1 : 0)"
                        if let other = menuKeys[k] { NSLog("MENU DUPLICATE menu key %@ / %@", it.title, other) }
                        menuKeys[k] = it.title
                    }
                }
                if let main = NSApp.mainMenu { walkKeys(main) }
                NSLog("MENU menu keys checked=%d", menuKeys.count)
                if let live = NSApp.mainMenu?.items.compactMap({ $0.submenu?.items.first { $0.action == #selector(ViewerViewController.playLivePhoto(_:)) } }).first {
                    NSLog("MENU playLive key=%@ mods=%lu", live.keyEquivalent, live.keyEquivalentModifierMask.rawValue)
                }
                let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
                let field = NSTextField(frame: NSRect(x: 20, y: 30, width: 280, height: 24))
                w.contentView?.addSubview(field)
                w.makeKeyAndOrderFront(nil)
                w.makeFirstResponder(field)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("FP1-pastetest", forType: .string)
                func cmd(_ c: String, _ code: UInt16) {
                    guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                   windowNumber: w.windowNumber, context: nil, characters: c,
                                                   charactersIgnoringModifiers: c, isARepeat: false, keyCode: code) else { return }
                    NSLog("MENU ⌘%@ handled=%d", c, NSApp.mainMenu?.performKeyEquivalent(with: e) == true ? 1 : 0)
                }
                cmd("v", 9)
                NSLog("MENU field after ⌘V: %@", field.stringValue)
                cmd("a", 0)
                NSLog("MENU selected length after ⌘A: %d", (field.currentEditor()?.selectedRange.length ?? -1))
                NSApp.terminate(nil)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--feedbacktest"), i + 1 < CommandLine.arguments.count {
            // --feedbacktest <截图文件夹>：关于窗口里的入口，反馈窗口空 / 填好 / 发送成功 / 连不上 四种状态；
            // 用 FLIPIC_FEEDBACK_URL 指向本地服务器
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.activeViewer?.showAbout(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let about = NSApp.windows.first { $0.title == L10n.t("menu.about", "关于 Flipic") && $0.isVisible }
                    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
                    if let w = about, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber),
                                                                         [.bestResolution, .boundsIgnoreFraming]),
                       let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/0-about.png") as CFURL,
                                                                  "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, img, nil)
                        CGImageDestinationFinalize(dest)
                    }
                    let entry = about?.contentView.flatMap { v -> NSButton? in
                        func find(_ v: NSView) -> NSButton? {
                            if let b = v as? NSButton, b.action == #selector(AppDelegate.showFeedback(_:)) { return b }
                            return v.subviews.lazy.compactMap(find).first
                        }
                        return find(v)
                    }
                    let menuItem = NSApp.mainMenu?.items.first?.submenu?.items.first { $0.action == #selector(AppDelegate.showFeedback(_:)) }
                    NSLog("FEEDBACK about entry=%@ menu=%@", entry?.title ?? "missing", menuItem?.title ?? "missing")
                    // 用关于窗口里的按钮打开，走真实入口
                    entry?.performClick(nil)
                    FeedbackWindowController.shared.runTest(outDir: outDir) { NSApp.terminate(nil) }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--livetest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runLiveTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--ocrtest"), i + 2 < CommandLine.arguments.count {
            // --ocrtest <输出目录> <文件夹>：图中文字（识别、复制、叠加层对齐、连翻不分析、设置开关）
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runOCRTest(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--wraptest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runWrapTest()
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--deletetest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            let outDir = i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("-") ? CommandLine.arguments[i + 2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runDeleteTest(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--peekkeeptest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runPeekKeepTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--windragtest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runWindowDragTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--pausetest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runPauseTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--hdrtest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runHDRTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--slidestriptest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runSlideStripTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--updatetest"), i + 2 < CommandLine.arguments.count {
            // --updatetest <截图路径> <文件夹>：自动检查关着时不联网；版本比较；有新版时顶部提示；点 × 后这个版本不再提醒
            let shot = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            let d = UserDefaults.standard
            let saved = (d.object(forKey: "autoCheckUpdates"), d.object(forKey: "skippedUpdateVersion"), d.object(forKey: "lastUpdateCheck"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                let vc = self?.windowController?.contentViewController as? ViewerViewController
                NSLog("UPD compare 0.6.10>0.6.9=%d 0.6.2>0.6.2=%d 1.0>0.9.9=%d", UpdateChecker.isNewer("0.6.10", than: "0.6.9") ? 1 : 0,
                      UpdateChecker.isNewer("0.6.2", than: "0.6.2") ? 1 : 0, UpdateChecker.isNewer("1.0", than: "0.9.9") ? 1 : 0)
                UpdateChecker.autoCheck = false
                d.removeObject(forKey: "lastUpdateCheck")
                var calledWhileOff = false
                UpdateChecker.checkIfDue { _ in calledWhileOff = true }
                UpdateChecker.check { result in
                    var tag = "failed"
                    if case .newer(let r) = result { tag = "newer " + r.version; vc?.showUpdateBanner(r) }
                    if case .upToDate(let v) = result { tag = "upToDate " + v }
                    NSLog("UPD check current=%@ result=%@ lastCheckSet=%d", UpdateChecker.currentVersion, tag, d.object(forKey: "lastUpdateCheck") != nil ? 1 : 0)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        NSLog("UPD banner visible=%d autoOffCalled=%d", vc?.debugUpdateBannerVisible == true ? 1 : 0, calledWhileOff ? 1 : 0)
                        vc?.debugCapture(to: shot)
                        vc?.debugSkipUpdate()
                        UpdateChecker.autoCheck = true
                        d.removeObject(forKey: "lastUpdateCheck")
                        var calledAfterSkip = false
                        UpdateChecker.checkIfDue { _ in calledAfterSkip = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            NSLog("UPD after skip skipped=%@ bannerVisible=%d promptedAgain=%d", UpdateChecker.skippedVersion ?? "-",
                                  vc?.debugUpdateBannerVisible == true ? 1 : 0, calledAfterSkip ? 1 : 0)
                            for (k, v) in [("autoCheckUpdates", saved.0), ("skippedUpdateVersion", saved.1), ("lastUpdateCheck", saved.2)] {
                                if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) }
                            }
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--fadeseq"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runFadeSequence(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--slidefadetest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runSlideFadeTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--ratingshot"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runRatingShot(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cmdwtest"), i + 1 < CommandLine.arguments.count {
            // --cmdwtest <文件夹>：⌘W 先回开始页，再按才关窗口
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let wc = self.windowController, let w = wc.window,
                      let vc = wc.contentViewController as? ViewerViewController else { return }
                wc.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    let item = NSMenuItem(title: "", action: #selector(ViewerViewController.closePhotosOrWindow(_:)), keyEquivalent: "")
                    _ = vc.validateMenuItem(item)
                    NSLog("CMDW before: empty=%d visible=%d menu=%@", vc.isEmpty ? 1 : 0, w.isVisible ? 1 : 0, item.title)
                    vc.closePhotosOrWindow(nil)
                    _ = vc.validateMenuItem(item)
                    NSLog("CMDW after 1st: empty=%d visible=%d title=%@ menu=%@", vc.isEmpty ? 1 : 0, w.isVisible ? 1 : 0, w.title, item.title)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    vc.debugCapture(to: NSTemporaryDirectory() + "cmdw.png")
                    vc.closePhotosOrWindow(nil)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        NSLog("CMDW after 2nd: visible=%d", w.isVisible ? 1 : 0)
                        NSApp.terminate(nil)
                    }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--fstest"), i + 2 < CommandLine.arguments.count {
            // --fstest <输出文件夹> <照片>：全屏时磨砂玻璃换成窗口内的中性深灰
            let outDir = CommandLine.arguments[i + 1], file = URL(fileURLWithPath: CommandLine.arguments[i + 2])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let wc = self.windowController, let w = wc.window else { return }
                wc.open(file)
                NSApp.activate(ignoringOtherApps: true)
                w.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    NSLog("FS start full=%d opaque=%d", w.styleMask.contains(.fullScreen) ? 1 : 0, w.isOpaque ? 1 : 0)
                    w.toggleFullScreen(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        NSLog("FS full=%d opaque=%d", w.styleMask.contains(.fullScreen) ? 1 : 0, w.isOpaque ? 1 : 0)
                        (wc.contentViewController as? ViewerViewController)?.debugCapture(to: "\(outDir)/fullscreen.png")
                        w.toggleFullScreen(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            NSLog("FS after exit full=%d opaque=%d", w.styleMask.contains(.fullScreen) ? 1 : 0, w.isOpaque ? 1 : 0)
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--closetest"), i + 2 < CommandLine.arguments.count {
            // --closetest <照片1> <照片2>：关掉最后一个窗口后是否留在后台、再打开照片能不能新开窗口、窗口位置记不记得
            let a = URL(fileURLWithPath: CommandLine.arguments[i + 1]), b = URL(fileURLWithPath: CommandLine.arguments[i + 2])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                self.windowController?.open(a)
                let w = self.windowController?.window
                w?.setFrameOrigin(NSPoint(x: 123, y: 234))
                NSLog("CLOSE opened, frame=%@ keepRunning=%d", NSStringFromRect(w?.frame ?? .zero), Self.keepRunning ? 1 : 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    w?.performClose(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        NSLog("CLOSE after close: running=1 visibleWindows=%d", NSApp.windows.filter { $0.isVisible && $0.windowController is ViewerWindowController }.count)
                        NSLog("CLOSE saved=%@", UserDefaults.standard.string(forKey: "NSWindow Frame PixDeckMainWindow") ?? "-")
                        self.application(NSApp, open: [a, b])
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            let ws = NSApp.windows.filter { $0.isVisible && $0.windowController is ViewerWindowController }
                            NSLog("CLOSE reopened two: visibleWindows=%d titles=%@ firstOrigin=%@", ws.count, ws.map(\.title).joined(separator: ","),
                                  NSStringFromPoint(self.controllers.first?.window?.frame.origin ?? .zero))
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--pintest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runPinTest(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--exporttest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runExportTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--zoomkeytest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runZoomKeyTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--rawtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runRawTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--pickednavtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runPickedNavTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--maptest"), i + 2 < CommandLine.arguments.count {
            // --maptest <输出文件夹> <一张 JPEG>：信息面板位置小地图的自测（假的地图提供者，MAPTEST_LIVE=1 时用真的），最后一行 MAPTEST summary
            let outDir = CommandLine.arguments[i + 1], photo = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runMapTest(outDir: outDir, photo: photo)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--infopaneltest"), i + 2 < CommandLine.arguments.count {
            // --infopaneltest <截图文件夹> <照片文件夹>：每张照片的信息面板在「常用」「全部」两级各截一张（诊断用）
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runInfoShot(outDir: outDir, folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--rawrotatetest"), i + 2 < CommandLine.arguments.count {
            // --rawrotatetest <工作文件夹> <RAW 文件夹>：RAW 无损转向（系统认识 / 不认识两条路径），最后一行 RAWROTATE checks=N failures=M
            RawRotateSelfTest.run(workDir: CommandLine.arguments[i + 1], rawDir: CommandLine.arguments[i + 2])
        } else if let i = CommandLine.arguments.firstIndex(of: "--tagtest"), i + 2 < CommandLine.arguments.count {
            // --tagtest <工作文件夹> <照片文件夹>：访达颜色标签、复制文件名的自测，打 TAGTEST 行，最后一行是汇总
            let outDir = CommandLine.arguments[i + 1], photos = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runTagTest(outDir: outDir, photos: photos)
            }
        } else if CommandLine.arguments.contains("--updatestattest") {
            MainActor.assumeIsolated { UpdateStatSelfTest.run() }
        } else if let i = CommandLine.arguments.firstIndex(of: "--exportopttest"), i + 1 < CommandLine.arguments.count {
            // --exportopttest <工作文件夹> [RAW 文件]：导出选项（元数据、长边、大小限制、sRGB、批量转换）的自测，最后一行 EXPORTTEST summary
            let outDir = CommandLine.arguments[i + 1]
            let raw = i + 2 < CommandLine.arguments.count && !CommandLine.arguments[i + 2].hasPrefix("-") ? CommandLine.arguments[i + 2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runExportOptionsTest(outDir: outDir, raw: raw)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--watermarktest"), i + 1 < CommandLine.arguments.count {
            // --watermarktest <工作文件夹> [--ui-only]：导出水印的自测，最后一行 WATERMARKTEST checks=N failures=M
            let outDir = CommandLine.arguments[i + 1]
            // 定时器回调里跑（不是主队列的块里）：测试里要转运行循环等后台线程回到主队列，在主队列的块里转，回来的块不会执行
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runWatermarkTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--fillshot"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], dir = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runFillShot(outDir: outDir, folderPath: dir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--docktest"), i + 2 < CommandLine.arguments.count {
            // --docktest <工作文件夹> <照片文件夹>：照片信息贴边、照片铺满窗口的截图和检查，最后一行 DOCK summary
            let outDir = CommandLine.arguments[i + 1], dir = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runDockTest(outDir: outDir, folderPath: dir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--peekfullscreentest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runPeekFullScreenTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--findersorttest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runFinderSortTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--sortaddedtest"), i + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runSortAddedTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--defaultprompttest"), i + 1 < CommandLine.arguments.count {
            // --defaultprompttest <工作文件夹>：「设为默认」提示条的出现规则、菜单项和快捷键，不改系统默认。最后一行 DEFAULTPROMPT summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.runDefaultPromptTest(outDir: outDir) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--keyclosetest"), i + 1 < CommandLine.arguments.count {
            // --keyclosetest <工作文件夹>：⌘W、⌃Z、⌘Z 之后窗口去哪了，最后一行 KEYCLOSE summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.runKeyCloseTest(outDir: outDir) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--bordertest"), i + 1 < CommandLine.arguments.count {
            // --bordertest <工作文件夹>：加边框（比例、颜色、尺寸、元数据、预览截图），最后一行 BORDER summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runBorderTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cropsizetest"), i + 1 < CommandLine.arguments.count {
            // --cropsizetest <工作文件夹>：保存修改时选尺寸（长边、自定义、不放大、缩小只能另存），最后一行 CROPSIZE summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCropSizeTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--foldersynctest"), i + 1 < CommandLine.arguments.count {
            // --foldersynctest <工作文件夹>：列不出目录时正在看的照片不被拿掉，最后一行 FOLDERSYNC summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runFolderSyncTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--videotest"), i + 1 < CommandLine.arguments.count {
            // --videotest <工作文件夹> [perf|perfonly]：视频封面不在播放时露出来、大疆 / GoPro / 索尼附属文件跟着视频走、播放流畅度，最后一行 VIDEOTEST summary
            let outDir = CommandLine.arguments[i + 1]
            let extra = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : ""
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?
                    .runVideoSelfTest(outDir: outDir, perfOnly: extra == "perfonly", withPerf: extra == "perf")
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--zonetest"), i + 1 < CommandLine.arguments.count {
            // --zonetest <工作文件夹>：控件按鼠标所在区域出现、按键不叫出控件，最后一行 ZONE summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runZoneTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--hwheeltest"), i + 1 < CommandLine.arguments.count {
            // --hwheeltest <工作文件夹>：鼠标横向滚轮 / 侧键翻页自测，最后一行 HWHEEL summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runHWheelTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cardmarktest"), i + 1 < CommandLine.arguments.count {
            // --cardmarktest <工作文件夹>：存储卡标记不写卡的自测（用 hdiutil 磁盘映像），最后一行 CARDTEST summary
            let outDir = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCardMarkTest(outDir: outDir)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--translationtest"), i + 2 < CommandLine.arguments.count {
            // --translationtest <截图文件夹> <照片文件夹>：照片说明的翻译从按钮到译文走一遍（诊断用）
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runTranslationTest(outDir: outDir, folder: folder)
            }
        } else if CommandLine.arguments.contains("--cropgeomtest") {
            // --cropgeomtest：裁剪框几何的纯计算检查，不开窗口，打完日志就退出
            CropSelfTest.runGeometry()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--croptest"), i + 2 < CommandLine.arguments.count {
            // --croptest <输出文件夹> <照片文件夹>：裁剪与拉直从界面到存盘走一遍（会改动照片文件夹里的文件）
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCropTest(outDir: outDir, folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cropratiotest"), i + 2 < CommandLine.arguments.count {
            // --cropratiotest <输出文件夹> <照片文件夹>：新增比例和自定义比例（照片文件夹里放 land.jpg、port.jpg，只另存副本）
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCropRatioTest(outDir: outDir, folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cropspeedtest"), i + 2 < CommandLine.arguments.count {
            // --cropspeedtest <工作文件夹> <照片文件夹>：裁剪后覆盖保存的耗时（照片文件夹里的文件会被改动，要用副本）
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCropSpeedTest(outDir: outDir, folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cropquittest"), i + 1 < CommandLine.arguments.count {
            // --cropquittest <照片文件夹>：裁剪覆盖保存写盘期间退出，要等写完（会改动照片文件夹里的文件）
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                (self?.windowController?.contentViewController as? ViewerViewController)?.runCropQuitTest(folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--straightentest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runStraightenTest(outDir: outDir, folder: folder) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--pngtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1], folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runPNGTest(outDir: outDir, folder: folder) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--comparetest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runCompareTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--marktest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runMarkTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--multiselecttest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runMultiSelectTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--startoggletest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runStarToggleTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--ratingtest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runRatingTest() }
            }
        } else if CommandLine.arguments.contains("--defaulttest") {
            // 设为默认看图：改之前、改之后各记一次，最后把这些格式改回「预览」
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSLog("DEFAULT before isDefault=%d current=%@", DefaultViewer.isDefault ? 1 : 0, DefaultViewer.currentName)
                DefaultViewer.make {
                    let flipic = DefaultViewer.types.filter(DefaultViewer.isFlipic).count
                    NSLog("DEFAULT after isDefault=%d types=%d/%d", DefaultViewer.isDefault ? 1 : 0, flipic, DefaultViewer.types.count)
                    let preview = URL(fileURLWithPath: "/System/Applications/Preview.app")
                    let g = DispatchGroup()
                    for t in DefaultViewer.types { g.enter(); NSWorkspace.shared.setDefaultApplication(at: preview, toOpen: t) { _ in g.leave() } }
                    g.notify(queue: .main) {
                        NSLog("DEFAULT restored current=%@", DefaultViewer.currentName)
                        NSApp.terminate(nil)
                    }
                }
            }
        } else if CommandLine.arguments.contains("--hotkeytest") {
            // 全局快捷键：从系统层面发两次 ⌃⌥⌘P，第一次应收起，第二次应回到最前面
            let saved = Shortcuts.combo(for: .toggleApp)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                Shortcuts.set(KeyCombo(keyCode: 35, mods: [.control, .option, .command], chars: "p"), for: .toggleApp)
                NSLog("HOTKEY registered=%d active=%d hidden=%d", HotKey.isRegistered ? 1 : 0, NSApp.isActive ? 1 : 0, NSApp.isHidden ? 1 : 0)
                func post() {
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: nil, virtualKey: 35, keyDown: down)
                        e?.flags = [.maskControl, .maskAlternate, .maskCommand]
                        e?.post(tap: .cghidEventTap)
                    }
                }
                post()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    NSLog("HOTKEY after 1st press active=%d hidden=%d", NSApp.isActive ? 1 : 0, NSApp.isHidden ? 1 : 0)
                    post()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        NSLog("HOTKEY after 2nd press active=%d hidden=%d windowVisible=%d", NSApp.isActive ? 1 : 0, NSApp.isHidden ? 1 : 0,
                              self.windowController?.window?.isVisible == true ? 1 : 0)
                        Shortcuts.set(saved, for: .toggleApp)
                        NSLog("HOTKEY restored registered=%d", HotKey.isRegistered ? 1 : 0)
                        NSApp.terminate(nil)
                    }
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--settingstest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runSettingsTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--esctest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runEscTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--hudtest"), i + 2 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runHUDTest(outDir: outDir) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--zoomtest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.windowController?.runZoomFadeTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--slidetest"), i + 2 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            let app = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.windowController?.runSlideAndEditorTest(appPath: app) }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--wheeltest"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.windowController?.runWheelTest() }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--cleanup-shot"), i + 2 < CommandLine.arguments.count {
            // --cleanup-shot <输出目录> <文件夹>
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.windowController?.runCleanupTest(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--thumbmenutest"), i + 1 < CommandLine.arguments.count {
            // --thumbmenutest <工作文件夹>：缩略图右键菜单（选区规则、编辑 / 打开方式作用于多选、超过 20 张先确认），最后一行 THUMBMENU checks=N failures=M
            let work = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                ViewerViewController.makeThumbMenuPhotos(workDir: work)
                self?.windowController?.open(URL(fileURLWithPath: work + "/photos"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runThumbMenuTest(workDir: work)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--peekpagingtest"), i + 1 < CommandLine.arguments.count {
            // --peekpagingtest <工作文件夹>：贴合预览里横竖图来回翻页，窗口和照片尺寸不能越翻越小，最后一行 PEEKTEST checks=N failures=M
            let work = CommandLine.arguments[i + 1]
            let realFolder: String? = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                if let realFolder {
                    self?.windowController?.open(URL(fileURLWithPath: realFolder + "/hebei-S3.jpg"))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        (self?.windowController?.contentViewController as? ViewerViewController)?.runPeekPagingRealTest(workDir: work)
                    }
                    return
                }
                ViewerViewController.makePeekPagingPhotos(workDir: work)
                self?.windowController?.open(URL(fileURLWithPath: work + "/photos/01-land.jpg"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    (self?.windowController?.contentViewController as? ViewerViewController)?.runPeekPagingTest(workDir: work)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--peektest"), i + 2 < CommandLine.arguments.count {
            // --peektest <输出目录> <文件夹>
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.windowController?.runPeekTest(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--shot-browse"), i + 2 < CommandLine.arguments.count {
            // --shot-browse <输出目录> <文件夹>
            let outDir = CommandLine.arguments[i + 1]
            let folder = CommandLine.arguments[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.open(URL(fileURLWithPath: folder))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.windowController?.runBrowseShots(outDir: outDir)
                }
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--bench"), i + 1 < CommandLine.arguments.count {
            let folder = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.windowController?.runBench(folder: folder)
            }
        } else if let i = CommandLine.arguments.firstIndex(of: "--shot"), i + 1 < CommandLine.arguments.count {
            // --shot 模式：跳过默认参数解析（避免弹出打开面板），按编排加载指定文件夹
            let outDir = CommandLine.arguments[i + 1]
            let folder = i + 2 < CommandLine.arguments.count ? CommandLine.arguments[i + 2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                if let folder, FileManager.default.fileExists(atPath: folder) {
                    self?.windowController?.open(URL(fileURLWithPath: folder))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.windowController?.runShotSequence(outDir: outDir)
            }
        } else {
            return false
        }
        return true
    }
    #endif

    @MainActor func applicationDidBecomeActive(_ notification: Notification) {
        cleanupBackgroundScanner?.activated()
        guard searchIndexMaintenance != nil else { return }
        if let lastSearchIndexMaintenance,
           ProcessInfo.processInfo.systemUptime - lastSearchIndexMaintenance < 60 { return }
        maintainSearchIndex()
    }

    func applicationWillTerminate(_ notification: Notification) {
        searchIndexMaintenance?.invalidate()
    }

    private func startSearchIndexMaintenance() {
        guard !QuietTest.on else { return }
        maintainSearchIndex()
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.maintainSearchIndex() }
        }
        timer.tolerance = 60
        searchIndexMaintenance = timer
    }

    private func maintainSearchIndex() {
        guard !maintainingSearchIndex else { return }
        maintainingSearchIndex = true
        lastSearchIndexMaintenance = ProcessInfo.processInfo.systemUptime
        Task { @MainActor [weak self] in
            defer { self?.maintainingSearchIndex = false }
            do {
                try await PhotoSearchIndex.shared.maintain()
            } catch {
                let failure = error as NSError
                NSLog("Search index maintenance failed (%@ %ld)", failure.domain, failure.code)
            }
        }
    }

    /// 从访达打开：空窗口直接用；已经在看照片时开新窗口（选中几张一起打开就是几个窗口，太多只开第一张）
    func application(_ application: NSApplication, open urls: [URL]) {
        #if FLIPIC_PRO
        for l in urls where l.scheme == "epicz" { _ = License.handle(url: l) }
        #endif
        // 激活链接不是文件
        let urls = urls.filter { $0.isFileURL }
        guard let first = urls.first else { return }
        guard launched || windowController != nil else {
            pendingURLs += urls
            return
        }
        // 访达里多选同一个文件夹的几张一起打开：一个窗口，选中这几张，← → 只在它们之间翻
        let files = urls.filter { !$0.hasDirectoryPath && !((try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false) }
        if files.count > 1, files.count == urls.count,
           Set(files.map { $0.deletingLastPathComponent().standardizedFileURL.path }).count == 1 {
            let wc: ViewerWindowController
            if let active = activeController, active.window?.isVisible == true,
               !Self.openInNewWindow || active.contentViewController is ViewerViewController {
                wc = active
            } else {
                wc = newViewerWindow()
            }
            wc.showWindow(nil)
            wc.open(urls: files)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let batch = urls.count <= 6 ? urls : [first]
        for url in batch {
            if let wc = activeController, wc.window?.isVisible == true,
               wc.isEmptyFolderViewer {
                wc.showWindow(nil)
                wc.open(url)
            } else if Self.openInNewWindow || activeController?.window?.isVisible != true {
                // 窗口都关了（留在后台时）也走这里，新开一个
                newViewerWindow().open(url)
            } else {
                activeController?.showWindow(nil)
                activeController?.open(url)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === recentMenu { populateRecentMenu(); return }
        let context = ViewerCommandContext()
        if menu === fileMenu {
            if let deliveryMenu { DeliveryFolder.populate(deliveryMenu) }
            let content = context.labels
            let inLibrary = content is SystemPhotoLibraryViewController
            let editing = (content as? ViewerCommandHandling)?.usesEditShortcuts == true
            for item in menu.items {
                guard let selector = item.action, let action = Self.shortcutMenuActions[selector],
                      action == .saveRotation || action == .exportAs else { continue }
                let binding = Shortcuts.combo(for: Shortcuts.contextual(action, editing: editing))
                item.keyEquivalent = binding?.isMenuCombo == true ? binding?.menuKey ?? "" : ""
                item.keyEquivalentModifierMask = binding?.modifiers ?? []
            }
            menu.items.first { $0.action == #selector(ViewerViewController.saveRotation(_:)) }?.title = inLibrary
                ? SystemPhotoLibraryEditView.saveTitle : L10n.t("menu.saveRotation", "保存修改")
            for action in [#selector(SystemPhotoLibraryViewController.createEditedPhoto(_:)), #selector(SystemPhotoLibraryViewController.revertEditedPhoto(_:))] {
                menu.items.first { $0.action == action }?.isHidden = !inLibrary
            }
            return
        }
        if menu === photoMenu {
            let photos = context.labels as? SystemPhotoLibraryViewController
            let picks = photos?.browsingPicks
            for item in menu.items {
                switch item.identifier?.rawValue {
                case "menu.mark", "menu.tags": item.isHidden = photos != nil
                case "menu.tagFilter": item.isHidden = picks?.hasColors == false
                case "menu.markedOnly": item.isHidden = picks?.hasPicks == false
                default: break
                }
            }
            if let rating = menu.items.first(where: { $0.identifier == LibraryPickMenu.ratingIdentifier }) {
                LibraryPickMenu.describe(rating, title: LibraryPickMenu.ratingTitle, reason: photos?.ratingUnavailableReason(for: rating))
            }
            return
        }
        if menu === sortMenu {
            let inLibrary = context.labels is SystemPhotoLibraryViewController
            menu.items.first { $0.action == #selector(ViewerViewController.toggleSortReversed(_:)) }?.title =
                inLibrary ? L10n.t("photoLibrary.reverseOrder", "反向排序") : L10n.t("sort.descending", "倒序")
            for item in menu.items where item.action == #selector(ViewerViewController.setSortKey(_:)) {
                if item.tag == -1 {
                    item.title = inLibrary ? L10n.t("photoLibrary.sortOrder", "图库默认顺序") : L10n.t("sort.finder", "跟随访达")
                } else {
                    item.isHidden = inLibrary && ![SortKey.name, .captureDate, .modified].contains { $0.rawValue == item.tag }
                }
            }
            return
        }
        // 「打开方式」子菜单每次展开时按当前照片现列可用的软件
        guard context.canOpenWith else { menu.removeAllItems(); return }
        if let library = context.photos {
            library.populateOpenWithMenu(menu)
            return
        }
        guard let viewer = context.folder else {
            menu.removeAllItems()
            return
        }
        viewer.populateOpenWithMenu(menu)
    }

    // MARK: - 最近打开

    /// 「文件 › 最近打开」：系统记下的最近打开过的文件夹，点一下在当前窗口打开
    private let recentMenu = NSMenu()
    private weak var fileMenu: NSMenu?
    private weak var deliveryMenu: NSMenu?
    private weak var photoMenu: NSMenu?
    private weak var sortMenu: NSMenu?

    private func populateRecentMenu() {
        recentMenu.removeAllItems()
        let urls = Recents.folders
        for u in urls {
            let it = NSMenuItem(title: u.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = u
            it.toolTip = u.path
            it.image = NSWorkspace.shared.icon(forFile: u.path)
            it.image?.size = NSSize(width: 16, height: 16)
            recentMenu.addItem(it)
        }
        if !Recents.enabled {
            let off = NSMenuItem(title: L10n.t("menu.recentOff", "已在设置里关闭"), action: nil, keyEquivalent: "")
            off.isEnabled = false
            recentMenu.addItem(off)
            return
        }
        if !urls.isEmpty { recentMenu.addItem(.separator()) }
        let clear = NSMenuItem(title: L10n.t("menu.clearRecent", "清除菜单"), action: urls.isEmpty ? nil : #selector(clearRecent(_:)), keyEquivalent: "")
        clear.target = self
        recentMenu.addItem(clear)
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let u = sender.representedObject as? URL else { return }
        application(NSApp, open: [u])
    }

    @objc private func clearRecent(_ sender: Any?) {
        NSDocumentController.shared.clearRecentDocuments(nil)
        NotificationCenter.default.post(name: Recents.didChange, object: nil)
    }

    @MainActor private static var pendingWrites: [(DispatchGroup, String)] {
        [(ViewerViewController.folderWrites, L10n.t("guide.folder", "文件夹")),
         (SystemPhotoLibraryEditing.writes, L10n.t("guide.library", "系统照片图库")),
         (LibraryFilePromise.writes, L10n.t("msg.exporting", "正在导出…")),
         (Trash.writes, L10n.t("trashbrowse.title", "废纸篓里的照片"))]
    }

    @MainActor static func updateBlocker(in app: NSApplication) -> AppUpdate.Blocker? {
        func writing(_ name: String) -> AppUpdate.Blocker {
            .init(reason: L10n.f("update.writing", "请等待写入完成（%@）。", name), resolve: nil)
        }
        if CleanupMutation.busy {
            let owner = app.windows.compactMap { $0.windowController as? CleanupWindowController }.first { $0.mutation.isBusy }
            return .init(reason: writing(L10n.t("menu.cleanup", "清理模式")).reason,
                         resolve: owner.map { controller in { [weak controller] _ in controller?.present() } })
        }
        if Straighten.hasActiveSave { return writing(L10n.t("rot.bar.straighten", "校正")) }
        if let write = pendingWrites.first(where: { $0.0.wait(timeout: .now()) == .timedOut }) {
            return writing(write.1)
        }
        return draftBlocker(in: app, updating: true)
    }

    @MainActor private static func draftBlocker(in app: NSApplication, updating: Bool) -> AppUpdate.Blocker? {
        func reveal(_ window: NSWindow) {
            var front = window
            while let child = front.attachedSheet { front = child }
            window.makeKeyAndOrderFront(nil)
            if front !== window { front.makeKeyAndOrderFront(nil) }
        }
        for window in app.windows {
            let title = window.title.isEmpty ? AppInfo.name : window.title
            func reason() -> String { L10n.f("update.draft", "请先处理「%@」中未保存的修改。", title) }
            if let editor = window.windowController as? WatermarkEditor, editor.hasChanges {
                return .init(reason: reason()) { [weak editor, weak window] proceed in
                    guard let window, let editor, window.windowController === editor, editor.hasChanges else {
                        proceed()
                        return
                    }
                    reveal(window)
                    editor.confirmClose(then: proceed)
                }
            }
            guard let viewer = window.contentViewController as? ViewerCommandHandling else { continue }
            if updating, let folder = viewer as? ViewerViewController, folder.protectsUpdateDraft {
                return .init(reason: reason()) { [weak folder, weak window] proceed in
                    guard let window, let folder, window.contentViewController === folder, folder.protectsUpdateDraft else {
                        proceed()
                        return
                    }
                    reveal(window)
                    folder.resolveUpdateDraft(proceed)
                }
            }
            guard viewer.protectsEditDraft else { continue }
            return .init(reason: reason()) { [weak viewer, weak window] proceed in
                guard let window, let viewer, window.contentViewController === viewer, viewer.protectsEditDraft else {
                    proceed()
                    return
                }
                reveal(window)
                viewer.requestQuit(proceed)
            }
        }
        return nil
    }

    @MainActor private func resolveDraftBeforeQuit(_ app: NSApplication) -> Bool {
        guard let blocker = Self.draftBlocker(in: app, updating: AppUpdate.inProgress) else { return true }
        DispatchQueue.main.async { [weak self] in
            guard self != nil else { return }
            blocker.resolve? { DispatchQueue.main.async { app.terminate(nil) } }
        }
        return false
    }

    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        checkTermination(sender) { sender.reply(toApplicationShouldTerminate: $0) }
    }

    @MainActor func checkTermination(_ sender: NSApplication, reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard !AppUpdate.deferQuitForConfirmation() else { return .terminateCancel }
        guard !CleanupMutation.busy else { AppUpdate.quitDeclined(); return .terminateCancel }
        // Include time spent queued before rendering and delivering results to the UI.
        let writes = Self.pendingWrites.map(\.0)
        guard Straighten.hasActiveSave || writes.contains(where: { $0.wait(timeout: .now()) == .timedOut }) else {
            if resolveDraftBeforeQuit(sender) {
                if waitForCleanupBeforeQuit(reply) {
                    AppUpdate.quitDeferred()
                    return .terminateLater
                }
                return .terminateNow
            }
            AppUpdate.quitDeclined()
            return .terminateCancel
        }
        AppUpdate.quitDeferred()
        let pending = DispatchGroup()
        for group in writes {
            pending.enter()
            group.notify(queue: .main) { pending.leave() }
        }
        pending.enter()
        Straighten.whenSavesDone { pending.leave() }
        pending.notify(queue: .main) {
            let idle = !CleanupMutation.busy && !Straighten.hasActiveSave && writes.allSatisfy { $0.wait(timeout: .now()) == .success }
            // The update may have finished downloading while a file was being saved.
            let allow = idle && !AppUpdate.deferQuitForConfirmation() && self.resolveDraftBeforeQuit(sender)
            if !allow { AppUpdate.quitDeclined(); reply(false) }
            else if !self.waitForCleanupBeforeQuit(reply) { reply(true) }
        }
        return .terminateLater
    }

    @MainActor private func waitForCleanupBeforeQuit(_ reply: @escaping (Bool) -> Void) -> Bool {
        cleanupBackgroundScanner?.finishBeforeTermination { reply(true) } == true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !Self.keepRunning else { return false }
        guard LibraryFilePromise.outstandingDrags.wait(timeout: .now()) == .timedOut else { return true }
        // The recipient may ask for an accepted drop after the source window has closed.
        LibraryFilePromise.outstandingDrags.notify(queue: .main) {
            guard !Self.keepRunning, !sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
            sender.terminate(nil)
        }
        return false
    }

    /// ⌘W 落到这里说明前面不是看图窗口（设置、关于等），直接关掉那个窗口；看图窗口由 ViewerViewController 先接
    @objc func closePhotosOrWindow(_ sender: Any?) {
        NSApp.keyWindow?.performClose(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let review = sender.windows.compactMap({ $0.windowController as? CleanupWindowController })
            .filter({ $0.window?.isMiniaturized == true }).max(by: { $0.minimizedAt < $1.minimizedAt }) {
            review.present()
            return false
        }
        if !flag { newViewerWindow().openFolderPanel() }
        return true
    }

    // MARK: - 菜单栏

    /// 可自定义快捷键对应的菜单项
    private static let shortcutMenuActions: [Selector: ShortcutAction] = [
        #selector(ViewerViewController.navigateBackward(_:)): .prev,
        #selector(ViewerViewController.navigateForward(_:)): .next,
        #selector(ViewerViewController.goFirst(_:)): .first,
        #selector(ViewerViewController.goLast(_:)): .last,
        #selector(ViewerViewController.rotateCW(_:)): .rotateCW,
        #selector(ViewerViewController.rotateCCW(_:)): .rotateCCW,
        #selector(ViewerViewController.straighten(_:)): .straighten,
        #selector(ViewerViewController.addBorder(_:)): .border,
        #selector(ViewerViewController.toggleHistogram(_:)): .histogram,
        #selector(ViewerViewController.toggleClipping(_:)): .clipping,
        #selector(ViewerViewController.toggleFocusPeaking(_:)): .focusPeaking,
        #selector(ViewerViewController.toggleAFPoint(_:)): .afPoint,
        #selector(ViewerViewController.zoomToEye(_:)): .zoomEye,
        #selector(ViewerViewController.toggleInfoPanel(_:)): .info,
        #selector(ViewerViewController.toggleInfoLevel(_:)): .infoLevel,
        #selector(ViewerViewController.toggleFilmstrip(_:)): .filmstrip,
        #selector(ViewerViewController.toggleThumbnailGallery(_:)): .thumbnailGallery,
        #selector(ViewerViewController.toggleLUTPanel(_:)): .lutPanel,
        #selector(ViewerViewController.toggleSlideshow(_:)): .slideshow,
        #selector(ViewerViewController.revealInFinder(_:)): .reveal,
        #selector(ViewerViewController.openInEditor(_:)): .edit,
        #selector(ViewerViewController.renameCurrent(_:)): .rename,
        #selector(ViewerViewController.saveRotation(_:)): .saveRotation,
        #selector(ViewerViewController.exportAs(_:)): .exportAs,
        #selector(ViewerViewController.exportWithWatermark(_:)): .exportWatermarked,
        #selector(ViewerViewController.exportToFolder(_:)): .exportFolder,
        #selector(ViewerViewController.showExportPresets(_:)): .exportPresets,
        #selector(ViewerViewController.trashCurrent(_:)): .trash,
        #selector(ViewerViewController.batchConvert(_:)): .batchConvert,
        #selector(ViewerViewController.batchRename(_:)): .batchRename,
        #selector(ViewerViewController.toggleCleanup(_:)): .cleanup,
        #selector(ViewerViewController.setWallpaper(_:)): .wallpaper,
        #selector(ViewerViewController.togglePinned(_:)): .pinWindow,
        #selector(ViewerViewController.shareCurrent(_:)): .share,
        #selector(ViewerViewController.playLivePhoto(_:)): .playLive,
        #selector(SystemPhotoLibraryViewController.toggleVideoPlayback(_:)): .playVideo,
        #selector(ViewerViewController.toggleRawJPEGMerge(_:)): .mergePairs,
        #selector(ViewerViewController.switchRawJPEGMember(_:)): .switchPair,
        #selector(ViewerViewController.toggleCompare(_:)): .compare,
        #selector(ViewerViewController.toggleCompare4(_:)): .compare4,
        #selector(ViewerViewController.toggleCompareSync(_:)): .compareSync,
        #selector(ViewerViewController.toggleBeforeAfter(_:)): .beforeAfter,
        #selector(ViewerViewController.copyAllText(_:)): .copyText,
        #selector(ViewerViewController.showPhotoSearch(_:)): .photoSearch,
    ]
    /// App 菜单里的「设为默认看图软件」：App Store 版改不了默认打开方式，没有这一项
    private static let appMenuActions: [Selector: ShortcutAction] = [
        #selector(AppDelegate.makeDefaultViewer(_:)): .makeDefaultViewer,
    ]
    private static func appMenuAction(_ sel: Selector) -> ShortcutAction? {
        #if !FLIPIC_PRO
        if sel == #selector(showProjectDesk(_:)) { return .workbench }
        if sel == #selector(ViewerViewController.copyByRating(_:)) { return .splitByRating }
        #endif
        return appMenuActions[sel]
    }
    #if FLIPIC_PRO
    private static let proMenuActions: [Selector: ShortcutAction] = [
        #selector(ViewerViewController.splitByRating(_:)): .splitByRating,
        #selector(AppDelegate.showWorkbench(_:)): .workbench,
        #selector(ViewerViewController.searchContent(_:)): .searchContent,
        #selector(ViewerViewController.toggleFilmPanel(_:)): .filmPanel,
        #selector(ViewerViewController.toggleFilm(_:)): .filmToggle,
        #selector(ViewerViewController.filmPrevious(_:)): .filmPrev,
        #selector(ViewerViewController.filmNext(_:)): .filmNext,
    ]
    #endif

    // MARK: - 检查更新

    private var checkingManually = false

    @MainActor func beginUpdate(_ release: UpdateChecker.Release, start: ((UpdateChecker.Release) -> Bool)? = nil) {
        guard start?(release) ?? AppUpdate.start(release) else { return }
        for controller in controllers {
            (controller.contentViewController as? ViewerViewController)?.dismissUpdateBanner(for: release.version)
        }
    }

    /// 打开了自动检查才会联网；启动几秒后再查，不和打开图片抢时间
    private func scheduleAutoUpdateCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard self?.checkingManually == false else { return }
            UpdateChecker.checkIfDue { release in
                guard self?.checkingManually == false, !AppUpdate.inProgress else { return }
                self?.activeViewer?.showUpdateBanner(release)
            }
        }
    }

    @MainActor @objc func checkForUpdates(_ sender: Any?) {
        guard !checkingManually, !AppUpdate.focusCurrent() else { return }
        checkingManually = true
        UpdateChecker.check { [weak self] result in
            defer { self?.checkingManually = false }
            guard !AppUpdate.focusCurrent() else { return }
            let alert = NSAlert()
            switch result {
            case .newer(let r):
                alert.messageText = L10n.f("update.available", "Flipic %@ 可以更新了", r.version)
                alert.informativeText = AppUpdate.enabled && r.installation != nil
                    ? L10n.f("update.availableInfoAuto", "当前版本为 %@。下载并验证完成后，你可以选择退出并更新。", UpdateChecker.currentVersion)
                    : L10n.f("update.availableInfo", "你现在用的是 %@。下载后把新版拖进「应用程序」替换即可，设置都会保留。", UpdateChecker.currentVersion)
                alert.addButton(withTitle: AppUpdate.title(for: r))
                alert.addButton(withTitle: L10n.t("update.releaseNotes", "查看版本说明"))
                alert.addButton(withTitle: L10n.t("update.later", "以后再说")).keyEquivalent = "\u{1b}"
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    self?.beginUpdate(r)
                case .alertSecondButtonReturn: NSWorkspace.shared.open(r.notes)
                default: break
                }
            case .upToDate(let v):
                alert.messageText = L10n.f("update.upToDate", "已经是最新版本（%@）", v)
                alert.runModal()
            case .failed(let why):
                alert.messageText = L10n.t("update.failed", "暂时无法检查更新，请稍后再试。")
                alert.informativeText = why
                alert.runModal()
            }
        }
    }

    /// 「Flipic › 设为默认看图软件」（也可以在设置里给它分一个快捷键）：和设置里的按钮同一套流程，成功后在看图窗口里提示一下
    @objc func makeDefaultViewer(_ sender: Any?) {
        let viewer = activeViewer
        let window = NSApp.keyWindow ?? viewer?.view.window
        DefaultViewer.makeInteractively(from: window) { ok in
            if ok { viewer?.flashDefaultViewerSet() }
        }
    }

    // MARK: - 反馈建议

    /// 「关于」菜单和关于窗口里的「反馈建议…」，没有看图窗口时也能打开
    @objc func showFeedback(_ sender: Any?) {
        guard FeedbackWindowController.configuredEndpoint != nil else { return }
        FeedbackWindowController.shared.show()
    }

    /// 帮助 › 找回删掉的照片：说明外置盘有自己的废纸篓，并给出直接打开的入口
    @objc func showTrashHelp(_ sender: Any?) {
        TrashHelpWindowController.shared.show()
    }

    /// 全局快捷键：Flipic 在最前面就收起来（回到刚才的软件），否则叫到最前面
    func toggleAppVisibility() {
        if NSApp.isActive && !NSApp.isHidden, controllers.contains(where: { $0.window?.isVisible == true }) {
            NSApp.hide(nil)
        } else {
            NSApp.unhide(nil)
            if let wc = activeController { wc.showWindow(nil) } else { newViewerWindow() }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// 带 ⌘ / ⌥ / ⌃ 的自定义快捷键挂到菜单项上；单键由看图界面自己处理，菜单上不显示
    @objc private func applyShortcuts() {
        HotKey.update()
        func walk(_ menu: NSMenu) {
            for it in menu.items {
                if let sub = it.submenu { walk(sub) }
                guard let sel = it.action else { continue }
                if sel == #selector(ViewerViewController.compareSelection(_:)) || sel == #selector(ViewerViewController.compareCount(_:)) {
                    // Give an existing user binding precedence over the grid menu defaults.
                    let combo = ContextHelp.comparisonKey(it.tag)
                    it.keyEquivalent = combo?.menuKey ?? ""
                    it.keyEquivalentModifierMask = combo?.modifiers ?? []
                    continue
                }
                #if FLIPIC_PRO
                let mapped = Self.shortcutMenuActions[sel] ?? Self.proMenuActions[sel] ?? Self.appMenuAction(sel)
                #else
                let mapped = Self.shortcutMenuActions[sel] ?? Self.appMenuAction(sel)
                #endif
                guard let action = mapped else { continue }
                if let c = Shortcuts.combo(for: action), c.isMenuCombo {
                    it.keyEquivalent = c.menuKey
                    it.keyEquivalentModifierMask = c.modifiers
                } else {
                    it.keyEquivalent = ""
                    it.keyEquivalentModifierMask = []
                }
            }
        }
        if let main = NSApp.mainMenu { walk(main) }
    }

    #if FLIPIC_PRO
    /// 菜单里不是靠 action 认出来的 Pro 项（比如「发送到」这种子菜单）
    private var proItems: [NSMenuItem] = []

    /// Pro 功能的菜单项右边挂一个「Pro」标，和设置里的标一致
    private func markProItems(in menu: NSMenu) {
        let actions: Set<Selector> = [
            #selector(ViewerViewController.toggleBeforeAfter(_:)), #selector(ViewerViewController.zoomToEye(_:)),
            #selector(ViewerViewController.splitByRating(_:)), #selector(ViewerViewController.openAllInEditor(_:)),
            #selector(ViewerViewController.trashUnpicked(_:)), #selector(AppDelegate.showWorkbench(_:)),
            #selector(ViewerViewController.searchContent(_:)), #selector(ViewerViewController.matchNameList(_:)),
        ]
        func walk(_ m: NSMenu) {
            for it in m.items {
                if proItems.contains(it) || it.action.map(actions.contains) == true { Self.badgePro(it) }
                if let sub = it.submenu, !proItems.contains(it) { walk(sub) }
            }
        }
        walk(menu)
        if CommandLine.arguments.contains("--menutest") {
            func list(_ m: NSMenu) -> [String] {
                m.items.flatMap { it -> [String] in
                    var r: [String] = []
                    if #available(macOS 14.0, *), it.badge != nil { r.append(it.title) }
                    else if it.title.hasSuffix(" (Pro)") { r.append(it.title) }
                    return r + (it.submenu.map(list) ?? [])
                }
            }
            NSLog("MENU pro badges: %@", list(menu).joined(separator: " · "))
        }
    }

    static func badgePro(_ item: NSMenuItem) {
        if #available(macOS 14.0, *) {
            item.badge = NSMenuItemBadge(string: "Pro")
        } else if !item.title.hasSuffix(" (Pro)") {
            item.title += " (Pro)"
        }
    }
    #endif

    private func buildMenu() {
        let main = ViewerMainMenu()

        func addMenu(_ title: String, _ build: (NSMenu) -> Void) {
            let item = NSMenuItem()
            main.addItem(item)
            let menu = NSMenu(title: title)
            build(menu)
            item.submenu = menu
        }
        @discardableResult
        func item(_ menu: NSMenu, _ title: String, _ action: Selector?,
                  _ key: String = "", _ mask: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { it.keyEquivalentModifierMask = mask }
            menu.addItem(it)
            return it
        }

        addMenu(L10n.t("menu.about", "关于 Flipic")) { m in
            item(m, L10n.t("menu.about", "关于 Flipic"), #selector(ViewerViewController.showAbout(_:)))
            if UpdateChecker.feedURL != nil {
                item(m, L10n.t("menu.checkUpdates", "检查更新…"), #selector(AppDelegate.checkForUpdates(_:))).target = self
            }
            if FeedbackWindowController.configuredEndpoint != nil {
                item(m, L10n.t("menu.feedback", "反馈建议…"), #selector(AppDelegate.showFeedback(_:))).target = self
            }
            m.addItem(.separator())
            item(m, L10n.t("menu.settings", "设置…"), #selector(ViewerViewController.showSettings(_:)), ",")
            item(m, L10n.t("set.makeDefault", "设为默认看图软件"), #selector(AppDelegate.makeDefaultViewer(_:))).target = self
            m.addItem(.separator())
            item(m, L10n.t("menu.hide", "隐藏 Flipic"), #selector(NSApplication.hide(_:)), "h")
            let hideOthers = item(m, L10n.t("menu.hideOthers", "隐藏其他"), #selector(NSApplication.hideOtherApplications(_:)), "h")
            hideOthers.keyEquivalentModifierMask = [.command, .option]
            item(m, L10n.t("menu.showAll", "全部显示"), #selector(NSApplication.unhideAllApplications(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.quit", "退出 Flipic"), #selector(NSApplication.terminate(_:)), "q")
        }
        // 文件：打开、交出去、改动文件本身
        addMenu(L10n.t("menu.file", "文件")) { m in
            fileMenu = m
            m.delegate = self
            item(m, L10n.t("menu.newWindow", "新建窗口"), #selector(AppDelegate.newWindowAction(_:)), "n").target = self
            item(m, L10n.t("menu.open", "打开…"), #selector(ViewerViewController.openFolderPanel(_:)), "o")
            let ingest = item(m, L10n.t("ingest.menu", "从存储卡或文件夹导入…"), #selector(AppDelegate.openIngestWindow(_:)), "i")
            ingest.keyEquivalentModifierMask = [.command, .shift]
            ingest.target = self
            item(m, L10n.t("library.open", "打开系统照片图库"), #selector(openSystemPhotoLibrary(_:)))
            item(m, LibraryMembershipText.title(for: .add), #selector(SystemPhotoLibraryViewController.addPhotosToAlbum(_:)))
            item(m, LibraryMembershipText.title(for: .remove), #selector(SystemPhotoLibraryViewController.removePhotosFromAlbum(_:)))
            item(m, LibraryMembershipText.reverse, #selector(SystemPhotoLibraryViewController.reverseAlbumMembership(_:)))
            let recent = NSMenuItem(title: L10n.t("menu.openRecent", "最近打开"), action: nil, keyEquivalent: "")
            recentMenu.title = recent.title
            recentMenu.delegate = self
            recent.submenu = recentMenu
            m.addItem(recent)
            let openWith = NSMenuItem(title: L10n.t("menu.openWith", "打开方式"), action: nil, keyEquivalent: "")
            let openWithMenu = NSMenu(title: openWith.title)
            openWithMenu.delegate = self
            openWith.submenu = openWithMenu
            m.addItem(openWith)
            item(m, L10n.t("menu.editChoose", "在后期软件中编辑…"), #selector(ViewerViewController.openInEditor(_:)))
            item(m, L10n.t("menu.reveal", "在 Finder 中显示"), #selector(ViewerViewController.revealInFinder(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.close", "关闭窗口"), #selector(AppDelegate.closePhotosOrWindow(_:)), "w")
            m.addItem(.separator())
            item(m, LibraryOriginalPanel.title, #selector(SystemPhotoLibraryViewController.exportOriginalResources(_:)))
            item(m, SinglePhotoExportPanel.copyTitle, #selector(ViewerViewController.exportAs(_:)))
            item(m, L10n.t("menu.resize", "调整尺寸…"), #selector(ViewerViewController.resizeAs(_:)))
            item(m, L10n.t("menu.exportWatermarked", "加水印导出…"), #selector(ViewerViewController.exportWithWatermark(_:)))
            item(m, L10n.t("menu.exportFolder", "导出到文件夹…"), #selector(ViewerViewController.exportToFolder(_:)))
            #if !FLIPIC_PRO
            let delivery = NSMenu(title: L10n.t("pro.f.sendTo", "常用文件夹"))
            item(m, delivery.title, nil).submenu = delivery
            deliveryMenu = delivery
            DeliveryFolder.populate(delivery)
            #endif
            item(m, L10n.t("exp.preset.menu", "导出预设") + "…", #selector(ViewerViewController.showExportPresets(_:)))
            #if FLIPIC_PRO
            let sendItem = NSMenuItem(title: L10n.t("menu.sendTo", "发送到"), action: nil, keyEquivalent: "")
            let sendMenu = NSMenu(title: sendItem.title)
            for i in 1...9 {
                let it = item(sendMenu, SendTo.menuTitle(i), #selector(ViewerViewController.sendToSlot(_:)), "\(i)", .option)
                it.tag = i
            }
            sendMenu.addItem(.separator())
            item(sendMenu, L10n.t("pro.sendMovesMenu", "发送时移动文件"), #selector(ViewerViewController.toggleSendToMoves(_:)))
            item(sendMenu, L10n.t("pro.sendSetup", "设置常用文件夹…"), #selector(ViewerViewController.showProSettings(_:)))
            sendItem.submenu = sendMenu
            m.addItem(sendItem)
            proItems.append(sendItem)
            // 导出预设：子菜单由 PresetMenu 随预设和快捷键的改动重建
            let presetItem = NSMenuItem(title: L10n.t("menu.presets", "按预设导出"), action: nil, keyEquivalent: "")
            presetItem.submenu = PresetMenu.shared.menu
            m.addItem(presetItem)
            proItems.append(presetItem)
            #endif
            item(m, L10n.t("menu.share", "分享…"), #selector(ViewerViewController.shareCurrent(_:)))
            item(m, LiveShare.title, #selector(ViewerViewController.shareLivePhoto(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.rename", "重命名…"), #selector(ViewerViewController.renameCurrent(_:)))
            item(m, L10n.t("menu.saveRotation", "保存修改"), #selector(ViewerViewController.saveRotation(_:)))
            item(m, SystemPhotoLibraryEditView.createTitle, #selector(SystemPhotoLibraryViewController.createEditedPhoto(_:)))
            item(m, SystemPhotoLibraryEditView.revertTitle, #selector(SystemPhotoLibraryViewController.revertEditedPhoto(_:)))
            item(m, L10n.t("menu.trash", "移到废纸篓"), #selector(ViewerViewController.trashCurrent(_:)))
            item(m, L10n.t("menu.restoreTrash", "放回刚才删掉的照片"), #selector(ViewerViewController.restoreLastTrash(_:)))
            item(m, L10n.t("menu.revealTrash", "在 Finder 中显示刚才删掉的照片"), #selector(ViewerViewController.revealLastTrash(_:)))
        }
        // 标准「编辑」菜单：输入框（激活码、重命名、设置）里的 ⌘V、⌘C、⌘A 都靠这些菜单项生效
        addMenu(L10n.t("menu.edit", "编辑")) { m in
            item(m, L10n.t("menu.undo", "撤销"), Selector(("undo:")), "z")
            item(m, L10n.t("menu.redo", "重做"), Selector(("redo:")), "z", [.command, .shift])
            m.addItem(.separator())
            item(m, L10n.t("menu.cut", "剪切"), #selector(NSText.cut(_:)), "x")
            item(m, L10n.t("menu.copy", "拷贝"), #selector(NSText.copy(_:)), "c")
            item(m, L10n.t("menu.copyNames", "拷贝文件名"), #selector(ViewerViewController.copyFileNames(_:)))
            item(m, L10n.t("menu.copyMarkedNames", "拷贝已标记照片的文件名"), #selector(ViewerViewController.copyMarkedFileNames(_:)))
            item(m, L10n.t("menu.paste", "粘贴"), #selector(NSText.paste(_:)), "v")
            item(m, L10n.t("menu.selectAll", "全选"), #selector(NSText.selectAll(_:)), "a")
        }
        // 显示：怎么看（缩放、旋转、界面元素、排序、全屏）
        addMenu(L10n.t("menu.view", "显示")) { m in
            item(m, L10n.t("menu.zoomIn", "放大"), #selector(ViewerViewController.zoomIn(_:)), "=")
            item(m, L10n.t("menu.zoomOut", "缩小"), #selector(ViewerViewController.zoomOut(_:)), "-")
            item(m, L10n.t("menu.actualSize", "实际大小 (100%)"), #selector(ViewerViewController.zoomActual(_:)), "1")
            item(m, L10n.t("menu.fit", "适应窗口"), #selector(ViewerViewController.zoomFit(_:)), "0")
            m.addItem(.separator())
            item(m, L10n.t("menu.rotateCCW", "向左旋转 90°"), #selector(ViewerViewController.rotateCCW(_:)))
            item(m, L10n.t("menu.rotateCW", "向右旋转 90°"), #selector(ViewerViewController.rotateCW(_:)))
            item(m, L10n.t("menu.straighten", "裁剪与拉直…"), #selector(ViewerViewController.straighten(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.info", "照片信息"), #selector(ViewerViewController.toggleInfoPanel(_:)))
            item(m, L10n.t("menu.infoLevel", "显示全部照片信息"), #selector(ViewerViewController.toggleInfoLevel(_:)))
            item(m, L10n.t("menu.histogram", "直方图"), #selector(ViewerViewController.toggleHistogram(_:)))
            item(m, L10n.t("menu.clipping", "过曝与暗部警示"), #selector(ViewerViewController.toggleClipping(_:)))
            item(m, L10n.t("menu.focusPeaking", "焦点峰值"), #selector(ViewerViewController.toggleFocusPeaking(_:)))
            item(m, L10n.t("menu.afPoint", "显示相机对焦框"), #selector(ViewerViewController.toggleAFPoint(_:)))
            item(m, L10n.t("menu.filmstrip", "缩略图栏"), #selector(ViewerViewController.toggleFilmstrip(_:)))
            item(m, ShortcutAction.thumbnailGallery.title, #selector(ViewerViewController.toggleThumbnailGallery(_:)))
            #if FLIPIC_PRO
            item(m, L10n.t("wb.menu.hideSidebar", "隐藏边栏"), #selector(WorkbenchViewController.toggleSidebar(_:)), "s", [.control, .command])
            #endif
            item(m, L10n.t("menu.toolbar", "工具条"), #selector(ViewerViewController.toggleToolbar(_:)))
            item(m, L10n.t("pro.keepZoom", "翻页时保留缩放和位置"), #selector(SystemPhotoLibraryViewController.toggleLibraryPagingZoom(_:)))
            m.addItem(.separator())
            let sortItem = NSMenuItem(title: L10n.t("menu.sort", "排序方式"), action: nil, keyEquivalent: "")
            let sortMenu = NSMenu(title: sortItem.title)
            self.sortMenu = sortMenu
            sortMenu.delegate = self
            item(sortMenu, L10n.t("sort.finder", "跟随访达"), #selector(ViewerViewController.setSortKey(_:))).tag = -1
            sortMenu.addItem(.separator())
            for key in SortKey.menuOrder {
                item(sortMenu, key.title, #selector(ViewerViewController.setSortKey(_:))).tag = key.rawValue
            }
            sortMenu.addItem(.separator())
            item(sortMenu, L10n.t("sort.descending", "倒序"), #selector(ViewerViewController.toggleSortReversed(_:)))
            sortItem.submenu = sortMenu
            m.addItem(sortItem)
            m.addItem(.separator())
            item(m, L10n.t("lut.panel.title", "LUT 滤镜"), #selector(ViewerViewController.toggleLUTPanel(_:)))
            #if FLIPIC_PRO
            let filmItem = NSMenuItem(title: L10n.t("film.menu", "胶片滤镜"), action: nil, keyEquivalent: "")
            let filmMenu = NSMenu(title: filmItem.title)
            item(filmMenu, L10n.t("film.menu.panel", "胶片面板"), #selector(ViewerViewController.toggleFilmPanel(_:)))
            item(filmMenu, L10n.t("film.menu.toggle", "开 / 关胶片滤镜"), #selector(ViewerViewController.toggleFilm(_:)))
            item(filmMenu, L10n.t("film.menu.prev", "上一款"), #selector(ViewerViewController.filmPrevious(_:)))
            item(filmMenu, L10n.t("film.menu.next", "下一款"), #selector(ViewerViewController.filmNext(_:)))
            filmMenu.addItem(.separator())
            item(filmMenu, L10n.t("film.menu.saveCopy", "另存一份…"), #selector(ViewerViewController.filmSaveCopy(_:)))
            filmItem.submenu = filmMenu
            m.addItem(filmItem)
            proItems.append(filmItem)
            m.addItem(.separator())
            #endif
            item(m, L10n.t("menu.playLive", "播放实况照片"), #selector(ViewerViewController.playLivePhoto(_:)))
            item(m, LiveEditSheet.title, #selector(SystemPhotoLibraryViewController.editLivePhoto(_:)))
            item(m, ShortcutAction.playVideo.title, #selector(SystemPhotoLibraryViewController.toggleVideoPlayback(_:)))
            item(m, L10n.t("menu.slideshow", "幻灯片放映"), #selector(ViewerViewController.toggleSlideshow(_:)))
            item(m, L10n.t("menu.fullscreen", "进入全屏"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.control, .command])
        }
        // 照片：挑片（评星、标记、筛选、对比）
        addMenu(L10n.t("menu.photo", "照片")) { m in
            photoMenu = m
            m.delegate = self
            let ratingItem = NSMenuItem(title: LibraryPickMenu.ratingTitle, action: nil, keyEquivalent: "")
            ratingItem.identifier = LibraryPickMenu.ratingIdentifier
            let ratingMenu = NSMenu(title: ratingItem.title)
            for n in stride(from: 5, through: 1, by: -1) {
                let rating = item(ratingMenu, Rating.stars(n), #selector(setRatingMenu(_:)))
                rating.target = self
                rating.tag = n
            }
            ratingMenu.addItem(.separator())
            item(ratingMenu, L10n.t("rating.none", "未评分"), #selector(setRatingMenu(_:))).target = self
            ratingItem.submenu = ratingMenu
            m.addItem(ratingItem)
            item(m, L10n.t("menu.favorite", "Photos 收藏"), #selector(toggleFavoriteMenu(_:))).target = self
            let tagsItem = NSMenuItem(title: L10n.t("menu.tags", "颜色标签"), action: nil, keyEquivalent: "")
            tagsItem.identifier = NSUserInterfaceItemIdentifier("menu.tags")
            tagsItem.submenu = ViewerViewController.buildTagMenu()
            m.addItem(tagsItem)
            item(m, L10n.t("menu.mark", "标记这张"), #selector(ViewerViewController.toggleMark(_:)))
                .identifier = NSUserInterfaceItemIdentifier("menu.mark")
            item(m, L10n.t("xmp.menuExport", "导出挑片与标签到 XMP 旁车"), #selector(ViewerViewController.exportSelectionToXMP(_:)))
            item(m, L10n.t("xmp.menuImport", "从 XMP 旁车导入挑片与标签"), #selector(ViewerViewController.importXMPForSelection(_:)))
            m.addItem(.separator())
            let filterItem = NSMenuItem(title: L10n.t("menu.ratingFilter", "只看星级"), action: nil, keyEquivalent: "")
            let filterMenu = NSMenu(title: filterItem.title)
            item(filterMenu, L10n.t("menu.ratingFilterAll", "全部照片"), #selector(ViewerViewController.setRatingFilter(_:))).tag = 0
            filterMenu.addItem(.separator())
            for n in stride(from: 5, through: 1, by: -1) {
                item(filterMenu, L10n.f("menu.ratingAtLeast", "%@及以上", String(repeating: "★", count: n)),
                     #selector(ViewerViewController.setRatingFilter(_:))).tag = n
            }
            filterItem.submenu = filterMenu
            m.addItem(filterItem)
            let tagFilterItem = NSMenuItem(title: L10n.t("menu.tagFilter", "只看颜色标签"), action: nil, keyEquivalent: "")
            tagFilterItem.identifier = NSUserInterfaceItemIdentifier("menu.tagFilter")
            tagFilterItem.submenu = ViewerViewController.buildTagFilterMenu()
            m.addItem(tagFilterItem)
            item(m, L10n.t("menu.markedOnly", "只看已标记"), #selector(ViewerViewController.toggleMarkedOnly(_:)))
                .identifier = NSUserInterfaceItemIdentifier("menu.markedOnly")
            item(m, L10n.t("photoSearch.field", "搜索照片"), #selector(ViewerViewController.showPhotoSearch(_:)))
            #if FLIPIC_PRO
            item(m, L10n.t("menu.searchContent", "按内容查找…"), #selector(ViewerViewController.searchContent(_:)))
            item(m, L10n.t("menu.nameMatch", "按文件名清单挑图…"), #selector(ViewerViewController.matchNameList(_:)))
            #else
            item(m, L10n.t("menu.nameMatch", "按文件名清单挑图…"), #selector(ViewerViewController.selectByFilename(_:)))
            item(m, L10n.t("menu.splitByRating", "按星级分到子文件夹…"), #selector(ViewerViewController.copyByRating(_:)))
            #endif
            m.addItem(.separator())
            item(m, L10n.t("menu.compare2", "并排对比 2 张"), #selector(ViewerViewController.toggleCompare(_:)))
            item(m, L10n.t("menu.compare4", "并排对比 4 张"), #selector(ViewerViewController.toggleCompare4(_:)))
            let comparison = NSMenu(title: L10n.t("wb.view.compare", "对比") + " 2–9")
            item(m, comparison.title, nil).submenu = comparison
            let selected = item(comparison, "", #selector(ViewerViewController.compareSelection(_:)))
            CompareView.updateSelectionTitle(selected, count: 0)
            comparison.addItem(.separator())
            for count in CompareView.counts {
                item(comparison, String(count), #selector(ViewerViewController.compareCount(_:))).tag = count
            }
            item(m, L10n.t("menu.compareSync", "对比时同步缩放和位置"), #selector(ViewerViewController.toggleCompareSync(_:)))
            #if !FLIPIC_PRO
            item(m, L10n.t("menu.beforeAfter", "修图前后对比"), #selector(ViewerViewController.toggleBeforeAfter(_:)))
            #endif
            item(m, L10n.t("menu.mergePairs", "合并显示 JPG 和 RAW"), #selector(ViewerViewController.toggleRawJPEGMerge(_:)))
            item(m, L10n.t("menu.switchPair", "切换看 JPG / RAW"), #selector(ViewerViewController.switchRawJPEGMember(_:)))
            m.addItem(.separator())
            item(m, SystemPhotoLibraryViewController.libraryDeletionMenuTitle, #selector(deleteFromPhotosLibrary(_:))).target = self
            item(m, L10n.t("menu.border", "加边框…"), #selector(ViewerViewController.addBorder(_:)))
            if TextRecognition.isAvailable {
                m.addItem(.separator())
                item(m, L10n.t("menu.copyText", "复制图中全部文字"), #selector(ViewerViewController.copyAllText(_:)))
            }
            #if FLIPIC_PRO
            m.addItem(.separator())
            item(m, L10n.t("menu.beforeAfter", "修图前后对比"), #selector(ViewerViewController.toggleBeforeAfter(_:)))
            #endif
            m.addItem(.separator())
            item(m, L10n.t("menu.zoomEye", "放大到眼睛"), #selector(ViewerViewController.zoomToEye(_:)))
        }
        addMenu(L10n.t("menu.go", "前往")) { m in
            item(m, L10n.t("menu.prev", "上一张"), #selector(ViewerViewController.navigateBackward(_:)))
            item(m, L10n.t("menu.next", "下一张"), #selector(ViewerViewController.navigateForward(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.first", "第一张"), #selector(ViewerViewController.goFirst(_:)))
            item(m, L10n.t("menu.last", "最后一张"), #selector(ViewerViewController.goLast(_:)))
        }
        // 工具：一次处理一批
        addMenu(L10n.t("menu.tools", "工具")) { m in
            item(m, L10n.t("menu.batchConvert", "批量转换格式…"), #selector(ViewerViewController.batchConvert(_:)))
            item(m, L10n.t("menu.batchRename", "批量重命名…"), #selector(ViewerViewController.batchRename(_:)))
            item(m, L10n.t("menu.fixExtensions", "修复错误的图片后缀…"), #selector(ViewerViewController.fixMismatchedExtensions(_:)))
            #if FLIPIC_PRO
            item(m, L10n.t("menu.splitByRating", "按星级分到子文件夹…"), #selector(ViewerViewController.splitByRating(_:)))
            item(m, L10n.t("menu.openAllInEditor", "全部在后期软件中打开…"), #selector(ViewerViewController.openAllInEditor(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.trashUnmarked", "没标记的移到废纸篓…"), #selector(ViewerViewController.trashUnpicked(_:))).tag = 0
            item(m, L10n.t("menu.trashUnrated", "没评星的移到废纸篓…"), #selector(ViewerViewController.trashUnpicked(_:))).tag = 1
            #else
            m.addItem(.separator())
            for rule in FolderCleanup.Rule.allCases {
                item(m, rule.title, #selector(ViewerViewController.reviewFolderCleanup(_:))).tag = rule.rawValue
            }
            #endif
            m.addItem(.separator())
            item(m, L10n.t("menu.cleanup", "清理模式"), #selector(ViewerViewController.toggleCleanup(_:)))
            m.addItem(.separator())
            item(m, L10n.t("menu.wallpaper", "设为桌面壁纸"), #selector(ViewerViewController.setWallpaper(_:)))
        }
        var windowMenu: NSMenu?
        addMenu(L10n.t("menu.window", "窗口")) { m in
            item(m, L10n.t("menu.miniaturize", "最小化"), #selector(NSWindow.performMiniaturize(_:)), "m")
            item(m, L10n.t("menu.windowZoom", "缩放"), #selector(NSWindow.performZoom(_:)))
            item(m, L10n.t("palette.menu", "命令面板…"), #selector(AppDelegate.showCommandPalette(_:)), "k").target = self
            item(m, L10n.t("menu.pin", "窗口置顶"), #selector(ViewerViewController.togglePinned(_:)))
            #if FLIPIC_PRO
            if WorkbenchFeature.isEnabled {
                m.addItem(.separator())
                item(m, L10n.t("menu.workbench", "工作台"), #selector(AppDelegate.showWorkbench(_:))).target = self
            }
            #else
            m.addItem(.separator())
            item(m, L10n.t("menu.workbench", "工作台"), #selector(showProjectDesk(_:))).target = self
            #endif
            m.addItem(.separator())
            item(m, L10n.t("menu.front", "前置全部窗口"), #selector(NSApplication.arrangeInFront(_:)))
            windowMenu = m
        }

        let helpItem = NSMenuItem()
        main.addItem(helpItem)
        let helpMenu = NSMenu(title: L10n.t("menu.help", "帮助"))
        item(helpMenu, ContextHelp.title, #selector(showContextHelp(_:))).target = self
        item(helpMenu, ContextHelp.guide, #selector(showGuide(_:))).target = self
        helpMenu.addItem(NSMenuItem(title: L10n.t("menu.shortcuts", "快捷键说明"),
                                    action: #selector(ViewerViewController.showShortcuts(_:)),
                                    keyEquivalent: "/"))
        let recover = NSMenuItem(title: L10n.t("menu.trashHelp", "找回删掉的照片…"),
                                 action: #selector(AppDelegate.showTrashHelp(_:)), keyEquivalent: "")
        recover.target = self
        helpMenu.addItem(recover)
        helpItem.submenu = helpMenu

        NSApp.mainMenu = main
        #if FLIPIC_PRO
        markProItems(in: main)
        #endif
        applyShortcuts()
        NotificationCenter.default.addObserver(self, selector: #selector(applyShortcuts),
                                               name: Shortcuts.didChange, object: nil)
        HotKey.onPress = { [weak self] in self?.toggleAppVisibility() }
        // 按引用找，不按位置：菜单顺序改了也不会挂错
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }
}

private final class ViewerMainMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if NSApp.keyWindow?.firstResponder is InfoTextView,
           [115, 116, 119, 121, 123, 124, 125, 126].contains(event.keyCode) { return false }
        guard KeyCombo(event: event)?.isMenuCombo == true else { return super.performKeyEquivalent(with: event) }
        let action = Shortcuts.action(for: event)
        let context = MainActor.assumeIsolated { ViewerCommandContext(event: event) }
        if let action, action != .toggleApp && action != .makeDefaultViewer && action != .workbench {
            if let source = event.window, source !== NSApp.keyWindow { return true }
            if context.textInput, context.target != nil { return false }
            if MainActor.assumeIsolated({ context.reviewing && !(action.stars != nil && context.canRate) }),
               action.routesToViewer || [.thumbnailGallery, .trash, .exportAs, .saveRotation].contains(action) { return true }
            if MainActor.assumeIsolated({ context.photos?.isEditingLibraryPhoto == true }),
               action.routesToViewer || [.thumbnailGallery, .cleanup, .trash].contains(action) { return true }
        }
        guard let window = NSApp.keyWindow, context.target != nil, !context.textInput else {
            return super.performKeyEquivalent(with: event)
        }
        if MainActor.assumeIsolated({
               let canvas = (window.contentViewController as? ViewerViewController)?.imageView
                   ?? (window.contentViewController as? SystemPhotoLibraryViewController)?.canvas
               return canvas?.consumesGalleryRepeat(event) == true
           }) { return true }
        if let host = context.target as? GalleryHost,
           let panel = MainActor.assumeIsolated({ host.gallery.panel }) {
            if action != nil { MainActor.assumeIsolated { panel.handle(event) }; return true }
            return super.performKeyEquivalent(with: event)
        }
        if event.isARepeat, action?.allowsViewerRepeat == false {
            return true
        }
        if let viewer = context.target as? ViewerCommandHandling {
            let folder = context.target as? ViewerViewController
            let photos = context.target as? SystemPhotoLibraryViewController
            if action == .thumbnailGallery, folder != nil || photos != nil {
                MainActor.assumeIsolated {
                    folder?.toggleThumbnailGallery(nil)
                    photos?.toggleThumbnailGallery(nil)
                }
                return true
            }
            if action == .cleanup, folder != nil || photos != nil {
                folder?.toggleCleanup(nil)
                photos?.toggleCleanup(nil)
                return true
            }
            if let action, action == .exportAs || action == .saveRotation {
                let handled = MainActor.assumeIsolated {
                    guard viewer.usesEditShortcuts else { return false }
                    if !event.isARepeat { viewer.performEditCommand(Shortcuts.contextual(action, editing: true)) }
                    return true
                }
                if handled { return true }
                // A closed File menu may still display the bindings from the previous draft.
                if let menu = items.compactMap(\.submenu).first(where: { menu in
                    menu.items.contains { $0.action == #selector(ViewerViewController.saveRotation(_:)) }
                }) { menu.update() }
            }
            if let photos, action == .trash {
                photos.deleteFromPhotosLibrary(nil)
                return true
            }
            if action?.routesToViewer == true, folder != nil || photos != nil,
               photos?.isEditingLibraryPhoto != true,
               let image = folder?.zoomTarget ?? (window.firstResponder as? ZoomableImageView) ?? photos?.canvas {
                if action != .comparePane || image.onComparePane != nil || photos?.comparison?.grid != nil {
                    image.keyDown(with: event)
                }
                return true
            }
        }
        if action == .rotateCW || action == .rotateCCW,
           let viewer = context.target as? SystemPhotoLibraryViewController {
            return viewer.performRotationShortcut(event) { super.performKeyEquivalent(with: event) }
        }
        if event.isARepeat {
            if action == .slideshow { return true }
            #if !FLIPIC_PRO
            if action == .beforeAfter { return true }
            #endif
            if action == .playLive || action == .playVideo,
               context.target is SystemPhotoLibraryViewController {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(closePhotosOrWindow(_:)) {
            menuItem.title = L10n.t("menu.close", "关闭窗口")
            return NSApp.keyWindow != nil
        }
        if menuItem.action == #selector(setRatingMenu(_:)) {
            let context = ViewerCommandContext()
            guard menuItem.target === self, context.canRate else { return false }
            if let viewer = context.photos { return viewer.validateMenuItem(menuItem) }
            return context.folder?.validateMenuItem(menuItem) == true
        }
        if menuItem.action == #selector(toggleFavoriteMenu(_:)) { return keyPhotosViewer?.validateMenuItem(menuItem) == true }
        if menuItem.action == #selector(deleteFromPhotosLibrary(_:)) {
            return keyPhotosViewer?.canDeleteFromPhotosLibrary(menuItem) == true
        }
        return true
    }
}
