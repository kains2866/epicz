#if DEBUG
import AppKit
import UniformTypeIdentifiers

// Real-window self-tests, diagnostic shots and capture helpers for the folder viewer. These entry
// points are dispatched from `AppDelegate` in Debug and Release command-line builds, so they are
// compiled unconditionally like the callers in `ViewerWindowController`.
extension ViewerViewController {
    // MARK: - 真实界面截图（--shot 自拍模式，抓取自身窗口，无需屏幕录制权限）

    /// --peektest：用真实的空格按键事件驱动「按住预览」与「点按切换」，记录窗口尺寸并截图（仅诊断用）
    func runPeekTest(outDir: String) {
        guard let window = view.window else { return }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        func key(_ down: Bool, _ chars: String, repeatFlag: Bool = false) {
            let code: UInt16 = chars == " " ? 49 : 124
            let e = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                     isARepeat: repeatFlag, keyCode: code)!
            if down { imageView.keyDown(with: e) } else { imageView.keyUp(with: e) }
        }
        func report(_ tag: String) {
            let f = window.frame, c = window.contentLayoutRect, px = imageView.pixelSize
            NSLog("PEEK %@ window=%.0fx%.0f windowRatio=%.4f imageRatio=%.4f filmstripHidden=%d hudHidden=%d toolbarHidden=%d %@",
                  tag, f.width, f.height, f.width / f.height, px.width / max(px.height, 1),
                  filmstrip.isHidden ? 1 : 0, diagnostics.hudHidden ? 1 : 0, diagnostics.toolbarHidden ? 1 : 0, imageView.fitDiagnostics)
            _ = c
            captureWindow(to: URL(fileURLWithPath: outDir).appendingPathComponent("\(tag).png").path, raw: true)
        }
        var t = 0.5
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0) { report("0-before") }
        at(0.5) { key(true, " "); key(false, " ") }             // 点一下空格：进入预览
        at(0.9) { report("1-peek") }
        at(0.3) { key(true, "\u{F703}"); key(false, "\u{F703}") }   // 预览中按 →
        at(1.4) { report("2-peek-next") }
        at(0.3) { key(true, " ", repeatFlag: true) }            // 系统重复事件不应切换
        at(0.5) { report("3-repeat-ignored") }
        at(0.3) { key(true, " "); key(false, " ") }             // 再点一下：退出
        at(1.0) { report("4-exited") }
        at(0.3) { key(true, " "); key(false, " ") }             // 再进入
        at(1.0) { key(true, "\u{1B}"); key(false, "\u{1B}") }       // Esc 退出
        at(1.0) { report("5-esc-exited") }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --shot-browse：按当前排序依次抓拍文件夹里每一张的浏览视图（官网翻页演示用）
    /// --cleanup-shot <输出目录> <文件夹>：进入清理模式，等扫描完，逐个分类截图，再试放大检查；
    /// 文件夹名含 trash-test 时再走一遍移到废纸篓 + 撤销
    func runCleanupTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let folderURL = folder.current?.url.deletingLastPathComponent()
        func fileCount() -> Int {
            guard let folderURL else { return -1 }
            return ((try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? [])
                .filter { ImageLoader.isSupportedExtension($0) }.count
        }
        let started = Date()
        toggleCleanup(nil)
        guard let session = cleanup, let panel = session.window else {
            NSLog("CLEANUP failed to open window")
            NSApp.terminate(nil)
            return
        }
        @MainActor func waitScan(_ then: @escaping @MainActor () -> Void) {
            guard cleanup === session else { NSLog("CLEANUP session closed before scan finished"); NSApp.terminate(nil); return }
            if session.isScanFinished { then(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { waitScan(then) }
        }
        waitScan { [self] in
            NSLog("CLEANUP scan finished in %.2fs: %@", Date().timeIntervalSince(started), session.debugSummary)
            var t = 0.6
            @MainActor func at(_ dt: Double, _ f: @escaping @MainActor () -> Void) {
                t += dt
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { f() }
            }
            for c in CleanupCategory.allCases {
                at(0.1) { session.debugSelect(c) }
                at(0.9) { self.captureWindow(to: "\(outDir)/cat-\(c).png", raw: true, target: panel) }
            }
            for c in [CleanupCategory.closedEyes, .similar] {
                at(0.1) { session.debugSelect(c); session.debugFocusFirst(); session.debugTogglePreview() }
                at(1.2) { self.captureWindow(to: "\(outDir)/preview-\(c).png", raw: true, target: panel) }
                at(1.5) { self.captureWindow(to: "\(outDir)/preview2-\(c).png", raw: true, target: panel); session.debugTogglePreview() }
            }
            // 真实按键：→ 移到第二张，回车切换勾选，空格放大，再空格关闭
            @MainActor func key(_ code: UInt16, _ chars: String) {
                guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: panel.windowNumber, context: nil, characters: chars,
                                               charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
                session.grid.keyDown(with: e)
            }
            at(0.2) { session.debugSelect(.similar); session.debugFocusFirst(); NSLog("CLEANUP keys start %@", session.debugSummary) }
            at(0.2) { key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!)) }
            at(0.2) { key(36, "\r"); NSLog("CLEANUP after return %@", session.debugSummary) }
            at(0.2) { key(49, " ") }
            at(1.0) { self.captureWindow(to: "\(outDir)/keys-preview.png", raw: true, target: panel); key(49, " ") }
            at(0.3) { key(36, "\r"); NSLog("CLEANUP after 2nd return %@", session.debugSummary) }
            if folderURL?.path.contains("trash-test") == true {
                at(0.3) { NSLog("CLEANUP before trash files=%d %@", fileCount(), session.debugSummary); session.debugTrash() }
                at(2.0) {
                    NSLog("CLEANUP after trash files=%d %@", fileCount(), session.debugSummary)
                    self.captureWindow(to: "\(outDir)/after-trash.png", raw: true, target: panel)
                    session.debugUndo()
                }
                at(1.0) { NSLog("CLEANUP after undo files=%d %@", fileCount(), session.debugSummary) }
            }
            at(0.3) { session.finish(nil) }
            at(1.0) {
                NSLog("CLEANUP viewer after exit count=%d", self.folder.count)
                self.captureWindow(to: "\(outDir)/viewer-after.png", raw: true)
                NSApp.terminate(nil)
            }
        }
    }

    /// --wheeltest <文件夹>：用合成的滚轮 / 触控板事件验证「滚轮缩放 / 滚轮翻页」两种设置
    func runWheelTest() {
        let saved = ZoomableImageView.wheelNavigates
        func wheel(_ dy: Int32, dx: Int32 = 0, precise: Bool = false, phase: Int64 = 0, momentum: Int64 = 0, cmd: Bool = false) {
            guard let w = view.window,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                                   wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            if cmd { cg.flags = .maskCommand }
            let p = imageView.convert(NSPoint(x: imageView.bounds.midX, y: imageView.bounds.midY), to: nil)
            cg.location = CGPoint(x: w.frame.minX + p.x, y: (w.screen?.frame.maxY ?? 0) - (w.frame.minY + p.y))
            if let e = NSEvent(cgEvent: cg) { imageView.scrollWheel(with: e) }
        }
        func state(_ tag: String) {
            NSLog("WHEEL %@ index=%d %@", tag, folder.index, imageView.fitDiagnostics)
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.5) { ZoomableImageView.wheelNavigates = false; state("0-start zoom-mode") }
        at(0.3) { wheel(-1); wheel(-1); state("1-trackpad zoom mode, mouse wheel down x2 (expect +1)") }
        at(0.3) { self.imageView.fit(); ZoomableImageView.wheelNavigates = true; state("2-nav-mode fitted") }
        at(0.3) { wheel(-1); state("3-wheel down (expect +1)") }
        at(0.3) { wheel(-1); wheel(-1); wheel(-1); state("4-three ticks same instant (expect +1 only)") }
        at(0.3) { wheel(1); state("5-wheel up (expect -1)") }
        at(0.3) {
            // 触控板一次滑动：began + 多个 changed，总量远超阈值，只翻一张；随后的惯性不翻
            wheel(-4, precise: true, phase: 1)
            for _ in 0..<8 { wheel(-12, precise: true, phase: 2) }
            wheel(0, precise: true, phase: 4)
            for _ in 0..<5 { wheel(-20, precise: true, momentum: 2) }
            state("6-trackpad swipe (expect +1)")
        }
        at(0.3) { wheel(-1, cmd: true); wheel(-1, cmd: true); state("7-cmd+wheel (expect zoomed, same index)") }
        at(0.3) {
            wheel(-1)
            state("8-wheel while zoomed (expect +1)")
        }
        at(0.3) { wheel(-2, cmd: true) }
        at(0.3) {
            // 放大后双指往上推（自然滚动下 deltaY 为负）：照片跟着往上走，centerOffset.y 变小；往右推 deltaX 为正，照片往右
            NSLog("WHEEL 8a-before %@", self.imageView.fitDiagnostics)
            wheel(-30, dx: 30, precise: true, phase: 1)
            wheel(0, precise: true, phase: 4)
            state("8b-trackpad up+right while zoomed (expect y smaller by 30, x larger by 30)")
        }
        at(0.3) { self.imageView.fit(); wheel(-1); state("9-fit again, wheel down (expect +1)") }
        let savedInv = ZoomableImageView.wheelZoomInverted
        at(0.3) { ZoomableImageView.wheelNavigates = false; ZoomableImageView.wheelZoomInverted = false; self.imageView.fit(); wheel(-1, cmd: true); state("10-normal Command-wheel down") }
        at(0.3) { ZoomableImageView.wheelZoomInverted = true; self.imageView.fit(); wheel(-1, cmd: true); state("11-inverted Command-wheel down") }
        let savedNavInv = ZoomableImageView.wheelNavInverted
        at(0.3) { ZoomableImageView.wheelNavigates = true; ZoomableImageView.wheelNavInverted = false; self.imageView.fit(); state("12-nav normal before") }
        at(0.3) { wheel(-1); state("13-nav normal wheel down (expect +1)") }
        at(0.3) { ZoomableImageView.wheelNavInverted = true; wheel(-1); state("14-nav inverted wheel down (expect -1)") }
        at(0.3) {
            wheel(-4, precise: true, phase: 1)
            for _ in 0..<8 { wheel(-12, precise: true, phase: 2) }
            wheel(0, precise: true, phase: 4)
            state("15-nav inverted trackpad swipe down (expect -1)")
        }
        // 触控板左右滑：适应窗口时翻页（不管滚轮是缩放还是翻页），放大后平移；上下滑照旧
        func hswipe(_ dx: Int32) {
            wheel(0, dx: dx / 3, precise: true, phase: 1)
            for _ in 0..<8 { wheel(0, dx: dx, precise: true, phase: 2) }
            wheel(0, precise: true, phase: 4)
            for _ in 0..<5 { wheel(0, dx: dx, precise: true, momentum: 2) }
        }
        at(0.3) { ZoomableImageView.wheelNavigates = false; ZoomableImageView.wheelNavInverted = false; self.imageView.fit(); state("16-zoom mode fitted before swipe") }
        at(0.3) { hswipe(12); state("17-swipe fingers left (expect +1, scale unchanged)") }
        at(0.3) { hswipe(-12); state("18-swipe fingers right (expect -1)") }
        at(0.3) { ZoomableImageView.wheelNavigates = true; hswipe(12); state("19-nav mode swipe left (expect +1)") }
        at(0.3) { self.imageView.actualSize() }
        at(0.5) { state("20-zoomed before swipe") }
        at(0.1) { hswipe(12); state("21-zoomed swipe (expect same index, pan x)") }
        at(0.3) {
            ZoomableImageView.wheelNavigates = false
            self.imageView.fit()
            wheel(-4, precise: true, phase: 1)
            for _ in 0..<6 { wheel(-10, precise: true, phase: 2) }
            wheel(0, precise: true, phase: 4)
            state("22-vertical swipe in zoom mode (expect zoom, same index)")
        }
        at(0.3) { ZoomableImageView.wheelNavigates = saved; ZoomableImageView.wheelZoomInverted = savedInv; ZoomableImageView.wheelNavInverted = savedNavInv; NSApp.terminate(nil) }
    }

    /// --slidetest <文件夹> <应用路径>：幻灯片 1 秒间隔 + 交给后期软件
    func runSlideAndEditorTest(appPath: String) {
        let savedInterval = UserDefaults.standard.object(forKey: "slideshowInterval")
        let savedEditor = UserDefaults.standard.object(forKey: "editorAppPath")
        let item = NSMenuItem(); item.tag = 1
        setSlideshowInterval(item)
        let start = folder.index
        var shown: [String] = []
        let t0 = Date()
        diagnostics.startSlideshow()
        for k in 1...5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) + 0.5) { [self] in
                shown.append("\(self.folder.index):\(self.imageView.debugHasImage ? "img" : "EMPTY")")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.8) { [self] in
            stopSlideshow()
            NSLog("SLIDE interval=1 start=%d after %.1fs: %@", start, Date().timeIntervalSince(t0), shown.joined(separator: " "))
            NSLog("EDIT target=%@", diagnostics.editTarget?.lastPathComponent ?? "-")
            diagnostics.setEditorApp(URL(fileURLWithPath: appPath))
            let probe = NSMenuItem(title: "", action: #selector(openInEditor(_:)), keyEquivalent: "")
            _ = validateMenuItem(probe)
            NSLog("EDIT menu title=%@", probe.title)
            let m = NSMenu(); populateOpenWithMenu(m)
            NSLog("EDIT openWith items=%d first=%@ checked=%@", m.items.count, m.items.first?.title ?? "-",
                  m.items.first { $0.state == .on }?.title ?? "-")
            openInEditor(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                NSLog("EDIT hud=%@", self.diagnostics.hudNameText)
                if let v = savedInterval { UserDefaults.standard.set(v, forKey: "slideshowInterval") } else { UserDefaults.standard.removeObject(forKey: "slideshowInterval") }
                if let v = savedEditor { UserDefaults.standard.set(v, forKey: "editorAppPath") } else { UserDefaults.standard.removeObject(forKey: "editorAppPath") }
                NSApp.terminate(nil)
            }
        }
    }

    /// --zoomtest <文件夹>：0 键在指定点放大到 100%（该点下的像素不动）、再按恢复；翻页渐变开关
    func runZoomFadeTest() {
        let saved = ZoomableImageView.fadeTransition
        let b = imageView.bounds
        let p = CGPoint(x: b.width * 0.75, y: b.height * 0.3)
        let before = imageView.debugImagePoint(p)
        imageView.debugToggle(at: p)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            let after = imageView.debugImagePoint(p)
            NSLog("ZOOM press0 %@ | point (%.0f,%.0f) image px before=(%.1f,%.1f) after=(%.1f,%.1f)", imageView.fitDiagnostics, p.x, p.y, before.x, before.y, after.x, after.y)
            imageView.debugToggle(at: p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                NSLog("ZOOM press0 again %@", imageView.fitDiagnostics)
                ZoomableImageView.fadeTransition = false
                navigate(1)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
                    NSLog("FADE off -> animating=%d", imageView.debugContentsAnimating ? 1 : 0)
                    ZoomableImageView.fadeTransition = true
                    navigate(1)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
                        NSLog("FADE on -> animating=%d", imageView.debugContentsAnimating ? 1 : 0)
                        ZoomableImageView.fadeTransition = saved
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    /// --hudtest <输出目录> <文件夹>：翻页后左上角不出现信息、临时提示照常；Esc 先关右上角照片信息
    func runHUDTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        func esc() {
            guard let w = view.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: w.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false, keyCode: 53) else { return }
            imageView.keyDown(with: e)
        }
        navigate(1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            NSLog("HUD after nav hidden=%d info panel open=%d", diagnostics.hudHidden ? 1 : 0, exifPanel.isHidden ? 0 : 1)
            captureWindow(to: "\(outDir)/default.png", raw: true)
            flash("test flash")
            NSLog("HUD flash shows=%d", diagnostics.hudHidden ? 0 : 1)
            toggleInfoPanel(nil)
            NSLog("INFO open=%d", exifPanel.isHidden ? 0 : 1)
            esc()
            NSLog("INFO after esc open=%d", exifPanel.isHidden ? 0 : 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
                NSLog("HUD after flash hidden=%d", diagnostics.hudHidden ? 1 : 0)
                NSApp.terminate(nil)
            }
        }
    }

    /// --settingstest <输出目录> <文件夹>：设置窗口三页截图；自定义快捷键改键、菜单同步、冲突与保留键
    func runSettingsTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let savedShortcuts = UserDefaults.standard.data(forKey: "customShortcuts")
        Shortcuts.resetAll()
        func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                             windowNumber: view.window?.windowNumber ?? 0, context: nil, characters: chars,
                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
        }
        func press(_ code: UInt16, _ chars: String) { if let e = key(code, chars) { imageView.keyDown(with: e) } }
        func infoOpen() -> Int { exifPanel.isHidden ? 0 : 1 }
        func menuItem(_ sel: Selector) -> NSMenuItem? {
            func find(_ m: NSMenu) -> NSMenuItem? {
                for it in m.items {
                    if it.action == sel { return it }
                    if let sub = it.submenu, let f = find(sub) { return f }
                }
                return nil
            }
            return NSApp.mainMenu.flatMap(find)
        }
        func shot(_ w: NSWindow?, _ name: String) {
            guard let w, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber),
                                                           [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL,
                                                             "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        let settings = SettingsWindowController.shared
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.3) { [self] in
            press(34, "i"); NSLog("SET 1-default I opens info=%d", infoOpen())
            press(34, "i"); NSLog("SET 2-default I closes info=%d", infoOpen())
            let edit = menuItem(#selector(openInEditor(_:)))
            NSLog("SET 3-default edit menu key=%@ mods=%lu", edit?.keyEquivalent ?? "-", edit?.keyEquivalentModifierMask.rawValue ?? 0)
            Shortcuts.set(KeyCombo(keyCode: 40, chars: "k"), for: .info)
            press(34, "i"); NSLog("SET 4-after remap I does nothing info=%d", infoOpen())
            press(40, "k"); NSLog("SET 5-K opens info=%d", infoOpen())
            press(40, "k")
            Shortcuts.set(KeyCombo(keyCode: 14, mods: [.command, .option], chars: "e"), for: .edit)
            NSLog("SET 6-edit menu key=%@ optcmd=%d", edit?.keyEquivalent ?? "-",
                  edit?.keyEquivalentModifierMask == [.command, .option] ? 1 : 0)
            NSLog("SET 7-owner of R=%@ reserved cmdW=%d", Shortcuts.owner(of: KeyCombo(keyCode: 15, chars: "r"))?.rawValue ?? "-",
                  Shortcuts.isReserved(KeyCombo(keyCode: 13, mods: .command, chars: "w")) ? 1 : 0)
            NSLog("SET 8-info tooltip=%@", diagnostics.cornerInfoToolTip ?? "-")
            settings.show(.general)
        }
        at(0.8) { shot(settings.window, "general") }
        at(0.2) { settings.show(.mouse) }
        at(0.6) { shot(settings.window, "mouse") }
        at(0.2) { settings.show(.shortcuts) }
        at(0.6) { shot(settings.window, "shortcuts") }
        at(0.2) {
            // 模拟在录制按钮上操作：点一下，按 ⇧⌘I 录下；再录 ⌘W（保留键，应拒绝）；再录 R（被向右旋转占用，应转移）；⌫ 清除
            guard let rec = settings.debugRecorder(for: .info), let w = settings.window else { NSLog("SET rec missing"); return }
            func rkey(_ code: UInt16, _ ch: String, _ mods: NSEvent.ModifierFlags) {
                rec.performClick(nil)
                guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: w.windowNumber,
                                               context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code) else { return }
                if !rec.performKeyEquivalent(with: e) { rec.keyDown(with: e) }
            }
            rkey(34, "i", [.command, .shift])
            NSLog("SET R1-recorded info=%@", Shortcuts.combo(for: .info)?.display ?? "nil")
            rkey(13, "w", .command)
            NSLog("SET R2-cmdW rejected info=%@ status=%@", Shortcuts.combo(for: .info)?.display ?? "nil", settings.debugStatus())
        }
        at(0.3) {
            guard let rec = settings.debugRecorder(for: .info), let w = settings.window else { return }
            func rkey(_ code: UInt16, _ ch: String) {
                rec.performClick(nil)
                guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                               context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code) else { return }
                rec.keyDown(with: e)
            }
            rkey(15, "r")
            NSLog("SET R3-R moved info=%@ rotateCW=%@ status=%@", Shortcuts.combo(for: .info)?.display ?? "nil",
                  Shortcuts.combo(for: .rotateCW)?.display ?? "nil", settings.debugStatus())
            shot(settings.window, "shortcuts-moved")
        }
        at(0.3) {
            // 单按 ⌫ 现在是录下 ⌫；清除改用这一行右边的「清除」
            guard let rec = settings.debugRecorder(for: .info), let w = settings.window else { return }
            rec.performClick(nil)
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                        context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51) {
                rec.keyDown(with: e)
            }
            NSLog("SET R4-backspace recorded info=%@", Shortcuts.combo(for: .info)?.display ?? "nil")
            settings.debugClearButton(for: .info)?.performClick(nil)
            NSLog("SET R4b-clear button cleared info=%@", Shortcuts.combo(for: .info)?.display ?? "nil")
        }
        at(0.2) { [self] in
            let before = folder.sortKey.rawValue
            UserDefaults.standard.set(SortKey.size.rawValue, forKey: "sortKey")
            SettingsWindowController.notify("sort")
            NSLog("SET 9-sort %d -> %d", before, folder.sortKey.rawValue)
            UserDefaults.standard.set(before, forKey: "sortKey")
            SettingsWindowController.notify("sort")
            Shortcuts.resetAll()
            press(34, "i"); NSLog("SET 10-after reset I opens info=%d", infoOpen())
            let edit = menuItem(#selector(openInEditor(_:)))
            NSLog("SET 11-after reset edit menu key=%@ cmdOnly=%d", edit?.keyEquivalent ?? "-",
                  edit?.keyEquivalentModifierMask == .command ? 1 : 0)
            if let savedShortcuts { UserDefaults.standard.set(savedShortcuts, forKey: "customShortcuts") }
            NSApp.terminate(nil)
        }
    }

    /// --ratingtest <文件夹>：各格式写入 / 读回评分，像素不变；按键 4 给同名 RAW+JPG 一起打分；菜单取消评分
    /// --marktest <截图目录> <文件夹>：按 P 标记第 1、3 张和 pair.jpg，⇧P 只看已标记，筛选中取消一张，再切回全部；
    /// 每步记录列表、磁盘上的标签和截图
    func runMarkTest(outDir: String) {
        func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                        context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                imageView.keyDown(with: e)
            }
        }
        func report(_ tag: String) {
            let onDisk = folder.allItems.filter { Marks.isMarked(URL(fileURLWithPath: $0.url.path)) }.map(\.url.lastPathComponent)
            NSLog("MARK %@ | shown=%d/%d markedOnly=%d current=%@ marked=%d badge=%d pill=%d strip=%d | disk=[%@] model=%d",
                  tag, folder.count, folder.totalCount, folder.markedOnly ? 1 : 0, folder.current?.url.lastPathComponent ?? "-",
                  folder.current?.marked == true ? 1 : 0, diagnostics.markBadgeHidden ? 0 : 1, diagnostics.markedOnlyPillHidden ? 0 : 1,
                  filmstrip.collectionView.numberOfItems(inSection: 0), onDisk.joined(separator: ","), folder.markedCount)
        }
        let pairIndex = folder.items.firstIndex { $0.url.lastPathComponent == "pair.jpg" } ?? 1
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.goTo(0); }
        at(0.6) { key("p", 35) }
        at(0.6) { report("1-mark first"); self.captureWindow(to: "\(outDir)/1-marked.png", raw: true) }
        at(0.2) { self.goTo(2) }
        at(0.6) { key("p", 35) }
        at(0.4) { self.goTo(pairIndex) }
        at(0.6) { key("p", 35) }
        at(0.6) { report("2-marked 1st,3rd,pair (pair raw follows)") }
        at(0.2) { self.goTo(1) }
        at(0.6) { key("P", 35, .shift) }
        at(0.8) { report("3-marked only, started from unmarked #2"); self.captureWindow(to: "\(outDir)/2-marked-only.png", raw: true) }
        at(0.2) { key("p", 35) }
        at(0.6) { report("4-unmark inside filter (stays listed)") }
        at(0.2) { key("P", 35, .shift) }
        at(0.8) { report("5-show all") }
        at(0.2) { key("P", 35, .shift) }
        at(0.8) { report("6-marked only again (unmarked one gone)") }
        at(0.2) { key("P", 35, .shift) }
        at(0.6) { NSApp.terminate(nil) }
    }

    /// --pickednavtest <截图目录> <文件夹>：⌘ 点选 #1 #4 #7，再用真的 → ← 键事件翻页：只在这三张里跳、多选不丢，
    /// 到头弹一下；最后普通点一张、→ 恢复逐张翻
    func runPickedNavTest(outDir: String) {
        let cv = filmstrip.collectionView
        func sel() -> String { cv.selectionIndexPaths.map(\.item).sorted().map { "\($0)" }.joined(separator: ",") }
        func key(_ code: UInt16) {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: view.window?.windowNumber ?? 0, context: nil,
                                           characters: code == 124 ? "\u{F703}" : "\u{F702}", charactersIgnoringModifiers: code == 124 ? "\u{F703}" : "\u{F702}",
                                           isARepeat: false, keyCode: code) else { return }
            view.window?.makeFirstResponder(imageView)
            imageView.keyDown(with: e)
        }
        func report(_ tag: String) { NSLog("PICKNAV %@ | sel=[%@] current=%d", tag, sel(), folder.index) }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.goTo(0) }
        at(0.6) { self.filmstripClicked(1, []); self.filmstripClicked(4, .command); self.filmstripClicked(7, .command); report("0-picked") }
        at(0.5) { key(123); report("1-left from 7 -> 4") }
        at(0.5) { key(123); report("2-left -> 1") }
        at(0.5) { key(123); report("3-left at first -> stays 1") }
        at(0.5) { key(124); report("4-right -> 4") }
        at(0.5) { key(124); report("5-right -> 7"); self.captureWindow(to: "\(outDir)/picked-nav.png", raw: true) }
        at(0.5) { key(124); report("6-right at last -> stays 7") }
        at(0.5) { self.filmstripClicked(2, []); key(124); report("7-plain click 2, right -> 3 single") }
        at(0.6) {
            let urls = [2, 5, 8].map { self.folder.items[$0].url }
            (NSApp.delegate as? AppDelegate)?.application(NSApp, open: urls)
        }
        at(1.5) { report("8-finder open #2 #5 #8") }
        at(0.5) { key(124); report("9-right -> 5") }
        at(0.5) { key(124); report("10-right -> 8") }
        at(0.5) { key(124); report("11-right at last -> stays 8") }
        // 开了循环浏览：选中的最后一张往后回到选中的第一张
        let savedWrap = Self.wrapAround
        at(0.5) { Self.wrapAround = true; key(124); report("12-wrap on, right at last -> 2") }
        at(0.5) { key(123); report("13-wrap on, left at first -> 8") }
        at(0.5) { Self.wrapAround = savedWrap }
        // ⌘W：打开的是照片时一次就关窗口；打开的是文件夹时先回开始页
        at(0.5) {
            let w = self.view.window
            self.closePhotosOrWindow(nil)
            NSLog("PICKNAV 14-cmdW after finder-open photos: windowVisible=%d", w?.isVisible == true ? 1 : 0)
        }
        at(0.6) { NSApp.terminate(nil) }
    }

    /// --multiselecttest <截图目录> <文件夹>：用真的鼠标事件在缩略图栏里 ⇧ 点、⌘ 点、⌃ 点、拖出，
    /// 再对选中的几张拷贝、标记、评分、送进后期软件、导出、删除再放回；每步记录选中了哪几张和结果
    func runMultiSelectTest(outDir: String) {
        let cv = filmstrip.collectionView
        let out = URL(fileURLWithPath: outDir)
        let exportDir = out.appendingPathComponent("export")
        try? FileManager.default.removeItem(at: exportDir)
        func name(_ i: Int) -> String { folder.items.indices.contains(i) ? folder.items[i].url.lastPathComponent : "-" }
        func sel() -> String { cv.selectionIndexPaths.map(\.item).sorted().map { "\($0)" }.joined(separator: ",") }
        func click(_ i: Int, _ mods: NSEvent.ModifierFlags = []) {
            filmstrip.scrollTo(index: i)
            let r = cv.frameForItem(at: i)
            let p = cv.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            func ev(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: at, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            if let e = ev(.leftMouseDown, p) { cv.mouseDown(with: e) }
            if let e = ev(.leftMouseUp, p) { cv.mouseUp(with: e) }
        }
        func report(_ tag: String) {
            NSLog("MSEL %@ | sel=[%@] picked=%d current=%d:%@ shown=%d", tag, sel(), stripPicked.count, folder.index, name(folder.index), folder.count)
        }
        let pb = NSPasteboard.general
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.goTo(0); self.pokeControls() }
        at(0.6) { click(2); report("1-plain click #2") }
        at(0.4) { click(5, .shift); report("2-shift click #5 -> 2..5") }
        at(0.4) { self.pokeControls() }
        at(0.5) { self.captureWindow(to: "\(outDir)/1-range.png", raw: true) }
        at(0.3) { click(3, .command); report("3-cmd click #3 -> drop it") }
        at(0.4) { click(7, .control); report("4-ctrl click #7 -> add it") }
        at(0.4) { click(9, [.shift, .command]); report("5-shift+cmd click #9 -> add 7..9") }
        at(0.4) { click(8); report("6-plain click inside selection keeps it until mouse up -> only #8") }
        at(0.4) { click(1); click(4, .shift); report("7-reselect 1..4") }
        at(0.4) {
            pb.clearContents()
            self.copy(nil)
            let urls = (pb.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
            NSLog("MSEL 8-copy files=[%@]", urls.map(\.lastPathComponent).joined(separator: ","))
        }
        at(0.3) {
            self.toggleMark(nil)
            NSLog("MSEL 9-mark model=%d menu=%@", self.folder.markedCount, self.diagnostics.markMenuTitle)
            self.setRating(3)
        }
        at(0.8) {
            let marked = self.folder.allItems.filter { Marks.isMarked(URL(fileURLWithPath: $0.url.path)) }.map(\.url.lastPathComponent)
            NSLog("MSEL 9b-mark disk=[%@]", marked.joined(separator: ","))
            let rated = self.folder.allItems.filter { Rating.read($0.url) == 3 }.map(\.url.lastPathComponent)
            NSLog("MSEL 10-rating3 disk=[%@]", rated.joined(separator: ","))
            self.debugOpenedFiles = []
            self.diagnostics.open(with: URL(fileURLWithPath: "/System/Applications/Preview.app"))
            NSLog("MSEL 11-open with files=[%@]", (self.debugOpenedFiles ?? []).map(\.lastPathComponent).joined(separator: ","))
            self.debugOpenedFiles = nil
            report("11b-still selected")
        }
        at(0.3) { self.captureWindow(to: "\(outDir)/2-marked.png", raw: true) }
        at(0.3) { self.debugExportTarget = exportDir; Self.exportFolderMoves = false; self.exportToFolder(nil) }
        at(1.5) {
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: exportDir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            NSLog("MSEL 12-export copied=[%@]", files.joined(separator: ","))
            self.debugExportTarget = nil
        }
        at(0.3) { click(2); click(3, .shift); report("13-pick 2..3 to trash") }
        at(0.3) { self.trashCurrent(nil) }
        at(1.2) { report("14-after trash") }
        at(0.3) { self.restoreLastTrash(nil) }
        at(1.5) { report("15-restored") }
        at(0.3) { click(0); click(2, .shift) }
        at(0.3) {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                        windowNumber: self.view.window?.windowNumber ?? 0, context: nil,
                                        characters: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)),
                                        charactersIgnoringModifiers: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)),
                                        isARepeat: false, keyCode: 124) {
                self.imageView.keyDown(with: e)
            }
        }
        at(0.4) { report("16-arrow key collapses selection") }
        at(0.3) {
            click(4); click(6, .shift)
            NSLog("MSEL 17-drag from #5 (in selection)=[%@] from #0 (outside)=[%@]",
                  self.diagnostics.dragURLs(from: 5).map(\.lastPathComponent).joined(separator: ","),
                  self.diagnostics.dragURLs(from: 0).map(\.lastPathComponent).joined(separator: ","))
        }
        at(0.5) { NSApp.terminate(nil) }
    }

    #if FLIPIC_PRO
    /// --wbentrytest <截图目录> <文件夹>：看到第 5 张时点右上角的工作台按钮，工作台应打开这个文件夹并选中第 5 张；
    /// 回看图窗口翻到第 8 张再点，同一个项目里改选第 8 张。设 FLIPIC_WORKBENCH_FILE 用临时项目列表
    func runWorkbenchEntryTest(outDir: String) {
        func button() -> NSButton? {
            func find(_ v: NSView) -> NSButton? {
                if let b = v as? NSButton, b.action == #selector(openWorkbench(_:)) { return b }
                for sv in v.subviews { if let b = find(sv) { return b } }
                return nil
            }
            return find(workbenchBar) ?? find(cornerBar)
        }
        func report(_ tag: String) {
            let wb = WorkbenchWindowController.shared?.workbench
            let sel = wb.flatMap { $0.photos.indices.contains($0.selected) ? $0.photos[$0.selected].url.lastPathComponent : nil } ?? "-"
            NSLog("WBENTRY %@ | viewer=%@ button=%d unlocked=%d | project=%@ photos=%d selected=%@ projects=%d", tag,
                  folder.current?.url.lastPathComponent ?? "-", button() != nil ? 1 : 0, License.isUnlocked ? 1 : 0,
                  wb?.currentProject?.path ?? "-", wb?.photos.count ?? 0, sel, WorkbenchStore.shared.projects.count)
        }
        func shot(_ name: String) {
            guard let w = WorkbenchWindowController.shared?.window,
                  let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.goTo(4); self.pokeControls() }
        at(0.6) { report("0-before"); self.view.window?.makeKeyAndOrderFront(nil); button()?.performClick(nil) }
        at(2.5) { report("1-clicked at #5"); shot("wb-1") }
        at(0.3) {
            let wb = WorkbenchWindowController.shared?.workbench
            NSLog("WBENTRY 1b-layout middle=%d preview=%.0f grid=%.0f frames=%@", wb?.previewInMiddle == true ? 1 : 0,
                  wb?.previewWidth ?? 0, wb?.gridWidth ?? 0, wb?.debugSplitFrames ?? "-")
            wb?.togglePreviewSide()
        }
        at(0.8) {
            let wb = WorkbenchWindowController.shared?.workbench
            NSLog("WBENTRY 1c-swapped middle=%d preview=%.0f grid=%.0f frames=%@", wb?.previewInMiddle == true ? 1 : 0,
                  wb?.previewWidth ?? 0, wb?.gridWidth ?? 0, wb?.debugSplitFrames ?? "-")
            shot("wb-right")
            wb?.togglePreviewSide()
        }
        at(0.8) {
            let wb = WorkbenchWindowController.shared?.workbench
            NSLog("WBENTRY 1d-back middle=%d preview=%.0f grid=%.0f", wb?.previewInMiddle == true ? 1 : 0, wb?.previewWidth ?? 0, wb?.gridWidth ?? 0)
        }
        // 工作台里的看图功能：宫格里按 R、=，大图跟着转、放大；⌘C、打开方式、导出、右键菜单、拖出、保存旋转
        func wbKey(_ chars: String, _ code: UInt16) {
            guard let wbc = WorkbenchWindowController.shared, let wb = wbc.workbench,
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wbc.window?.windowNumber ?? 0,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
            wb.center.grid.keyDown(with: e)
        }
        at(0.3) {
            guard let wb = WorkbenchWindowController.shared?.workbench else { return }
            wbKey("r", 15)
            wbKey("=", 24); wbKey("=", 24)
            let v = wb.inspector.preview
            NSLog("WBENTRY 5-grid R and == : turns=%d fit=%d zoom=%.2f", v.rotationTurns, v.isFit ? 1 : 0, v.viewState.zoom)
        }
        at(0.6) { shot("wb-rotated-zoomed") }
        at(0.3) {
            guard let wb = WorkbenchWindowController.shared?.workbench else { return }
            NSPasteboard.general.clearContents()
            wb.copy(nil)
            let urls = (NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
            WorkbenchViewController.debugOpened = []
            let it = NSMenuItem(); it.representedObject = URL(fileURLWithPath: "/System/Applications/Preview.app")
            wb.openWithApp(it)
            let menu = wb.contextMenu().items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: ",")
            let drag = (wb.center.collectionView(wb.center.grid, pasteboardWriterForItemAt: IndexPath(item: 2, section: 0)) as? NSURL)?.lastPathComponent ?? "-"
            NSLog("WBENTRY 6-copy=[%@] openWith=[%@] drag#3=%@ menu=[%@]", urls.map(\.lastPathComponent).joined(separator: ","),
                  (WorkbenchViewController.debugOpened ?? []).map(\.lastPathComponent).joined(separator: ","), drag, menu)
            WorkbenchViewController.debugOpened = nil
            let exp = URL(fileURLWithPath: outDir).appendingPathComponent("wb-export")
            try? FileManager.default.removeItem(at: exp)
            WorkbenchViewController.debugExportTarget = exp
            wb.exportToFolder(nil)
        }
        at(1.2) {
            let exp = URL(fileURLWithPath: outDir).appendingPathComponent("wb-export")
            NSLog("WBENTRY 7-export=[%@]", ((try? FileManager.default.contentsOfDirectory(atPath: exp.path)) ?? []).sorted().joined(separator: ","))
            WorkbenchViewController.debugExportTarget = nil
            guard let wb = WorkbenchWindowController.shared?.workbench, let u = wb.selectedPhotoURL else { return }
            let before = ImageLoader.shared.info(for: u)?.pixelSize ?? .zero
            NSLog("WBENTRY 8-before save %@ %.0fx%.0f", u.lastPathComponent, before.width, before.height)
            wb.saveRotation(nil)
        }
        at(0.1) {
            // 工具条：鼠标在大图上动就出现，按钮点了作用在大图上
            guard let wb = WorkbenchWindowController.shared?.workbench else { return }
            wb.inspector.toolbar.reveal()
        }
        at(0.5) {
            guard let wb = WorkbenchWindowController.shared?.workbench else { return }
            NSLog("WBENTRY 8b-toolbar visible=%d alpha=%.1f", wb.inspector.toolbar.isHidden ? 0 : 1, wb.inspector.toolbar.alphaValue)
            shot("wb-toolbar")
        }
        at(1.4) {
            guard let wb = WorkbenchWindowController.shared?.workbench, let u = wb.selectedPhotoURL else { return }
            ImageLoader.shared.evict(url: u)
            let after = ImageLoader.shared.info(for: u)?.pixelSize ?? .zero
            NSLog("WBENTRY 9-after save %@ %.0fx%.0f turns now=%d", u.lastPathComponent, after.width, after.height, wb.inspector.preview.rotationTurns)
            shot("wb-saved")
        }
        at(0.3) { self.view.window?.makeKeyAndOrderFront(nil); self.goTo(7) }
        at(0.6) { self.view.window?.makeKeyAndOrderFront(nil); button()?.performClick(nil) }
        at(1.5) { report("2-clicked at #8 (same project)"); shot("wb-2") }
        at(0.3) {
            guard let wbc = WorkbenchWindowController.shared, let wb = wbc.workbench else { return }
            if let c = wb.cellIndex(of: 10) { wb.select(cell: c) }
            wbc.window?.makeKeyAndOrderFront(nil)
            NSLog("WBENTRY 3-workbench picked %@, key=%d", wb.selectedPhotoURL?.lastPathComponent ?? "-", NSApp.keyWindow === wbc.window ? 1 : 0)
            (NSApp.delegate as? AppDelegate)?.backToViewer(from: wbc)
        }
        at(0.8) { report("4-back to viewer (shows workbench pick, no reload)"); self.captureWindow(to: "\(outDir)/viewer-back.png", raw: true) }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --wbviewertest <截图目录> <文件夹>：工作台里的实况照片、复制图中文字、重命名（连同 MOV）、壁纸（不真换）、幻灯片、右键菜单
    func runWorkbenchViewerTest(outDir: String) {
        func shot(_ name: String) {
            guard let w = WorkbenchWindowController.shared?.window,
                  let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        var wb: WorkbenchViewController? { WorkbenchWindowController.shared?.workbench }
        func pick(_ name: String) {
            guard let wb, let p = wb.photos.firstIndex(where: { $0.url.lastPathComponent == name }), let c = wb.cellIndex(of: p) else { NSLog("WBVIEW pick %@ missing", name); return }
            wb.select(cell: c)
        }
        let dir = folder.current?.url.deletingLastPathComponent()
        func files() -> String { ((try? FileManager.default.contentsOfDirectory(atPath: dir?.path ?? "")) ?? []).sorted().joined(separator: ",") }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        WorkbenchViewController.debugSkipWallpaper = true
        WorkbenchViewController.debugNoFullScreen = true
        at(0.0) { (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: self.folder.current?.url, in: self.view.window) }
        at(2.5) { NSLog("WBVIEW 0 photos=%d mode=%@ files=%@", wb?.photos.count ?? 0, "\(wb?.mode as Any)", files()); pick("LIVE_0001.JPG") }
        at(1.0) { wb?.playLivePhoto(nil) }
        at(0.8) {
            NSLog("WBVIEW 1-live played=%@ viewShown=%d host=%@", WorkbenchViewController.debugLivePlayed?.lastPathComponent ?? "-",
                  wb?.liveView?.isHidden == false ? 1 : 0, wb?.liveView?.superview.map { "\(type(of: $0))" } ?? "-")
            shot("p2-live")
        }
        at(0.3) { pick("PLAIN_0003.jpg"); wb?.playLivePhoto(nil) }
        at(0.6) { NSLog("WBVIEW 1b-plain liveHidden=%d (expect 1, flash 不是实况)", wb?.liveView?.isHidden != false ? 1 : 0); shot("p2-notlive") }
        at(0.3) { pick("text.png"); wb?.copyAllText(nil) }
        at(4.0) { NSLog("WBVIEW 2-text=[%@]", (WorkbenchViewController.debugCopiedText ?? "-").replacingOccurrences(of: "\n", with: " | ")) }
        at(0.3) { pick("LIVE_0002.JPG"); wb?.renameSelected(to: "Trip 01") }
        at(1.5) { NSLog("WBVIEW 3-rename selected=%@ files=%@", wb?.selectedPhotoURL?.lastPathComponent ?? "-", files()); shot("p2-renamed") }
        at(0.3) { wb?.renameSelected(to: "LIVE_0001") }
        at(1.5) { NSLog("WBVIEW 3b-clash selected=%@", wb?.selectedPhotoURL?.lastPathComponent ?? "-") }
        at(0.3) { wb?.setWallpaper(nil) }
        at(0.3) { NSLog("WBVIEW 4-wallpaper=%@", WorkbenchViewController.debugWallpaper?.lastPathComponent ?? "-") }
        at(0.3) {
            guard let wb else { return }
            NSLog("WBVIEW 5-menu=[%@]", wb.contextMenu().items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: ","))
            pick("PLAIN_0003.jpg")
            _ = wb.perform(.slideshow)
            NSLog("WBVIEW 6-slideshow on=%d mode=%@ at=%@", wb.slideshowActive ? 1 : 0, "\(wb.mode)", wb.selectedPhotoURL?.lastPathComponent ?? "-")
        }
        at(3.4) { NSLog("WBVIEW 6b +3s at=%@", wb?.selectedPhotoURL?.lastPathComponent ?? "-"); shot("p2-slide") }
        at(3.1) { NSLog("WBVIEW 6c +6s at=%@", wb?.selectedPhotoURL?.lastPathComponent ?? "-"); wb?.leaveSingle() }
        at(0.5) { NSLog("WBVIEW 7-stopped on=%d mode=%@", wb?.slideshowActive == true ? 1 : 0, "\(wb?.mode as Any)") }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --themeshot <截图目录> <文件夹>：浅色、深色外观下工作台（宫格 + 大图、单张）、设置、关于各截一张；用户原来的外观设置最后写回
    func runThemeShots(outDir: String) {
        var wb: WorkbenchViewController? { WorkbenchWindowController.shared?.workbench }
        let saved = UserDefaults.standard.object(forKey: "appearanceMode")
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func shot(_ w: NSWindow?, _ name: String) {
            guard let w, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else {
                NSLog("THEMESHOT %@ failed", name); return
            }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            NSLog("THEMESHOT %@ saved", name)
        }
        func about() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.title == L10n.t("menu.about", "关于 Flipic") } }
        at(0.0) { (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: self.folder.current?.url, in: self.view.window) }
        for mode in [Theme.Mode.light, .dark] {
            let tag = mode == .light ? "light" : "dark"
            at(3.0) { Theme.mode = mode; wb?.setMode(.gridPreview); wb?.select(cell: 1); WorkbenchWindowController.shared?.window?.orderFrontRegardless() }
            at(1.5) { shot(WorkbenchWindowController.shared?.window, "\(tag)-workbench") }
            at(0.2) { wb?.setMode(.single) }
            at(1.2) { shot(WorkbenchWindowController.shared?.window, "\(tag)-single"); wb?.setMode(.compare) }
            at(1.2) { shot(WorkbenchWindowController.shared?.window, "\(tag)-compare"); wb?.setMode(.gridPreview) }
            at(0.3) { SettingsWindowController.shared.show(.general); SettingsWindowController.shared.window?.orderFrontRegardless() }
            at(1.0) { shot(SettingsWindowController.shared.window, "\(tag)-settings"); SettingsWindowController.shared.show(.shortcuts) }
            at(0.8) { shot(SettingsWindowController.shared.window, "\(tag)-shortcuts"); SettingsWindowController.shared.window?.orderOut(nil); self.showAbout(nil) }
            at(1.0) { shot(about(), "\(tag)-about"); about()?.orderOut(nil); shot(self.view.window, "\(tag)-viewer"); self.view.window?.orderFrontRegardless(); self.toggleCompare(nil) }
            at(1.2) { shot(self.view.window, "\(tag)-viewer-compare"); self.toggleCompare(nil) }
        }
        at(0.5) {
            if let saved { UserDefaults.standard.set(saved, forKey: "appearanceMode") } else { UserDefaults.standard.removeObject(forKey: "appearanceMode") }
            NSApp.terminate(nil)
        }
    }

    /// --wbnoviewertest <输出目录> <文件夹>：开着工作台把看图窗口关掉，之后菜单里哪些项没人接（灰掉），
    /// 双击宫格进单张、⌥⌘B 回看图还管不管用
    func runWorkbenchNoViewerTest(outDir: String) {
        var wb: WorkbenchViewController? { WorkbenchWindowController.shared?.workbench }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func dead(_ tag: String) {
            var out: [String] = []
            func walk(_ m: NSMenu, _ path: String) {
                m.update()
                for it in m.items {
                    if let sub = it.submenu { walk(sub, path + it.title + ">"); continue }
                    guard let a = it.action, !it.isSeparatorItem else { continue }
                    // 工作台窗口是 key 时 nil target 的菜单项交给谁：第一响应者一路往上、窗口代理、NSApp、AppDelegate
                    var target: AnyObject? = it.target
                    if target == nil, let w = WorkbenchWindowController.shared?.window {
                        var r: NSResponder? = w.firstResponder
                        while let x = r, target == nil { if x.responds(to: a) { target = x }; r = x.nextResponder }
                        if target == nil, let d = w.delegate as AnyObject?, d.responds(to: a) { target = d }
                        if target == nil, NSApp.responds(to: a) { target = NSApp }
                        if target == nil, let d = NSApp.delegate as AnyObject?, d.responds(to: a) { target = d }
                    }
                    if target == nil { out.append("\(path)\(it.title)[\(NSStringFromSelector(a))]\(target == nil ? " no-target" : " disabled")") }
                }
            }
            if let m = NSApp.mainMenu { walk(m, "") }
            NSLog("WBNOVIEW %@ key=%@ dead=%d", tag, NSApp.keyWindow.map { "\(type(of: $0.windowController as Any))" } ?? "-", out.count)
            for l in out { NSLog("WBNOVIEW   %@", l) }
        }
        at(0.0) { (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: self.folder.current?.url, in: self.view.window) }
        at(3.0) { wb?.setMode(.grid); wb?.select(cell: 0); WorkbenchWindowController.shared?.window?.makeKeyAndOrderFront(nil); dead("1-viewer open") }
        at(0.5) { self.view.window?.performClose(nil) }
        at(0.8) {
            WorkbenchWindowController.shared?.window?.makeKeyAndOrderFront(nil)
            NSLog("WBNOVIEW viewer windows visible=%d", NSApp.windows.filter { $0.windowController is ViewerWindowController && $0.isVisible }.count)
            dead("2-viewer closed")
        }
        at(0.3) {
            if let g = wb?.center.grid, let v = g.item(at: IndexPath(item: 2, section: 0))?.view, let w = g.window {
                let wp = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
                for n in [1, 2] { for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1) { w.sendEvent(e) }
                } }
            }
        }
        at(0.8) { NSLog("WBNOVIEW 3-double-click mode=%@ selected=%@", "\(wb?.mode as Any)", wb?.selectedPhotoURL?.lastPathComponent ?? "-") }
        at(0.3) {
            let ok = NSApp.sendAction(#selector(ViewerViewController.showShortcuts(_:)), to: nil, from: nil)
            NSLog("WBNOVIEW 3b-快捷键说明 handled=%d settingsVisible=%d", ok ? 1 : 0, SettingsWindowController.shared.window?.isVisible == true ? 1 : 0)
            SettingsWindowController.shared.window?.orderOut(nil)
        }
        at(0.3) {
            let ok = NSApp.sendAction(#selector(ViewerViewController.showAbout(_:)), to: nil, from: nil)
            let about = NSApp.windows.filter { $0.isVisible && $0.title == L10n.t("menu.about", "关于 Flipic") }
            NSLog("WBNOVIEW 3c-关于 handled=%d aboutVisible=%d", ok ? 1 : 0, about.count)
            about.forEach { $0.orderOut(nil) }
        }
        at(0.3) { if let wb = WorkbenchWindowController.shared { (NSApp.delegate as? AppDelegate)?.backToViewer(from: wb) } }
        at(1.0) {
            let viewers = NSApp.windows.filter { $0.windowController is ViewerWindowController && $0.isVisible }
            NSLog("WBNOVIEW 4-⌥⌘B viewer windows visible=%d key=%@ shown=%@", viewers.count,
                  NSApp.keyWindow.map { "\(type(of: $0.windowController as Any))" } ?? "-",
                  (viewers.first?.windowController as? ViewerWindowController)?.currentPhotoURL?.lastPathComponent ?? "-")
        }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --wbtrashracetest <输出目录> <文件夹>：回到工作台窗口时会在后台对一遍磁盘，这时连着删照片，
    /// 对完的旧结果不能把刚删掉的照片放回列表；之后接着删下一张要能删掉
    func runWorkbenchTrashRaceTest(outDir: String) {
        var wb: WorkbenchViewController? { WorkbenchWindowController.shared?.workbench }
        let fm = FileManager.default
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        var deleted: [URL] = []
        func report(_ tag: String) {
            guard let wb else { return }
            let ghosts = deleted.filter { u in wb.photos.contains { $0.url == u } }
            NSLog("WBRACE %@ photos=%d selected=%@ selectedExists=%d ghosts=%d undo=%d last=[%@]", tag, wb.photos.count,
                  wb.selectedPhotoURL?.lastPathComponent ?? "-", wb.selectedPhotoURL.map { fm.fileExists(atPath: $0.path) ? 1 : 0 } ?? -1,
                  ghosts.count, wb.trashStack.count, wb.lastTrashLog.joined(separator: ","))
        }
        at(0.0) { (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: self.folder.current?.url, in: self.view.window) }
        at(4.0) { wb?.setMode(.grid); wb?.select(cell: 0); report("0-start") }
        for i in 1...3 {
            // 和切回 App 时一样：窗口变成 key，后台开始对磁盘；紧接着按删除
            at(1.5) {
                if let u = wb?.selectedPhotoURL { deleted.append(u) }
                if let w = WorkbenchWindowController.shared?.window { WorkbenchWindowController.shared?.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: w)) }
                wb?.trashSelection()
            }
            at(3.0) { report("\(i)-after reload+trash") }
        }
        at(0.5) { if let u = wb?.selectedPhotoURL { deleted.append(u) }; wb?.trashSelection() }
        at(2.0) { report("4-plain trash after") }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --wbfocustest <截图目录> <文件夹>：宫格 + 大图里，先点大图、再点宫格另一格，之后 → 和 = 还管不管用（事件走窗口，和真鼠标键盘一样）
    func runWorkbenchFocusTest(outDir: String) {
        func shot(_ name: String) {
            guard let w = WorkbenchWindowController.shared?.window,
                  let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        var wb: WorkbenchViewController? { WorkbenchWindowController.shared?.workbench }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func click(_ v: NSView, _ p: NSPoint? = nil, count: Int = 1) {
            guard let w = v.window else { return }
            let wp = v.convert(p ?? NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) { w.sendEvent(e) }
            }
        }
        func key(_ chars: String, _ code: UInt16) {
            guard let w = wb?.view.window,
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code >= 123 ? [.numericPad, .function] : [], timestamp: 0,
                                           windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                           isARepeat: false, keyCode: code) else { return }
            w.sendEvent(e)
        }
        // ⌘ 快捷键走主菜单，和真按键一样：菜单项灰掉时什么都不做
        func cmd(_ chars: String, _ code: UInt16) {
            guard let w = wb?.view.window,
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: w.windowNumber,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
            if NSApp.mainMenu?.performKeyEquivalent(with: e) != true { w.sendEvent(e) }
        }
        func report(_ tag: String) {
            guard let wb else { return }
            let fr = wb.view.window?.firstResponder.map { "\(type(of: $0))" } ?? "-"
            let s = wb.inspector.preview.viewState
            NSLog("WBFOCUS %@ responder=%@ selected=%@ preview=%@", tag, fr, wb.selectedPhotoURL?.lastPathComponent ?? "-",
                  s.fit ? "fit" : String(format: "x%.2f", s.zoom))
        }
        func cell(_ c: Int) -> NSView? { wb?.center.grid.item(at: IndexPath(item: c, section: 0))?.view }
        at(0.0) { (NSApp.delegate as? AppDelegate)?.showWorkbench(opening: self.folder.current?.url, in: self.view.window) }
        at(2.5) { wb?.setMode(.gridPreview); wb?.select(cell: 0) }
        at(1.0) { report("0-start"); shot("f0") }
        at(0.1) { if let p = wb?.inspector.preview { click(p) }; report("1-clickPreview") }
        at(0.3) { key("=", 24); report("2-zoomKey") }
        at(0.5) { if let c = cell(2) { click(c) }; report("3-clickCell2") }
        at(0.5) { key("=", 24); report("4-zoomKey") }
        at(0.5) { key(String(UnicodeScalar(NSRightArrowFunctionKey)!), 124); report("5-right") }
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!), left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        func rating() -> Int { wb?.selectedPhoto?.rating ?? 0 }
        // 宫格 + 大图，宫格有焦点：方向键和 0 按看图窗口的设置
        at(0.5) { if let c = cell(1) { click(c) }; NSLog("WBFOCUS hint=%@", wb?.center.debugHint ?? "-"); report("A0-gridPreview clickCell1") }
        at(0.5) { key(up, 126); report("A1-up (expect zoom, same photo)") }
        at(0.5) { key(up, 126); report("A2-up (expect more zoom)") }
        at(0.5) { key(down, 125); report("A3-down (expect zoom out)") }
        at(0.5) { key(right, 124); report("A4-right (expect next)") }
        at(0.5) { key(left, 124 - 1); report("A5-left (expect prev)") }
        at(0.3) { wb?.rate(3) }
        at(0.3) { key("0", 29); report("A6-0 rating=\(rating()) (expect zoom at pointer, rating stays 3)") }
        at(0.3) { wb?.rate(0) }
        at(0.3) { cmd("=", 24); report("A7-cmdEquals") }
        // 只有宫格：方向键在宫格里移动，0 清除星级
        at(0.5) { wb?.setMode(.grid) }
        at(0.5) { if let c = cell(3) { click(c) }; NSLog("WBFOCUS hint=%@", wb?.center.debugHint ?? "-"); report("B0-grid clickCell3") }
        at(0.5) { key(up, 126); report("B1-up (expect cell1, row up)") }
        at(0.3) { wb?.rate(4) }
        at(0.3) { key("0", 29); report("B2-0 rating=\(rating()) (expect 0)") }
        at(0.5) { key(right, 124); report("B3-right (expect next)") }
        // 自定义：放大改成 Z，宫格 + 大图里 Z 放大，↑ 没分配给别的就回到换行
        let saved = [ShortcutAction.zoomIn].map { ($0, Shortcuts.isCustomized($0), Shortcuts.combo(for: $0)) }
        at(0.5) { wb?.setMode(.gridPreview); Shortcuts.set(KeyCombo(keyCode: 6, chars: "z"), for: .zoomIn) }
        at(0.5) { if let c = cell(3) { click(c) }; NSLog("WBFOCUS hint=%@", wb?.center.debugHint ?? "-"); report("C0-custom clickCell3") }
        at(0.5) { key("z", 6); report("C1-Z (expect zoom)") }
        at(0.5) { key(up, 126); report("C2-up unassigned (expect row up -> cell1)") }
        at(0.5) {
            for (a, was, c) in saved { Shortcuts.set(was ? c : a.defaultCombo, for: a) }
            NSLog("WBFOCUS restored zoomIn customized=%d", Shortcuts.isCustomized(.zoomIn) ? 1 : 0)
        }
        // 滚轮跟着鼠标：先在宫格上滚，紧接着在大图上滚，再回宫格；系统分发和按鼠标分发各跑一遍
        func wheel(over v: NSView, _ dy: Int32, phase: Int64) {
            guard let w = v.window else { return }
            let wp = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
            let sp = w.convertPoint(toScreen: wp)
            let flipped = CGPoint(x: sp.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - sp.y)
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
            cg.location = flipped
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
            cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w.windowNumber))
            cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w.windowNumber))
            guard let e = NSEvent(cgEvent: cg) else { return }
            w.sendEvent(e)
        }
        func gridY() -> Int { Int(wb?.center.gridScrollView.contentView.bounds.origin.y ?? -1) }
        func wheelReport(_ tag: String) {
            let s = wb?.inspector.preview.viewState
            NSLog("WBFOCUS %@ gridY=%d preview=%@", tag, gridY(), s.map { $0.fit ? "fit" : String(format: "x%.2f", $0.zoom) } ?? "-")
        }
        for system in [true, false] {
            let tag = system ? "W-system" : "W-routed"
            at(0.5) { WorkbenchWindow.debugSystemRouting = system; wb?.setMode(.gridPreview); wb?.select(cell: 0)
                      wb?.center.gridScrollView.contentView.scroll(to: .zero); wb?.inspector.preview.fit(animate: false) }
            at(0.5) {
                wheelReport("\(tag) 0-start")
                if let g = wb?.center.gridScrollView {
                    NSLog("WBFOCUS grid photos=%d docH=%d clipH=%d target(grid)=%@ target(preview)=%@", wb?.photos.count ?? 0,
                          Int(g.documentView?.frame.height ?? 0), Int(g.contentView.bounds.height),
                          wb?.scrollTarget(at: g.convert(NSPoint(x: g.bounds.midX, y: g.bounds.midY), to: nil)).map { "\(type(of: $0))" } ?? "nil",
                          wb.flatMap { w in w.scrollTarget(at: w.inspector.preview.convert(NSPoint(x: w.inspector.preview.bounds.midX, y: w.inspector.preview.bounds.midY), to: nil)) }.map { "\(type(of: $0))" } ?? "nil")
                }
            }
            at(0.1) { if let g = wb?.center.gridScrollView { wheel(over: g, -20, phase: 1); wheel(over: g, -20, phase: 2); wheel(over: g, -20, phase: 2) } }
            at(0.1) { wheelReport("\(tag) 1-gridScrolled (expect gridY>0)") }
            at(0.05) { if let p = wb?.inspector.preview { wheel(over: p, -20, phase: 2); wheel(over: p, -20, phase: 2) } }
            at(0.1) { wheelReport("\(tag) 2-overPreview same gesture (want: preview zooms, gridY same)") }
            at(0.05) { if let g = wb?.center.gridScrollView { wheel(over: g, -20, phase: 4) } }
            at(0.6) { if let p = wb?.inspector.preview { wheel(over: p, -20, phase: 1); wheel(over: p, -20, phase: 2) } }
            at(0.1) { wheelReport("\(tag) 3-newGestureOverPreview") }
            at(0.05) { if let g = wb?.center.gridScrollView { wheel(over: g, -20, phase: 2); wheel(over: g, -20, phase: 2) } }
            at(0.1) { wheelReport("\(tag) 4-overGrid same gesture (want: preview same; routed drops rest of photo gesture)") }
            at(0.05) { if let p = wb?.inspector.preview { wheel(over: p, 0, phase: 4) } }
        }
        at(0.3) { WorkbenchWindow.debugSystemRouting = false }
        // 单张不变：↑ 放大
        at(0.5) { wb?.setMode(.single) }
        at(0.8) { key(up, 126); NSLog("WBFOCUS D1-single up: %@ selected=%@", wb?.center.debugSingleState ?? "-", wb?.selectedPhotoURL?.lastPathComponent ?? "-") }
        at(0.5) { NSApp.terminate(nil) }
    }
    #endif

    /// --comparetest <截图目录> <文件夹>：C 进入两格对比、在当前格放大（另一格同步）、→ 换候选、Tab 换格并按 P、⇧C 四格、Esc 退出
    func runCompareTest(outDir: String) {
        func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
            guard let target = view.window?.firstResponder as? NSView,
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
            target.keyDown(with: e)
        }
        func fmt(_ s: ZoomableImageView.ViewState) -> String {
            s.fit ? "fit" : String(format: "x%.2f@(%.3f,%.3f)", s.zoom, s.center.x, s.center.y)
        }
        func report(_ tag: String) {
            let panes = compareView?.panes ?? []
            let bytes = panes.compactMap { $0.imageView.debugImage }.reduce(0) { $0 + $1.bytesPerRow * $1.height }
            NSLog("CMP %@ footprint=%.1f MiB paneBitmaps=%ld bytes", tag, BenchProbe.footprintMB(), bytes)
            NSLog("CMP %@ | panes=%d active=%d current=%@ main=%@ | %@", tag, panes.count, diagnostics.compareActive,
                  folder.current?.url.lastPathComponent ?? "-", imageView.isHidden ? "hidden" : "shown",
                  panes.map { "[\($0.photoIndex) \(fmt($0.imageView.viewState)) img=\($0.imageView.debugImage?.width ?? 0)/\(Int($0.imageView.pixelSize.width)) \($0.debugInfo)]" }.joined(separator: " "))
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.goTo(0) }
        at(0.8) { key("c", 8) }
        at(1.2) { report("1-C two panes"); self.captureWindow(to: "\(outDir)/1-two.png", raw: true) }
        at(0.2) {
            guard let p = self.compareView?.panes[self.diagnostics.compareActive] else { return }
            p.imageView.debugToggle(at: CGPoint(x: p.bounds.width * 0.3, y: p.bounds.height * 0.4))
        }
        at(1.2) { report("2-zoomed active pane (other follows)"); self.captureWindow(to: "\(outDir)/2-zoomed.png", raw: true) }
        at(0.2) { self.diagnostics.withOptionHeld { self.compareView?.panes[0].imageView.debugPan(dx: 60, dy: 0) } }
        at(0.4) { report("2a-option-drag left pane only") }
        at(0.2) { self.compareView?.panes[1].imageView.debugPan(dx: 0, dy: 40) }
        at(0.4) { report("2b-drag right pane: both move, left keeps its offset") }
        at(0.2) { key("L", 37, .shift) }
        at(0.3) { self.compareView?.panes[1].imageView.debugPan(dx: 0, dy: 40) }
        at(0.4) { report("2c-sync off: right moves alone") }
        at(0.2) { key("L", 37, .shift) }
        at(0.3) { self.compareView?.panes[1].imageView.debugPan(dx: 0, dy: -40) }
        at(0.4) { report("2d-sync on again: both move, offsets kept") }
        at(0.2) { key("", 124) }
        at(1.2) { report("3-right arrow: candidate changes, keeps zoom") }
        at(0.2) { key("\t", 48) }
        at(0.4) { key("p", 35) }
        at(0.6) { report("4-tab to left pane, P marks it") }
        at(0.2) { key("C", 8, .shift) }
        at(1.5) { report("5-shift-C four panes"); self.captureWindow(to: "\(outDir)/3-four.png", raw: true) }
        // 用户报的崩溃：四格时按 C。先 Tab 到第 4 格，缩成两格后它那张要留在第 2 格
        at(0.2) {
            for _ in 0..<4 where self.diagnostics.compareActive < (self.compareView?.panes.count ?? 1) - 1 { key("\t", 48) }
        }
        at(0.3) { report("5a-active on last pane") }
        at(0.2) { key("c", 8) }
        at(1.2) { report("5b-C in four panes: shrinks to two, keeps active photo"); self.captureWindow(to: "\(outDir)/3b-four-to-two.png", raw: true) }
        at(0.2) { key("c", 8) }
        at(1.0) { report("5c-C again: exits") }
        at(0.2) { key("C", 8, .shift) }
        at(1.2) { report("5d-shift-C from single: four panes") }
        at(0.2) { key("\u{1B}", 53) }
        at(1.0) { report("6-Esc exits to single view"); self.captureWindow(to: "\(outDir)/4-exit.png", raw: true) }
        at(0.3) { if self.folder.current?.marked == true { self.toggleMark(nil) } }
        if folder.count >= 9 {
            var failures = 0
            func check(_ result: Bool, _ message: String) {
                if !result { failures += 1; NSLog("CMP FAIL %@", message) }
            }
            at(0.5) {
                self.filmstrip.collectionView.selectionIndexPaths = Set((0..<min(11, self.folder.count)).map { IndexPath(item: $0, section: 0) })
                key("c", 8)
                check(self.compareView?.panes.map(\.photoIndex) == Array(0..<9), "C honors ordered picks up to nine")
            }
            at(4) {
                report("7-nine selected")
                guard let grid = self.compareView, grid.panes.count == 9 else { check(false, "nine panes"); return }
                self.captureWindow(to: "\(outDir)/5-nine.png", raw: true)
                check(grid.panes.allSatisfy { $0.imageView.debugHasImage }, "all nine previews loaded")
                check(grid.panes.allSatisfy {
                    let pixels = $0.imageView.pixelSizeOfDisplayedImage
                    return max(pixels.width, pixels.height) <= 2048
                }, "large grids bound decoded pixels even on cache hits")
                for _ in 1..<9 { key("\t", 48) }
                check(self.folder.index == 8 && self.view.window?.firstResponder === grid.panes[8].imageView &&
                      grid.panes[8].debugInfo.contains(self.folder.items[8].url.lastPathComponent), "Tab selects ninth photo and info")
                self.zoomActual(nil)
            }
            at(2) {
                guard let grid = self.compareView, grid.panes.count == 9 else { check(false, "zoom retains grid"); return }
                report("8-nine zoomed")
                let zoom = grid.panes[8].imageView.viewState
                check(!zoom.fit && grid.panes.allSatisfy { abs($0.imageView.viewState.zoom - zoom.zoom) < 0.02 }, "nine synchronized panes")
                key("L", 37, .shift)
                self.zoomFit(nil)
                check(grid.panes[8].imageView.viewState.fit && !grid.panes[0].imageView.viewState.fit, "independent menu zoom follows active pane")
                key("L", 37, .shift)
                key("C", 8, .shift)
                check(grid.panes.count == 4 && self.folder.index == 8, "shrink to four retains active photo")
                for count in [2, 3, 4, 5, 6, 7, 8, 9] {
                    let command = NSMenuItem(title: "", action: #selector(self.compareCount(_:)), keyEquivalent: "")
                    command.tag = count
                    self.compareCount(command)
                    self.view.layoutSubtreeIfNeeded()
                    check(self.validateMenuItem(command) && command.state == .on && grid.panes.count == count &&
                          Set(grid.panes.map(\.photoIndex)).count == count && self.folder.index == 8 &&
                          grid.panes.allSatisfy { !$0.frame.isEmpty && grid.bounds.contains($0.frame) }, "layout and menu \(count)")
                }
                key("\u{1B}", 53)
                check(self.compareView == nil && self.view.window?.firstResponder === self.imageView, "Escape restores canvas focus")
            }
            at(0.5) {
                report("9-after exit")
                NSLog("CMP summary failures=%d", failures)
                if failures > 0 { exit(1) }
            }
        }
        at(0.8) { NSApp.terminate(nil) }
    }

    /// --straightentest <截图目录> <文件夹>：文件夹里要有 photo.jpg、quarter.jpg、cam.ARW（测试会改动它们）。
    /// 拉直 5° 截图 → 完成 → 翻页被拦下（取消）→ 另存一份 → 90° 覆盖原图（无损）→ RAW 拉直另存 JPEG → 每次询问的对话框。
    /// 测完恢复原来的设置
    func runStraightenTest(outDir: String, folder path: String) {
        let savedTarget = Straighten.saveTarget, savedRemind = Straighten.remindUnsaved
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func go(_ name: String) { if let i = folder.items.firstIndex(where: { $0.url.lastPathComponent == name }) { goTo(i) } }
        func shotSheet(_ sheet: NSWindow?, _ out: String) {
            guard let sheet, let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(sheet.windowNumber),
                                                                [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        func meta(_ name: String) -> String {
            let u = URL(fileURLWithPath: path).appendingPathComponent(name)
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return "\(name)=missing" }
            let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            return String(format: "%@=%dx%d orient=%d model=%@ type=%@", name, p["PixelWidth"] as? Int ?? 0, p["PixelHeight"] as? Int ?? 0,
                          p[kCGImagePropertyOrientation as String] as? Int ?? 1, tiff?[kCGImagePropertyTIFFModel as String] as? String ?? "-",
                          (CGImageSourceGetType(src) as String?) ?? "-")
        }
        at(0.3) { self.open(url: URL(fileURLWithPath: path)) }
        at(1.5) {
            Straighten.remindUnsaved = true
            Straighten.saveTarget = .ask
            go("photo.jpg")
        }
        at(1.5) {
            NSLog("STRAIGHTEN 0 before: %@ px=%@", self.folder.current?.url.lastPathComponent ?? "-", NSStringFromSize(self.imageView.pixelSize))
            self.straighten(nil)
            self.nudgeStraighten(to: 5)
        }
        at(0.8) {
            NSLog("STRAIGHTEN 1 live: bar=%@ deg=%.1f grid=%d px=%@", self.rotationBar.debugRow, self.imageView.fineDegrees,
                  self.imageView.isCropping ? 1 : 0, NSStringFromSize(self.imageView.pixelSize))
            self.captureWindow(to: "\(outDir)/1-straighten-live.png", raw: true)
            self.finishStraighten(apply: true)
        }
        at(1.0) {
            let k = Straighten.cropScale(width: 8256, height: 5504, degrees: 5)
            NSLog("STRAIGHTEN 2 done: bar=%@ deg=%.1f pending=%d px=%@ expect=%dx%d", self.rotationBar.debugRow, self.imageView.fineDegrees,
                  self.imageView.hasPendingRotation ? 1 : 0, NSStringFromSize(self.imageView.pixelSize), Int(8256 * k), Int(5504 * k))
            self.captureWindow(to: "\(outDir)/2-pending-bar.png", raw: true)
            self.navigate(1)
        }
        at(0.8) {
            let sheet = self.view.window?.attachedSheet
            NSLog("STRAIGHTEN 3 navigate held: sheet=%d current=%@", sheet != nil ? 1 : 0, self.folder.current?.url.lastPathComponent ?? "-")
            shotSheet(sheet, "\(outDir)/3-unsaved-prompt.png")
            if let sheet { self.view.window?.endSheet(sheet, returnCode: .alertThirdButtonReturn) }
        }
        at(0.5) {
            NSLog("STRAIGHTEN 4 after cancel: current=%@ pending=%d", self.folder.current?.url.lastPathComponent ?? "-", self.imageView.hasPendingRotation ? 1 : 0)
            Straighten.saveTarget = .copy
            self.saveRotation(nil)
        }
        at(6.0) {
            NSLog("STRAIGHTEN 5 copy: %@ | original %@ | pending=%d bar=%@", meta(L10n.t("rot.copySuffix", "-旋转").isEmpty ? "" : "photo\(L10n.t("rot.copySuffix", "-旋转")).jpg"),
                  meta("photo.jpg"), self.imageView.hasPendingRotation ? 1 : 0, self.rotationBar.debugRow)
            self.captureWindow(to: "\(outDir)/4-after-copy.png", raw: true)
            go("quarter.jpg")
        }
        at(1.5) {
            self.rotateCW(nil)
            Straighten.saveTarget = .overwrite
            self.saveRotation(nil)
        }
        at(4.0) {
            NSLog("STRAIGHTEN 6 overwrite 90: %@ pending=%d", meta("quarter.jpg"), self.imageView.hasPendingRotation ? 1 : 0)
            go("cam.ARW")
        }
        at(2.5) {
            self.straighten(nil)
            self.nudgeStraighten(to: -3)
            self.finishStraighten(apply: true)
            Straighten.saveTarget = .overwrite   // RAW 改不了原图，应该自动另存成 JPEG
            self.saveRotation(nil)
        }
        at(10.0) {
            NSLog("STRAIGHTEN 7 raw: %@ | %@", meta("cam\(L10n.t("rot.copySuffix", "-旋转")).jpg"), meta("cam.ARW"))
            go("quarter.jpg")
        }
        at(1.5) {
            Straighten.saveTarget = .ask
            self.rotateCCW(nil)
            self.saveRotation(nil)
        }
        at(0.8) {
            let sheet = self.view.window?.attachedSheet
            NSLog("STRAIGHTEN 8 ask dialog: sheet=%d", sheet != nil ? 1 : 0)
            shotSheet(sheet, "\(outDir)/5-ask-dialog.png")
            if let sheet { self.view.window?.endSheet(sheet, returnCode: .alertThirdButtonReturn) }
            self.imageView.resetRotation()
        }
        // 记住了「另存一份」：连按两次 R，停一下自动只存一份，不弹框、底部不留提示
        at(0.5) {
            Straighten.saveTarget = .copy
            go("photo.jpg")
        }
        at(1.5) {
            self.rotateCW(nil)
            self.rotateCW(nil)
            NSLog("STRAIGHTEN 9 auto pending: bar=%@ sheet=%d", self.rotationBar.debugRow, self.view.window?.attachedSheet != nil ? 1 : 0)
        }
        at(5.0) {
            let dir = URL(fileURLWithPath: path)
            let copies = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { $0.hasPrefix("photo") && $0 != "photo.jpg" }.sorted()
            NSLog("STRAIGHTEN 10 auto copy: pending=%d bar=%@ files=%@ | %@", self.imageView.hasPendingRotation ? 1 : 0, self.rotationBar.debugRow,
                  copies.joined(separator: ","), copies.last.map { meta($0) } ?? "-")
            _ = dir
            self.captureWindow(to: "\(outDir)/6-auto-copy.png", raw: true)
            Straighten.saveTarget = .overwrite
            go("quarter.jpg")
        }
        // 记住了「覆盖原图」：转完马上翻页，先存再翻，不弹框
        at(1.5) {
            NSLog("STRAIGHTEN 11 before: %@", meta("quarter.jpg"))
            self.rotateCW(nil)
            self.navigate(1)
        }
        at(4.0) {
            NSLog("STRAIGHTEN 12 auto overwrite+nav: %@ current=%@ sheet=%d", meta("quarter.jpg"),
                  self.folder.current?.url.lastPathComponent ?? "-", self.view.window?.attachedSheet != nil ? 1 : 0)
        }
        // RAW 只转 90°：覆盖原图只改方向标记（大小不变），另存一份也还是 RAW
        at(0.5) {
            Straighten.saveTarget = .overwrite
            NSLog("STRAIGHTEN 13 raw before: %@ size=%@", meta("cam.ARW"), "\((try? FileManager.default.attributesOfItem(atPath: path + "/cam.ARW")[.size]) ?? 0)")
            go("cam.ARW")
        }
        at(2.0) { self.rotateCW(nil) }
        at(4.0) {
            NSLog("STRAIGHTEN 14 raw overwrite 90: %@ size=%@ pending=%d", meta("cam.ARW"),
                  "\((try? FileManager.default.attributesOfItem(atPath: path + "/cam.ARW")[.size]) ?? 0)", self.imageView.hasPendingRotation ? 1 : 0)
            self.captureWindow(to: "\(outDir)/7-raw-overwrite.png", raw: true)
            Straighten.saveTarget = .copy
            self.rotateCCW(nil)
        }
        at(4.0) {
            NSLog("STRAIGHTEN 15 raw copy 90: %@ | original %@", meta("cam\(L10n.t("rot.copySuffix", "-旋转")).ARW"), meta("cam.ARW"))
        }
        at(0.5) {
            Straighten.saveTarget = savedTarget
            Straighten.remindUnsaved = savedRemind
            NSLog("STRAIGHTEN end")
            NSApp.terminate(nil)
        }
    }

    /// --pngtest <截图目录> <文件夹>：开始页的最近打开（开 / 关）、关着时打开文件夹不记录；
    /// 透明 PNG、不透明 PNG、JPEG、GIF 依次截图，再关掉棋盘格截一次。测完恢复原来的设置
    func runPNGTest(outDir: String, folder path: String) {
        let savedGrid = ZoomableImageView.showsTransparencyGrid, savedRecents = Recents.enabled
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        func recorded() -> Bool { NSDocumentController.shared.recentDocumentURLs.contains { $0.standardizedFileURL.path == target } }
        func listed() -> Int { diagnostics.recentCount }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) {
            Recents.enabled = true
            Recents.note(URL(fileURLWithPath: path).deletingLastPathComponent())
        }
        at(0.5) {
            NSLog("PNG 1-start recents on: listed=%d folders=%d", listed(), Recents.folders.count)
            self.captureWindow(to: "\(outDir)/1-start-on.png", raw: true)
        }
        at(0.5) {
            Recents.enabled = false
            NSLog("PNG 2-start recents off: listed=%d folders=%d menuOff=%@", listed(), Recents.folders.count, L10n.t("menu.recentOff", "已在设置里关闭"))
        }
        at(0.6) { self.captureWindow(to: "\(outDir)/2-start-off.png", raw: true) }
        at(0.3) { self.open(url: URL(fileURLWithPath: path)) }
        at(1.5) { NSLog("PNG 3-opened while off: recorded=%d", recorded() ? 1 : 0) }
        let names = ["logo.png", "opaque.png", "photo.jpg", "anim.gif"]
        for (k, n) in names.enumerated() {
            at(0.3) { if let i = self.folder.items.firstIndex(where: { $0.url.lastPathComponent == n }) { self.goTo(i) } }
            at(1.2) {
                NSLog("PNG 4-%@ grid=%d", n, self.imageView.debugTransparencyGrid ? 1 : 0)
                self.captureWindow(to: "\(outDir)/4-\(k)-\(n).png", raw: true)
            }
        }
        // 缩略图栏：带透明的格子垫棋盘格，不透明的不垫；设置关掉后都不垫
        func strip() -> String {
            filmstrip.collectionView.visibleItems().compactMap { $0 as? FilmstripItem }.sorted { $0.itemIndex < $1.itemIndex }
                .compactMap { c in self.folder.items.indices.contains(c.itemIndex) ? "\(self.folder.items[c.itemIndex].url.lastPathComponent)=\(c.debugChecker ? 1 : 0)" : nil }
                .joined(separator: " ")
        }
        at(0.3) { if let i = self.folder.items.firstIndex(where: { $0.url.lastPathComponent == "logo.png" }) { self.goTo(i) } }
        at(1.0) {
            NSLog("PNG 4b-filmstrip grid on: %@", strip())
            ZoomableImageView.showsTransparencyGrid = false
            SettingsWindowController.notify("transparencyGrid")
        }
        at(0.5) {
            NSLog("PNG 5-grid off: grid=%d filmstrip: %@", self.imageView.debugTransparencyGrid ? 1 : 0, strip())
            self.captureWindow(to: "\(outDir)/5-grid-off.png", raw: true)
            ZoomableImageView.showsTransparencyGrid = true
            SettingsWindowController.notify("transparencyGrid")
        }
        at(0.3) { self.imageView.debugToggle(at: CGPoint(x: self.imageView.bounds.width * 0.3, y: self.imageView.bounds.height * 0.3)) }
        at(1.2) { NSLog("PNG 6-zoomed grid=%d", self.imageView.debugTransparencyGrid ? 1 : 0); self.captureWindow(to: "\(outDir)/6-zoomed.png", raw: true) }
        at(0.3) {
            Recents.enabled = true
            NSLog("PNG 7-recents back on: recorded=%d", recorded() ? 1 : 0)
            ZoomableImageView.showsTransparencyGrid = savedGrid
            Recents.enabled = savedRecents
        }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --rawtest <截图目录> <文件夹>：每个文件记下尺寸、预览 / 原图 / 缩略图能否解出、是否走了内嵌预览，并截图
    func runRawTest(outDir: String) {
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        for (k, item) in folder.items.enumerated() {
            let u = item.url
            at(0.3) { self.goTo(k) }
            at(2.0) {
                let info = self.loader.info(for: u)
                let pv = self.loader.preview(for: u, maxPixel: 2000)
                let full = ImageLoader.decodedFull(url: u)
                let th = ImageLoader.renderThumbnail(url: u, maxPixel: 160, allowEmbedded: true)
                NSLog("RAW sim=%d %@ info=%@ preview=%@ full=%@ thumb=%@ embedded=%d shown=%@", ImageLoader.debugIgnoreSystemRAW ? 1 : 0, u.lastPathComponent,
                      info.map { "\(Int($0.pixelSize.width))x\(Int($0.pixelSize.height))" } ?? "nil",
                      pv.map { "\($0.width)x\($0.height)" } ?? "nil", full.map { "\($0.width)x\($0.height)" } ?? "nil",
                      th.map { "\($0.width)x\($0.height)" } ?? "nil", EmbeddedPreview.debugUsed(u) ? 1 : 0,
                      self.imageView.pixelSize == .zero ? "blank" : "\(Int(self.imageView.pixelSize.width))x\(Int(self.imageView.pixelSize.height))")
                self.captureWindow(to: "\(outDir)/\(k)-\(u.lastPathComponent).png", raw: true)
                // 屏幕锁着时窗口截图是黑的：把解出来的预览图也存一份，直接看解码结果
                if let pv, let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(k)-\(u.lastPathComponent)-preview.jpg") as CFURL, "public.jpeg" as CFString, 1, nil) {
                    CGImageDestinationAddImage(d, pv, nil); CGImageDestinationFinalize(d)
                }
            }
        }
        at(0.5) { NSApp.terminate(nil) }
    }

    /// --zoomkeytest：0 键短按切换、按住（含系统重复事件）松手还原、已放大时按住
    func runZoomKeyTest() {
        func ev(_ type: NSEvent.EventType, repeatKey: Bool = false) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                             context: nil, characters: "0", charactersIgnoringModifiers: "0", isARepeat: repeatKey, keyCode: 29)
        }
        func down(_ r: Bool = false) { if let e = ev(.keyDown, repeatKey: r) { imageView.keyDown(with: e) } }
        func up() { if let e = ev(.keyUp) { imageView.keyUp(with: e) } }
        func st() -> String { imageView.isFit ? "fit" : String(format: "x%.2f", imageView.displayedScale) }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.5) { self.view.window?.makeFirstResponder(self.imageView); NSLog("ZK 0-start %@", st()) }
        // 短按：放大，松手保持
        at(0.2) { down() }
        at(0.1) { up() }
        at(0.5) { NSLog("ZK 1-tap -> %@ (want zoomed)", st()) }
        at(0.2) { down() }
        at(0.1) { up() }
        at(0.5) { NSLog("ZK 2-tap again -> %@ (want fit)", st()) }
        // 按住：中间系统连发重复事件，画面不能来回切；松手回到适应窗口
        at(0.2) { down() }
        for _ in 0..<6 { at(0.08) { down(true) } }
        at(0.2) { NSLog("ZK 3-holding -> %@ (want zoomed)", st()) }
        at(0.1) { up() }
        at(0.5) { NSLog("ZK 4-released -> %@ (want fit)", st()) }
        // 已经放大时按住：这一下是还原，松手不再放大
        at(0.2) { down() }
        at(0.1) { up() }
        at(0.5) { NSLog("ZK 5-zoomed -> %@", st()) }
        at(0.2) { down() }
        at(0.6) { up() }
        at(0.5) { NSLog("ZK 6-hold while zoomed -> %@ (want fit)", st()) }
        // 按住时拖动看别处：位置要跟着鼠标走，仍是放大；松手回到适应窗口
        let b = imageView.bounds
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent? {
            let p = imageView.convert(CGPoint(x: x, y: y), to: nil)
            return NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        var o0 = CGPoint.zero
        at(0.2) { down() }
        for _ in 0..<5 { at(0.08) { down(true) } }
        at(0.1) { o0 = self.imageView.debugOrigin; if let e = mouse(.leftMouseDown, b.midX, b.midY) { self.imageView.mouseDown(with: e) } }
        for i in 1...5 { at(0.05) { if let e = mouse(.leftMouseDragged, b.midX + CGFloat(i) * 40, b.midY + CGFloat(i) * 20) { self.imageView.mouseDragged(with: e) } } }
        at(0.1) {
            let o = self.imageView.debugOrigin
            NSLog("ZK 7-drag while holding -> %@ moved=(%.0f,%.0f) (want zoomed, moved 200,100)", st(), o.x - o0.x, o.y - o0.y)
        }
        // 拖到一半松开 0：回到适应窗口，鼠标继续拖也不能把图拖走
        at(0.1) { up() }
        at(0.5) { o0 = self.imageView.debugOrigin }
        for i in 6...8 { at(0.05) { if let e = mouse(.leftMouseDragged, b.midX + CGFloat(i) * 40, b.midY) { self.imageView.mouseDragged(with: e) } } }
        at(0.1) {
            let o = self.imageView.debugOrigin
            NSLog("ZK 8-release mid-drag, keep dragging -> %@ moved=(%.0f,%.0f) (want fit, moved 0,0)", st(), o.x - o0.x, o.y - o0.y)
            if let e = mouse(.leftMouseUp, b.midX, b.midY) { self.imageView.mouseUp(with: e) }
        }
        at(0.3) { NSApp.terminate(nil) }
    }

    /// --exporttest <输出目录> <文件夹>：只看 4 星以上 → 复制到 copy/（里面先放一个同名文件）→ 移动到 move/ → 回到剩下的全部照片。
    /// 星级要事先写好：a.jpg 5 星、pair 4 星（RAW 用旁车 .xmp）、c.jpg 2 星
    func runExportTest(outDir: String) {
        let out = URL(fileURLWithPath: outDir)
        let copyDir = out.appendingPathComponent("copy"), moveDir = out.appendingPathComponent("move")
        func list(_ d: URL) -> String {
            ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().joined(separator: ",")
        }
        func report(_ tag: String) {
            NSLog("EXP %@ | shown=%d/%d filter=%@ items=[%@] | src=[%@] copy=[%@] move=[%@]", tag, folder.count, folder.totalCount,
                  String(describing: folder.filter), folder.items.map(\.url.lastPathComponent).joined(separator: ","),
                  list(folder.allItems.first?.url.deletingLastPathComponent() ?? out.appendingPathComponent("src")), list(copyDir), list(moveDir))
        }
        let src = folder.current?.url.deletingLastPathComponent()
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.0) { self.applyRatingFilter(4) { report("1-only 4 stars and up") } }
        at(1.0) { self.pokeControls() }
        at(0.6) { self.captureWindow(to: "\(outDir)/filter.png", raw: true) }
        at(1.0) { self.debugExportTarget = copyDir; Self.exportFolderMoves = false; self.exportToFolder(nil) }
        at(1.5) { report("2-copied (a.jpg existed -> a 2.jpg, pair.xmp follows)") }
        at(0.2) { self.debugExportTarget = moveDir; Self.exportFolderMoves = true; self.exportToFolder(nil) }
        at(1.5) {
            NSLog("EXP srcdir=[%@]", list(src ?? out))
            report("3-moved: source loses them, back to remaining photos")
        }
        at(0.3) { Self.exportFolderMoves = false; NSApp.terminate(nil) }
    }

    /// --startoggletest <文件夹>：同一个星级按两次取消评分；1 改给别的操作后再删掉，1 回到「1 星」。测完恢复快捷键设置
    func runStarToggleTest() {
        let savedShortcuts = UserDefaults.standard.data(forKey: "customShortcuts")
        func key(_ ch: String, _ code: UInt16) {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                           context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code) else { return }
            view.window?.makeFirstResponder(imageView)
            imageView.keyDown(with: e)
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        let one = KeyCombo(keyCode: 18, chars: "1")
        at(0.0) { self.goTo(0) }
        at(0.6) { key("2", 19) }
        at(0.6) { NSLog("STAR 1-press2 rating=%d", self.currentRating); key("2", 19) }
        at(0.6) { NSLog("STAR 2-press2again rating=%d", self.currentRating); key("3", 20) }
        at(0.6) { NSLog("STAR 3-press3 rating=%d", self.currentRating); key("2", 19) }
        at(0.6) {
            NSLog("STAR 4-press2 from3 rating=%d", self.currentRating)
            self.setRating(0)
            // 1 改给「分享」，「1 星」被清空；再删掉分享的 1
            Shortcuts.set(nil, for: .rate1)
            Shortcuts.set(one, for: .share)
            NSLog("STAR 5-moved rate1=%@ share=%@", Shortcuts.combo(for: .rate1)?.display ?? "none", Shortcuts.combo(for: .share)?.display ?? "none")
            let freed = Shortcuts.combo(for: .share)
            Shortcuts.set(nil, for: .share)
            let back = freed.flatMap { Shortcuts.restoreDefaultOwner(of: $0) }
            NSLog("STAR 6-cleared share: restoredTo=%@ rate1=%@", back?.rawValue ?? "-", Shortcuts.combo(for: .rate1)?.display ?? "none")
            key("1", 18)
        }
        // 设置页里实际点：录键、清除 / 恢复默认
        let st = SettingsWindowController.shared
        func r1() -> String { Shortcuts.combo(for: .rate1)?.display ?? "none" }
        at(0.6) { NSLog("STAR 7-press1 rating=%d", self.currentRating); self.setRating(0); st.show(.shortcuts) }
        at(0.8) {
            st.debugRecorder(for: .rate1)?.onRecord?(KeyCombo(keyCode: 18, mods: .option, chars: "1"))
            NSLog("STAR 8a-rate1 custom=%@", r1())
            st.debugRecorder(for: .rate1)?.clear()
            NSLog("STAR 8b-click restore: rate1=%@ status=%@", r1(), st.debugStatus())
        }
        at(0.6) {
            st.debugRecorder(for: .share)?.onRecord?(one)
            NSLog("STAR 9a-1 to share: rate1=%@ status=%@", r1(), st.debugStatus())
            st.debugRecorder(for: .share)?.clear()
            NSLog("STAR 9b-clear share: rate1=%@ share=%@ status=%@", r1(), Shortcuts.combo(for: .share)?.display ?? "none", st.debugStatus())
        }
        at(0.6) {
            st.debugRecorder(for: .rate1)?.clear()
            NSLog("STAR 10a-clear default rate1=%@", r1())
        }
        at(0.8) {
            if let w = st.window, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
               let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: NSTemporaryDirectory() + "flipic-sc-restore.png") as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
            }
            st.debugRecorder(for: .rate1)?.clear()
            NSLog("STAR 10b-click restore again rate1=%@ status=%@", r1(), st.debugStatus())
        }
        at(0.6) {
            if let savedShortcuts { UserDefaults.standard.set(savedShortcuts, forKey: "customShortcuts") }
            else { UserDefaults.standard.removeObject(forKey: "customShortcuts") }
        }
        at(0.6) { NSApp.terminate(nil) }
    }

    func runRatingTest() {
        func pixelHash(_ url: URL) -> Int {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let data = img.dataProvider?.data else { return 0 }
            return (data as Data).hashValue
        }
        for item in folder.items where !CleanupUnit.isRaw(item.url) || item.url.pathExtension.lowercased() == "dng" {
            let before = pixelHash(item.url)
            let size0 = (try? FileManager.default.attributesOfItem(atPath: item.url.path)[.size] as? Int) ?? 0
            let ok = Rating.write(3, to: item.url)
            let back = Rating.read(item.url)
            let after = pixelHash(item.url)
            let size1 = (try? FileManager.default.attributesOfItem(atPath: item.url.path)[.size] as? Int) ?? 0
            NSLog("RATE %@ write=%d read=%d pixelsSame=%d size %d->%d sidecar=%d", item.url.lastPathComponent, ok ? 1 : 0, back,
                  before == after ? 1 : 0, size0, size1, FileManager.default.fileExists(atPath: Rating.sidecarURL(for: item.url).path) ? 1 : 0)
        }
        guard let pairIndex = folder.items.firstIndex(where: { $0.url.lastPathComponent.hasPrefix("pair") && !CleanupUnit.isRaw($0.url) }) else {
            NSLog("RATE no pair"); NSApp.terminate(nil); return
        }
        goTo(pairIndex)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0,
                                        context: nil, characters: "4", charactersIgnoringModifiers: "4", isARepeat: false, keyCode: 21) {
                imageView.keyDown(with: e)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                let jpg = folder.items[pairIndex].url
                let raw = jpg.deletingPathExtension().appendingPathExtension("ARW")
                NSLog("RATE key4 jpg=%d raw=%d label=%@ hidden=%d", Rating.read(jpg), Rating.read(raw), diagnostics.ratingLabelText, diagnostics.ratingLabelHidden ? 1 : 0)
                pokeControls()
                captureWindow(to: jpg.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("rating-shot.png").path, raw: true)
                let probe = NSMenuItem(title: "", action: #selector(setRatingMenu(_:)), keyEquivalent: "")
                probe.tag = 4
                _ = validateMenuItem(probe)
                NSLog("RATE menu 4 checked=%d", probe.state == .on ? 1 : 0)
                probe.tag = 0
                setRatingMenu(probe)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                    NSLog("RATE cleared jpg=%d raw=%d hidden=%d", Rating.read(jpg), Rating.read(raw), diagnostics.ratingLabelHidden ? 1 : 0)
                    let side = Rating.sidecarURL(for: raw)
                    NSLog("RATE sidecar keeps lightroom data=%d", ((try? String(contentsOf: side, encoding: .utf8)) ?? "").contains("crs:Exposure2012") ? 1 : 0)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// --ratingshot <输出目录> <文件夹>：打开已评分的照片，等控件自动隐藏后截图，星级应仍在；未评分的照片不显示
    func runRatingShot(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.3) { self.goTo(0) }
        at(5.0) {
            NSLog("RSHOT opened rated=%d badgeVisible=%d toolbarHidden=%d", self.currentRating, self.diagnostics.ratingBadgeHidden ? 0 : 1, self.diagnostics.toolbarAlpha < 0.5 ? 1 : 0)
            self.captureWindow(to: "\(outDir)/opened-rated.png", raw: true)
        }
        at(0.2) { self.pokeControls() }
        at(0.8) { self.captureWindow(to: "\(outDir)/controls-visible.png", raw: true) }
        at(0.3) { self.goTo(self.folder.items.firstIndex { $0.url.lastPathComponent == "pair.jpg" } ?? 0) }
        at(1.5) { NSLog("RSHOT unrated rated=%d badgeVisible=%d", self.currentRating, self.diagnostics.ratingBadgeHidden ? 0 : 1) }
        at(0.2) { self.setRating(5) }
        at(4.5) {
            NSLog("RSHOT after key5 badge=%@ visible=%d", self.diagnostics.ratingBadgeText, self.diagnostics.ratingBadgeHidden ? 0 : 1)
            self.captureWindow(to: "\(outDir)/after-rate.png", raw: true)
            self.setRating(0)
        }
        at(1.0) { NSApp.terminate(nil) }
    }

    /// --slidefadetest <文件夹>：翻页渐变关、幻灯片渐变开 1.5 秒：放映切换有渐变且时长对，手动翻页没有；
    /// 幻灯片渐变关掉后放映也没有；间隔 1 秒时渐变压到 0.8 秒
    func runSlideFadeTest() {
        let d = UserDefaults.standard
        let saved = (d.object(forKey: "fadeTransition"), d.object(forKey: "slideshowFadeOff"), d.object(forKey: "slideshowFadeDuration"), d.object(forKey: "slideshowInterval"))
        ZoomableImageView.fadeTransition = false
        Self.slideshowFade = true
        Self.slideshowFadeDuration = 1.5
        diagnostics.setSlideshowInterval(2)
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func state(_ tag: String) { NSLog("SFADE %@ animating=%d duration=%.2f", tag, imageView.debugContentsAnimating ? 1 : 0, imageView.debugFadeDuration) }
        at(0.5) { self.diagnostics.scheduleSlideshowTimer() }
        at(2.25) { state("1-slideshow advance (expect 1, 1.50)") }
        at(0.2) { self.stopSlideshow(); self.navigate(1) }
        at(0.1) { state("2-manual next, paging fade off (expect 0)") }
        at(0.5) { Self.slideshowFade = false; self.diagnostics.scheduleSlideshowTimer() }
        at(2.25) { state("3-slideshow fade off (expect 0)") }
        at(0.2) { self.stopSlideshow(); Self.slideshowFade = true; self.diagnostics.setSlideshowInterval(1); self.diagnostics.scheduleSlideshowTimer() }
        at(1.2) { state("4-interval 1s (expect 1, 0.80)") }
        // 竖图 → 横图：渐变时旧图那层保持竖图比例，新图是横图比例，都不拉伸
        at(0.3) {
            self.stopSlideshow()
            self.diagnostics.setSlideshowInterval(2)
            Self.slideshowFadeDuration = 3
            if let i = self.folder.items.firstIndex(where: { (self.loader.info(for: $0.url)?.pixelSize).map { $0.height > $0.width } ?? false }) {
                self.goTo(i)
            }
        }
        at(1.0) { self.diagnostics.scheduleSlideshowTimer() }
        at(2.6) {
            func ratio(_ r: CGRect?) -> Double { guard let r, r.height > 0 else { return 0 }; return Double(r.width / r.height) }
            let px = self.imageView.pixelSize
            NSLog("SFADE 5-portrait->landscape ghostRatio=%.3f newRatio=%.3f newImageRatio=%.3f", ratio(self.imageView.debugGhostFrame),
                  ratio(self.imageView.debugImageFrame), Double(px.width / max(px.height, 1)))
            if let out = ProcessInfo.processInfo.environment["SFADE_SHOT"] { self.captureWindow(to: out, raw: true) }
        }
        at(0.3) {
            self.stopSlideshow()
            for (k, v) in [("fadeTransition", saved.0), ("slideshowFadeOff", saved.1), ("slideshowFadeDuration", saved.2), ("slideshowInterval", saved.3)] {
                if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) }
            }
            NSApp.terminate(nil)
        }
    }

    /// --fadeseq <输出目录> <文件夹>：真正的放映（进全屏），竖图换横图的渐变过程中连拍几帧，记录两层的比例
    func runFadeSequence(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let d = UserDefaults.standard
        let saved = (d.object(forKey: "slideshowFadeDuration"), d.object(forKey: "slideshowInterval"), d.object(forKey: "slideshowFadeOff"))
        Self.slideshowFade = true
        Self.slideshowFadeDuration = 2
        diagnostics.setSlideshowInterval(3)
        if let i = folder.items.firstIndex(where: { (loader.info(for: $0.url)?.pixelSize).map { $0.height > $0.width } ?? false }) { goTo(i) }
        func ratio(_ r: CGRect?) -> Double { guard let r, r.height > 0 else { return 0 }; return Double(r.width / r.height) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.toggleSlideshow(nil) }
        // 进全屏约 1 秒，第一次切换在开始后 3 秒
        for (n, dt) in [3.9, 4.25, 4.6, 4.95, 5.3].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + dt) {
                let pg = self.imageView.debugGhostPresentation
                NSLog("FSEQ %d ghostRatio=%.3f ghostOpacity=%.2f newRatio=%.3f newOpacity=%.2f fullscreen=%d", n, ratio(self.imageView.debugGhostFrame), pg,
                      ratio(self.imageView.debugImageFrame), self.imageView.debugImagePresentationOpacity,
                      self.view.window?.styleMask.contains(.fullScreen) == true ? 1 : 0)
                self.captureWindow(to: "\(outDir)/f\(n).png", raw: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
            self.toggleSlideshow(nil)
            for (k, v) in [("slideshowFadeDuration", saved.0), ("slideshowInterval", saved.1), ("slideshowFadeOff", saved.2)] {
                if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) }
            }
            if let w = self.view.window, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
        }
    }

    /// --slidestriptest <输出目录> <文件夹>：放映时没动鼠标，缩略图栏跟控件一起隐藏、图片铺到底；动一下出现；停止后回原位
    func runSlideStripTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        func state(_ tag: String) {
            NSLog("STRIP %@ stripVisible=%d alpha=%.2f imageBottom=%.0f stripTop=%.0f toolbarVisible=%d", tag,
                  filmstrip.isHidden ? 0 : 1, filmstrip.alphaValue, imageView.frame.minY, filmstrip.frame.maxY,
                  (diagnostics.toolbarHidden || diagnostics.toolbarAlpha < 0.5) ? 0 : 1)
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.3) { state("0-before") }
        at(0.2) { self.toggleSlideshow(nil) }
        at(5.0) { state("1-slideshow idle (expect strip hidden, image to bottom)"); self.captureWindow(to: "\(outDir)/idle.png", raw: true) }
        at(0.2) { self.pokeControls() }
        at(0.5) { state("2-mouse moved (expect strip visible)"); self.captureWindow(to: "\(outDir)/moved.png", raw: true) }
        at(0.2) { self.toggleSlideshow(nil) }
        at(0.8) { state("3-stopped (expect strip visible, image above strip)") }
        at(0.3) {
            if let w = self.view.window, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
        }
    }

    /// --hdrtest <文件夹>：每张图在 HDR 开 / 关两种情况下的解码结果；开着时显示 HDR 图，图层申请高光余量，屏幕当前余量应大于 1
    func runHDRTest() {
        let saved = UserDefaults.standard.object(forKey: "hdrEnabled")
        func desc(_ img: CGImage?) -> String {
            guard let img else { return "nil" }
            return "\(img.bitsPerComponent)bit \((img.colorSpace?.name as String?) ?? "-") hdr=\(ImageLoader.isHDR(img) ? 1 : 0)"
        }
        NSLog("HDR supported=%d screenPotential=%.1f", ImageLoader.hdrSupported ? 1 : 0, NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 0)
        for item in folder.items {
            let off = ImageLoader.renderThumbnail(url: item.url, maxPixel: 1600)
            let on = ImageLoader.renderThumbnail(url: item.url, maxPixel: 1600, hdr: true)
            NSLog("HDR decode %@ off=[%@] on=[%@]", item.url.lastPathComponent, desc(off), desc(on))
        }
        let names = folder.items.map(\.url.lastPathComponent)
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func show(_ name: String, _ tag: String) {
            at(0.2) { if let i = names.firstIndex(of: name) { self.goTo(i) } }
            at(1.5) {
                NSLog("HDR show %@ %@ layerEDR=%d shown=[%@] screenHeadroomNow=%.2f windowVisible=%d front=%@", tag, name, self.imageView.debugEDR ? 1 : 0,
                      desc(self.imageView.debugImage), self.view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0,
                      self.view.window?.occlusionState.contains(.visible) == true ? 1 : 0,
                      NSWorkspace.shared.frontmostApplication?.localizedName ?? "-")
            }
        }
        at(0.1) { NSApp.activate(ignoringOtherApps: true); self.view.window?.orderFrontRegardless(); ImageLoader.hdrEnabled = true; SettingsWindowController.notify("hdr") }
        show("sdr.jpg", "on-baseline")
        at(5.0) { NSLog("HDR baseline after 5s screenHeadroomNow=%.2f", self.view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0) }
        let hdrNames = names.filter { $0 != "sdr.jpg" }
        for n in hdrNames { show(n, "on") }
        at(0.1) { ImageLoader.hdrEnabled = false; SettingsWindowController.notify("hdr") }
        if let first = hdrNames.first { show(first, "off") }
        at(15.0) { NSLog("HDR off after 20s screenHeadroomNow=%.2f", self.view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 0) }
        at(0.3) {
            if let saved { UserDefaults.standard.set(saved, forKey: "hdrEnabled") } else { UserDefaults.standard.removeObject(forKey: "hdrEnabled") }
            NSApp.terminate(nil)
        }
    }

    /// --livetest <输出目录> <文件夹>：识别实况（带标记的才算）、悬停/快捷键播放、改名和删除时同名 MOV 跟着走
    func runLiveTest(outDir: String) {
        let fm = FileManager.default
        let dir = folder.current?.url.deletingLastPathComponent()
        func files() -> String { ((try? fm.contentsOfDirectory(atPath: dir?.path ?? "")) ?? []).sorted().joined(separator: ",") }
        func log(_ s: String) { NSLog("LIVETEST %@", s) }
        var names: [String] = []
        var i = 0
        func step() {
            guard i < folder.count else { return finish() }
            jump(i)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                names.append("\(self.folder.current?.url.lastPathComponent ?? "-")=\(self.diagnostics.liveMoviePresent ? "live" : "plain")")
                i += 1; step()
            }
        }
        func jump(_ n: Int) { folder.jump(to: n); showImage(resetToFit: true) }
        func finish() {
            log("detect: " + names.joined(separator: " "))
            guard let idx = folder.items.firstIndex(where: { $0.url.lastPathComponent == "LIVE_0001.JPG" }) else { return log("no LIVE_0001") }
            jump(idx)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.pokeControls()
                log("badge visible=\(self.diagnostics.liveBadgeHidden ? 0 : 1)")
                self.diagnostics.hoverLiveBadge(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    log("playing: view=\(self.diagnostics.liveViewPresent ? 1 : 0) hidden=\(self.diagnostics.liveViewHidden ? 1 : 0) livePhoto=\(self.diagnostics.liveViewHasPhoto ? 1 : 0) frameMatchesImage=\(self.diagnostics.liveViewMatchesImageFrame ? 1 : 0)")
                    self.captureWindow(to: outDir + "/live-playing.png", raw: true)
                    self.diagnostics.hoverLiveBadge(false)
                    log("after hover out hidden=\(self.diagnostics.liveViewHidden ? 1 : 0)")
                    self.renameCurrent(to: "Renamed")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        log("after rename: " + files())
                        self.trashCurrent(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            log("after trash: " + files())
                            let out = URL(fileURLWithPath: outDir).appendingPathComponent("copied")
                            try? fm.removeItem(at: out)
                            let src = dir!.appendingPathComponent("LIVE_0002.JPG")
                            _ = Self.transfer([src], to: out, move: false)
                            log("copied: " + (((try? fm.contentsOfDirectory(atPath: out.path)) ?? []).sorted().joined(separator: ",")))
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
        step()
    }

    /// --deletetest <文件夹> [截图目录]：删除键设成单个 ⌫（走设置页录制按钮同一条路），在看图界面按 ⌫ 删一张
    /// （实况 MOV、附属文件一起走），⌘Z 放回；换回默认的 ⌘⌫ 再删一张，用「放回刚才删掉的照片」放回；
    /// 再确认重命名框里按 ⌫ / ⌘⌫ 只删字、不删照片。用户原来的快捷键设置最后原样写回
    func runDeleteTest(outDir: String?) {
        let fm = FileManager.default
        let savedShortcuts = UserDefaults.standard.data(forKey: "customShortcuts")
        guard let w = view.window, let dir = folder.current?.url.deletingLastPathComponent() else { NSLog("DELTEST no folder"); return }
        let settings = SettingsWindowController.shared
        let savedMerge = FolderModel.mergeRawJPEG
        func log(_ s: String) { NSLog("DELTEST %@", s) }
        func files() -> String {
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted().joined(separator: ",")
        }
        func state(_ tag: String) {
            log("\(tag): shown=\(folder.current?.url.lastPathComponent ?? "-") count=\(folder.count) files=[\(files())]")
        }
        func record() -> String {
            guard let r = Self.lastTrash else { return "none" }
            return r.moved.sorted { $0.key.path < $1.key.path }.map { k, v in
                "\(k.lastPathComponent)→\(v.deletingLastPathComponent().lastPathComponent)/\(v.lastPathComponent)(inTrash=\(fm.fileExists(atPath: v.path) ? 1 : 0))"
            }.joined(separator: " ") + " photo=\(r.photo?.lastPathComponent ?? "-")"
        }
        func menuItem(_ sel: Selector) -> NSMenuItem? {
            func find(_ m: NSMenu) -> NSMenuItem? {
                for it in m.items {
                    if it.action == sel { return it }
                    if let sub = it.submenu, let f = find(sub) { return f }
                }
                return nil
            }
            return NSApp.mainMenu.flatMap(find)
        }
        /// 菜单项此刻能不能点：问看图界面的 validateMenuItem（菜单在这个窗口是 key 时问的就是它）
        func enabled(_ sel: Selector) -> Int {
            guard let it = menuItem(sel) ?? (sel == Selector(("undo:")) ? NSMenuItem(title: "", action: sel, keyEquivalent: "") : nil) else { return -1 }
            return validateMenuItem(it) ? 1 : 0
        }
        func event(_ code: UInt16, _ ch: String, _ mods: NSEvent.ModifierFlags, _ win: NSWindow) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: win.windowNumber,
                             context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)
        }
        /// 和真按键一样交给 NSApp：带 ⌘ 的先过菜单，其余送到 key 窗口的第一响应者。
        /// 测试时别的软件在前面、这个窗口当不了 key 时，菜单认不出目标：带 ⌘ 的改成把菜单项的 action 顺着第一响应者往上送
        func press(_ code: UInt16, _ ch: String, _ mods: NSEvent.ModifierFlags, in win: NSWindow, menuAction: Selector? = nil) {
            guard let e = event(code, ch, mods, win) else { return }
            if NSApp.keyWindow === win {
                log("(key window: NSApp.sendEvent)")
                NSApp.sendEvent(e)
            } else if mods.contains(.command), let menuAction {
                log("(window not key: \(menuAction) up the responder chain from \(win.firstResponder.map { String(describing: type(of: $0)) } ?? "-"))")
                _ = win.firstResponder?.tryToPerform(menuAction, with: nil)
            } else {
                log("(window not key: window.sendEvent / menu key equivalent)")
                if mods.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: e) == true { return }
                win.sendEvent(e)
            }
        }
        /// 设置页里点「移到废纸篓」的录制按钮，再按下这个键
        func recordTrash(_ code: UInt16, _ ch: String, _ mods: NSEvent.ModifierFlags) {
            guard let rec = settings.debugRecorder(for: .trash), let sw = settings.window, let e = event(code, ch, mods, sw) else {
                log("recorder missing"); return
            }
            rec.performClick(nil)
            if !rec.performKeyEquivalent(with: e) { rec.keyDown(with: e) }
        }
        func trashState(_ tag: String) {
            let it = menuItem(#selector(trashCurrent(_:)))
            let tip = diagnostics.trashToolTip ?? "-"
            log("\(tag): trash shortcut=\(Shortcuts.combo(for: .trash)?.display ?? "none") customized=\(Shortcuts.isCustomized(.trash) ? 1 : 0) "
                + "menu key=\"\(it?.keyEquivalent == "\u{8}" ? "⌫" : it?.keyEquivalent ?? "-")\" mods=\(it?.keyEquivalentModifierMask.rawValue ?? 0) tooltip=\(tip)")
        }
        func shot(_ win: NSWindow?, _ name: String) {
            guard let outDir, let win, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(win.windowNumber),
                                                                          [.bestResolution, .boundsIgnoreFraming]),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(name).png") as CFURL,
                                                             "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            log("screenshot \(outDir)/\(name).png")
        }
        func focusViewer() {
            settings.window?.orderOut(nil)
            NSRunningApplication.current.activate(options: .activateIgnoringOtherApps)
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(imageView)
        }
        func show(_ name: String) {
            if let i = folder.items.firstIndex(where: { $0.url.lastPathComponent == name }) { goTo(i) }
        }
        if let outDir { try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true) }

        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.2) { [self] in
            FolderModel.mergeRawJPEG = true
            SettingsWindowController.notify("mergeRawJPEG")
            log("merge=\(FolderModel.mergeRawJPEG ? 1 : 0) hidden=[\(folder.hidden.map(\.lastPathComponent).sorted().joined(separator: ","))]")
            log("saved customShortcuts=\(savedShortcuts.map { "\($0.count) bytes" } ?? "none")")
            show("DSC_2042.jpg")
            state("0-start")
            trashState("0-default")
            settings.show(.shortcuts)
        }
        at(0.8) {
            recordTrash(2, "d", [])
            trashState("1a-recorded letter D")
            recordTrash(51, "\u{7F}", [])
            trashState("1b-recorded plain ⌫")
            recordTrash(53, "\u{1B}", [])
            trashState("1c-Esc while recording cancels (still ⌫)")
            log("1d-clear button on trash row: present=\(settings.debugClearButton(for: .trash) != nil ? 1 : 0) hidden=\(settings.debugClearButton(for: .trash)?.isHidden ?? true ? 1 : 0) title=\(settings.debugClearButton(for: .trash)?.title ?? "-")")
            _ = settings.debugRecorder(for: .trash)
        }
        at(0.6) { shot(settings.window, "shortcuts-backspace") }
        at(0.3) { focusViewer() }
        at(0.5) { [self] in
            focusViewer()
            log("2-viewer key=\(NSApp.keyWindow === w ? 1 : 0) firstResponder=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "-") restore menu enabled=\(enabled(#selector(restoreLastTrash(_:))))")
            press(51, "\u{7F}", [], in: w)
        }
        at(1.5) {
            state("3-after plain ⌫")
            log("3-trash record: \(record())")
            log("3-restore menu enabled=\(enabled(#selector(self.restoreLastTrash(_:)))) undo menu enabled=\(enabled(Selector(("undo:"))))")
            press(6, "z", .command, in: w, menuAction: Selector(("undo:")))
        }
        at(1.5) {
            state("4-after ⌘Z")
            log("4-record after undo: \(record()) restore menu enabled=\(enabled(#selector(self.restoreLastTrash(_:))))")
            settings.show(.shortcuts)
        }
        at(0.6) {
            recordTrash(51, "\u{7F}", .command)
            trashState("5-recorded ⌘⌫ (back to default)")
            focusViewer()
            show("DSC_2043.jpg")
        }
        at(0.6) {
            state("6-before ⌘⌫")
            press(51, "\u{7F}", .command, in: w, menuAction: #selector(self.trashCurrent(_:)))
        }
        at(1.5) {
            state("7-after ⌘⌫")
            log("7-trash record: \(record())")
            guard let it = menuItem(#selector(self.restoreLastTrash(_:))) else { return log("restore item missing") }
            log("7-menu \"\(it.title)\" in [\(it.menu?.title ?? "-")] enabled=\(enabled(#selector(self.restoreLastTrash(_:))))")
            // 菜单项被点时发出的就是这个 action；窗口不是 key 时直接发给看图界面
            if !NSApp.sendAction(#selector(self.restoreLastTrash(_:)), to: NSApp.keyWindow === w ? nil : self, from: it) { log("7-sendAction not handled") }
        }
        at(1.5) {
            state("8-after 放回刚才删掉的照片")
            log("8-restore menu enabled=\(enabled(#selector(self.restoreLastTrash(_:))))")
        }
        // 重命名框（模态）里按 ⌫ 和 ⌘⌫：只删输入框里的字，照片不动
        for (n, combo) in [(9, KeyCombo(keyCode: 51, chars: "\u{7F}")), (10, KeyCombo(keyCode: 51, mods: .command, chars: "\u{7F}"))] {
            at(0.4) { [self] in
                Shortcuts.set(combo, for: .trash)
                trashState("\(n)-rename field test with trash=\(combo.display)")
                state("\(n)a-before rename")
                let tick = Timer(timeInterval: 0.6, repeats: false) { _ in
                    // 重命名框弹出时输入框就是第一响应者（光标在里面）；还没轮到时手动点进去
                    let mw = NSApp.modalWindow ?? NSApp.keyWindow
                    func findField(_ v: NSView?) -> NSTextField? {
                        guard let v else { return nil }
                        if let f = v as? NSTextField, f.isEditable { return f }
                        for sub in v.subviews { if let f = findField(sub) { return f } }
                        return nil
                    }
                    mw?.makeKeyAndOrderFront(nil)
                    if let mw, !(mw.firstResponder is NSTextView), let f = findField(mw.contentView) { mw.makeFirstResponder(f) }
                    guard let mw, let field = mw.firstResponder as? NSTextView else {
                        log("\(n) no modal field (modalWindow=\(NSApp.modalWindow != nil ? 1 : 0) firstResponder=\(String(describing: NSApp.keyWindow?.firstResponder)))")
                        NSApp.abortModal(); return
                    }
                    // 光标放到末尾（弹出时是全选），⌫ 应只删最后一个字
                    field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
                    log("\(n)b-modal key=\(NSApp.keyWindow === mw ? 1 : 0) field before=\"\(field.string)\"")
                    press(51, "\u{7F}", combo.modifiers, in: mw)
                    log("\(n)c-field after \(combo.display)=\"\(field.string)\"")
                    NSApp.abortModal()
                }
                RunLoop.main.add(tick, forMode: .modalPanel)
                renameCurrent(nil)
            }
            at(1.2) { state("\(n)d-after rename dialog closed (photo must still be there)") }
        }
        at(0.3) { [self] in
            // 中途失败留在废纸篓里的测试文件放回去
            if Self.lastTrash != nil { log("cleanup: putting back leftover \(record())"); restoreLastTrash(nil) }
            if let savedShortcuts { UserDefaults.standard.set(savedShortcuts, forKey: "customShortcuts") }
            else { UserDefaults.standard.removeObject(forKey: "customShortcuts") }
            FolderModel.mergeRawJPEG = savedMerge
            log("11-restored customShortcuts identical=\(UserDefaults.standard.data(forKey: "customShortcuts") == savedShortcuts ? 1 : 0)")
            log("done")
            NSApp.terminate(nil)
        }
    }

    /// --peekkeeptest <文件夹>：贴合预览里把窗口挪开再翻页，开关打开时窗口中心留在挪到的位置，关掉时回到进入预览前的中心
    /// --wraptest <文件夹>：最后一张再往后翻应停住；打开「回到第一张」后才绕回去
    func runWrapTest() {
        let saved = Self.wrapAround
        goTo(folder.count - 1)
        Self.wrapAround = false
        navigate(1)
        NSLog("WRAPTEST wrap=off after → index=%d of %d", folder.index, folder.count)
        goTo(0)
        navigate(-1)
        NSLog("WRAPTEST wrap=off at first, after ← index=%d", folder.index)
        goTo(folder.count - 1)
        Self.wrapAround = true
        navigate(1)
        NSLog("WRAPTEST wrap=on after → index=%d", folder.index)
        // 再停在最后一张按一次，截回弹中途和提示
        goTo(folder.count - 1)
        Self.wrapAround = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
            navigate(1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [self] in
                if let i = CommandLine.arguments.firstIndex(of: "--wraptest-shot"), i + 1 < CommandLine.arguments.count {
                    captureWindow(to: CommandLine.arguments[i + 1], raw: true)
                }
                Self.wrapAround = saved
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            }
        }
    }

    /// --ocrtest <输出目录> <文件夹>：图中文字。每张图的识别结果、经菜单复制再读剪贴板、叠加层在适应窗口 / 放大 / 平移时
    /// 是否对齐、连翻时有没有分析、关掉设置后不再自动分析、叠加层拿到焦点时方向键照常翻页；截图带文字高亮
    func runOCRTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        func log(_ s: String) { NSLog("OCRTEST %@", s) }
        let savedAuto = TextRecognition.autoAnalyze, savedWrap = Self.wrapAround
        // 测试会动剪贴板：先存下用户原来的内容，结束时放回去
        let pb = NSPasteboard.general
        let savedPB: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { old in
            let item = NSPasteboardItem()
            for t in old.types { if let d = old.data(forType: t) { item.setData(d, forType: t) } }
            return item
        }
        log("supported liveText=\(TextRecognition.liveTextSupported ? 1 : 0) vision=\(TextRecognition.canRecognize ? 1 : 0) locales=\(TextRecognition.analyzerLocales.prefix(6).joined(separator: ","))")
        let photoMenu = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.items.contains { $0.action == #selector(toggleCompare(_:)) } }
        let menuItem = photoMenu?.items.first { $0.action == #selector(copyAllText(_:)) }
        log("menu item=\(menuItem?.title ?? "nil") key=\(menuItem.map { ($0.keyEquivalentModifierMask.contains(.option) ? "⌥" : "") + "⌘" + $0.keyEquivalent } ?? "-") context=\(imageView.menu?.items.contains { $0.action == #selector(copyAllText(_:)) } == true ? 1 : 0)")
        TextRecognition.autoAnalyze = true
        guard let lt = liveText else { log("no liveText"); NSApp.terminate(nil); return }
        let overlay = lt.debugOverlay
        var boxes: [String: CGRect] = [:]
        if let txt = try? String(contentsOfFile: folder.items.first?.url.deletingLastPathComponent().appendingPathComponent("boxes.txt").path ?? "", encoding: .utf8) {
            for line in txt.split(separator: "\n") {
                let p = line.split(separator: " ")
                if p.count == 6, let x = Double(p[2]), let y = Double(p[3]), let w = Double(p[4]), let h = Double(p[5]) {
                    boxes[String(p[1])] = CGRect(x: x, y: y, width: w, height: h)
                }
            }
        }
        func index(of name: String) -> Int? { folder.items.firstIndex { $0.url.lastPathComponent == name } }
        /// 照片像素坐标（左上原点）→ 照片视图里的点
        func viewPoint(_ px: CGPoint) -> CGPoint {
            let f = imageView.imageFrame, size = imageView.pixelSize
            return CGPoint(x: f.minX + px.x / size.width * f.width, y: f.minY + px.y / size.height * f.height)
        }
        func align(_ tag: String, textKey: String, offPx: CGPoint) {
            let f = imageView.imageFrame, b = imageView.bounds
            let cr = overlay.contentsRect
            let mapped = CGRect(x: cr.minX * b.width, y: cr.minY * b.height, width: cr.width * b.width, height: cr.height * b.height)
            let err = max(abs(mapped.minX - f.minX), abs(mapped.minY - f.minY), abs(mapped.maxX - f.maxX), abs(mapped.maxY - f.maxY))
            var hits = "-"
            if let box = boxes[textKey] {
                // 取第一行文字靠左五分之一处（正中可能落在两个词之间的空格上）
                let c = viewPoint(CGPoint(x: box.minX + box.width * 0.2, y: box.midY))
                let off = viewPoint(offPx)
                let inC = b.contains(c), inOff = b.contains(off)
                let hitOn = inC ? lt.hasInteractiveItem(at: c) : false
                let hitOff = inOff ? lt.hasInteractiveItem(at: off) : false
                // 窗口层面的命中：文字上落到叠加层，别处落到照片视图（拖动、平移、双击缩放照常）
                let winHit = view.window?.contentView?.hitTest(imageView.convert(c, to: view.window?.contentView?.superview))
                let winOff = view.window?.contentView?.hitTest(imageView.convert(off, to: view.window?.contentView?.superview))
                hits = String(format: "textCenter=(%.0f,%.0f) visible=%d hasText=%d | off=(%.0f,%.0f) visible=%d hasText=%d | hit text→%@ off→%@ | dblClickIgnored text=%d off=%d",
                              c.x, c.y, inC ? 1 : 0, hitOn ? 1 : 0, off.x, off.y, inOff ? 1 : 0, hitOff ? 1 : 0,
                              winHit.map { String(describing: type(of: $0)) } ?? "nil", winOff.map { String(describing: type(of: $0)) } ?? "nil",
                              (imageView.ignoresDoubleClick?(c) ?? false) ? 1 : 0, (imageView.ignoresDoubleClick?(off) ?? false) ? 1 : 0)
            }
            // 文字可点的范围（叠加层自己报的）和这行字在照片上的位置比：按 2pt 网格扫出命中区域的外框
            if let box = boxes[textKey] {
                let a = viewPoint(box.origin), z = viewPoint(CGPoint(x: box.maxX, y: box.maxY))
                let expect = CGRect(x: a.x, y: a.y, width: z.x - a.x, height: z.y - a.y)
                let search = expect.insetBy(dx: -30, dy: -16 * imageView.displayedScale).intersection(b)
                var hitBox = CGRect.null
                for y in stride(from: search.minY, to: search.maxY, by: 2) {
                    for x in stride(from: search.minX, to: search.maxX, by: 2) where lt.hasInteractiveItem(at: CGPoint(x: x, y: y)) {
                        hitBox = hitBox.union(CGRect(x: x, y: y, width: 0.01, height: 0.01))
                    }
                }
                let vis = expect.intersection(b)
                hits += hitBox.isNull ? " | hitBox=none" : String(format: " | textBox(visible)=(%.0f,%.0f %.0fx%.0f) hitBox=(%.0f,%.0f %.0fx%.0f) centerDelta=(%.1f,%.1f)",
                                                                   vis.minX, vis.minY, vis.width, vis.height, hitBox.minX, hitBox.minY, hitBox.width, hitBox.height,
                                                                   hitBox.midX - vis.midX, hitBox.midY - vis.midY)
            }
            log(String(format: "ALIGN %@ scale=%.3f imageRect=(%.1f,%.1f %.1fx%.1f) overlayContents=(%.1f,%.1f %.1fx%.1f) maxErr=%.2fpt | %@",
                       tag, imageView.displayedScale, f.minX, f.minY, f.width, f.height, mapped.minX, mapped.minY, mapped.width, mapped.height, err, hits))
        }
        var steps: [(Double, () -> Void)] = []
        func step(_ delay: Double, _ f: @escaping () -> Void) { steps.append((delay, f)) }
        func run() {
            guard !steps.isEmpty else { return }
            let (d, f) = steps.removeFirst()
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { f(); run() }
        }
        func copyViaMenu(_ tag: String, then: @escaping () -> Void) {
            pb.clearContents()
            let enabled = menuItem.map { validateMenuItem($0) } ?? false
            let sent = NSApp.sendAction(#selector(copyAllText(_:)), to: nil, from: menuItem)
            if !sent { copyAllText(menuItem) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
                let text = pb.string(forType: .string) ?? ""
                log("COPY \(tag) enabled=\(enabled ? 1 : 0) sentViaResponderChain=\(sent ? 1 : 0) source=\(debugCopyTextSource) flash=\"\(diagnostics.hudNameText)\" pasteboard=\(text.isEmpty ? "(empty)" : text.replacingOccurrences(of: "\n", with: " | "))")
                then()
            }
        }
        let names = ["01-sign.jpg", "02-screenshot.png", "03-notext.jpg"]
        // 1. 每张图：停下来以后自动分析的结果，以及直接用 Vision 识别的结果
        for name in names {
            step(0) { [self] in if let i = index(of: name) { goTo(i) } }
            step(0.3) { log("\(name) 0.3s after paging: analyses=\(lt.analysisCount) visible=\(lt.debugVisible ? 1 : 0) (dwell not reached yet)") }
            step(2.2) { [self] in
                log("\(name) LIVETEXT analyses=\(lt.analysisCount) visible=\(lt.debugVisible ? 1 : 0) lines=\(TextRecognition.lines(of: lt.transcript ?? "").joined(separator: " | "))")
                if let img = imageView.currentImage {
                    log("\(name) analyzed image \(img.width)x\(img.height) of original \(Int(imageView.pixelSize.width))x\(Int(imageView.pixelSize.height))")
                    TextRecognition.recognizeLines(in: img) { lines in log("\(name) VISION lines=\(lines.joined(separator: " | "))") }
                }
            }
            step(1.5) {}
        }
        // 2. 路牌：适应窗口 / 放大 / 平移时叠加层和照片对齐；高亮截图
        step(0) { [self] in if let i = index(of: "01-sign.jpg") { goTo(i) } }
        step(2.0) {
            align("fit", textKey: "人民路_出口", offPx: CGPoint(x: 1505, y: 655))
            overlay.selectableItemsHighlighted = true
            log("countBeforeZoom=\(lt.analysisCount)")
        }
        step(0.8) { [self] in
            captureWindow(to: outDir + "/sign-fit-highlight.png", raw: true)
            imageView.zoomActual(centeredOn: CGPoint(x: 0.47, y: 0.33), animated: false)
        }
        step(1.5) { [self] in
            align("zoomed", textKey: "人民路_出口", offPx: CGPoint(x: 1505, y: 655))
            captureWindow(to: outDir + "/sign-zoomed-highlight.png", raw: true)
            imageView.debugPan(dx: -260, dy: 140)
        }
        step(0.6) { [self] in
            align("panned", textKey: "人民路_出口", offPx: CGPoint(x: 1505, y: 655))
            log("afterZoomPan analyses=\(lt.analysisCount) (full-res swap must not re-analyze) shown image width=\(imageView.currentImage?.width ?? 0)")
            captureWindow(to: outDir + "/sign-panned-highlight.png", raw: true)
            imageView.fit()
        }
        step(0.5) {
            align("fit-again", textKey: "人民路_出口", offPx: CGPoint(x: 1505, y: 655))
            overlay.selectableItemsHighlighted = false
        }
        // 3. 菜单复制（有现成分析结果）
        step(0.2) { copyViaMenu("sign", then: {}) }
        step(3.0) {}
        // 4. 截图风格的图：高亮截图 + 菜单复制
        step(0) { [self] in if let i = index(of: "02-screenshot.png") { goTo(i) } }
        step(2.0) { [self] in
            align("shot-fit", textKey: "电话_010-6253-8899", offPx: CGPoint(x: 1400, y: 800))
            overlay.selectableItemsHighlighted = true
        }
        step(0.8) { [self] in
            captureWindow(to: outDir + "/screenshot-highlight.png", raw: true)
            overlay.selectableItemsHighlighted = false
            copyViaMenu("screenshot", then: {})
        }
        step(3.0) {}
        // 5. 没有文字
        step(0) { [self] in if let i = index(of: "03-notext.jpg") { goTo(i) } }
        step(2.0) { copyViaMenu("notext", then: {}) }
        step(3.0) {}
        // 6. 叠加层拿到键盘焦点（选中过文字）时，方向键照常翻页，翻页后焦点交回照片视图
        step(0) { [self] in if let i = index(of: "01-sign.jpg") { goTo(i) } }
        step(2.0) { [self] in
            guard let w = view.window else { return }
            // 真实使用时拖选文字后，第一响应者是叠加层里选文字的那个视图
            let took = w.makeFirstResponder(lt.selectionView ?? overlay)
            // 「编辑 › 拷贝」（⌘C）这时沿响应链找到的是谁：选中文字后 ⌘C 要落到叠加层上
            var r: NSResponder? = w.firstResponder, copyTarget: NSResponder?
            while let cur = r, copyTarget == nil { if cur.responds(to: #selector(NSText.copy(_:))) { copyTarget = cur }; r = cur.nextResponder }
            log("KEYS copy: firstResponder=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") copyTarget=\(copyTarget.map { String(describing: type(of: $0)) } ?? "nil")")
            let before = folder.index
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                        characters: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)),
                                        charactersIgnoringModifiers: String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), isARepeat: false, keyCode: 124) {
                w.sendEvent(e)
            }
            log("KEYS overlayTookFocus=\(took ? 1 : 0) index \(before)→\(folder.index) firstResponderAfter=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        }
        // 6b. 选中文字后「编辑 › 拷贝」：macOS 14 起用 selectedText；再试 macOS 13 的做法（⌘C 交给叠加层）
        step(0) { [self] in if let i = index(of: "01-sign.jpg") { goTo(i) } }
        step(2.0) { [self] in
            guard #available(macOS 14, *) else { log("SELCOPY skipped (macOS 13)"); return }
            let copyItem = NSMenuItem(title: "", action: #selector(copy(_:)), keyEquivalent: "")
            let enabledBefore = validateMenuItem(copyItem)
            let full = overlay.text
            if let r = full.range(of: "People Road") { overlay.selectedRanges = [r] }
            let enabledAfter = validateMenuItem(copyItem)
            pb.clearContents()
            copy(copyItem)
            log("SELCOPY selected=\"\(overlay.selectedText)\" copyEnabled before=\(enabledBefore ? 1 : 0) after=\(enabledAfter ? 1 : 0) pasteboard=\(pb.string(forType: .string) ?? "(empty)")")
            pb.clearContents()
            lt.copySelection(legacy: true)
        }
        step(0.5) {
            log("SELCOPY legacy(selection view copies itself) pasteboard=\(pb.string(forType: .string) ?? "(empty)")")
        }
        // 6c. 放大后原图已经换上来时用原图分析（4500 万像素）：看分析能不能出结果、花多久
        if index(of: "16-big.jpg") != nil {
            var t0: CFAbsoluteTime = 0
            step(0) { [self] in if let i = index(of: "16-big.jpg") { goTo(i) } }
            step(2.0) { [self] in
                log("BIG preview analysis visible=\(lt.debugVisible ? 1 : 0) image=\(imageView.currentImage?.width ?? 0)")
                imageView.zoomActual(centeredOn: CGPoint(x: 0.5, y: 0.5), animated: false)
            }
            step(3.0) { [self] in
                guard let img = imageView.currentImage else { return }
                t0 = CFAbsoluteTimeGetCurrent()
                lt.analyze(img)
                log("BIG analyzing full-res directly \(img.width)x\(img.height)")
            }
            step(6.0) { [self] in
                log(String(format: "BIG full-res direct: hasAnalysis=%d after %.1fs (system fails on images this large)", lt.transcript != nil ? 1 : 0, CFAbsoluteTimeGetCurrent() - t0))
                // 走正常入口：重新计停留时间，到时候按大小挑图
                diagnostics.restartLiveText()
            }
            step(3.0) { [self] in log("BIG via viewer: shown=\(imageView.currentImage?.width ?? 0) analyzed=\(lt.analyzedImage?.width ?? 0) hasAnalysis=\(lt.transcript != nil ? 1 : 0) visible=\(lt.debugVisible ? 1 : 0)") }
            // 路牌原图 4000×3000：放大后换上来的原图直接分析
            step(0) { [self] in if let i = index(of: "01-sign.jpg") { goTo(i) } }
            step(1.5) { [self] in imageView.zoomActual(centeredOn: CGPoint(x: 0.5, y: 0.5), animated: false) }
            step(2.5) { [self] in
                guard let img = imageView.currentImage else { return }
                lt.analyze(img)
                log("BIG sign full-res \(img.width)x\(img.height) bpc=\(img.bitsPerComponent) alpha=\(img.alphaInfo.rawValue)")
            }
            step(4.0) { log("BIG sign full-res hasAnalysis=\(lt.transcript != nil ? 1 : 0) lines=\(TextRecognition.lines(of: lt.transcript ?? "").joined(separator: " | "))") }
        }
        // 7. 关掉设置：不再自动分析；菜单命令照常可用（走 Vision）
        step(1.0) { [self] in
            TextRecognition.autoAnalyze = false
            SettingsWindowController.notify("liveText")
            log("SETTING off visibleAfterOff=\(lt.debugVisible ? 1 : 0)")
            if let i = index(of: "02-screenshot.png") { goTo(i) }
        }
        var countAtOff = 0
        step(0.01) { countAtOff = lt.analysisCount }
        step(2.0) {
            log("SETTING off: analyses \(countAtOff)→\(lt.analysisCount) visible=\(lt.debugVisible ? 1 : 0)")
            copyViaMenu("screenshot-settingOff", then: {})
        }
        step(3.0) {
            TextRecognition.autoAnalyze = true
            SettingsWindowController.notify("liveText")
        }
        step(2.0) { log("SETTING on again: analyses \(countAtOff)→\(lt.analysisCount) visible=\(lt.debugVisible ? 1 : 0)") }
        // 8. 连翻：30ms 一张连翻 40 张，期间不应开始任何分析；停下来半秒后只分析停住的那一张
        var burstStart = 0, maxDuringBurst = 0, rapidSeen = false
        step(0.5) { [self] in
            Self.wrapAround = true
            burstStart = lt.analysisCount
            var n = 0
            let timer = Timer(timeInterval: 0.03, repeats: true) { [self] t in
                navigate(1)
                rapidSeen = rapidSeen || MainActor.assumeIsolated { diagnostics.rapidPaging }
                maxDuringBurst = max(maxDuringBurst, lt.analysisCount - burstStart)
                n += 1
                if n >= 40 {
                    t.invalidate()
                    log("BURST done steps=\(n) rapidPagingSeen=\(rapidSeen ? 1 : 0) analysesDuringBurst=\(maxDuringBurst) analyzing=\(lt.isAnalyzing ? 1 : 0)")
                }
            }
            RunLoop.main.add(timer, forMode: .common)
        }
        step(1.6) { log("BURST at end (+0.4s) analyses=\(lt.analysisCount - burstStart)") }
        step(0.25) { log("BURST after dwell analyses=\(lt.analysisCount - burstStart) (expect 1, only the photo it stopped on)") }
        step(2.0) { [self] in
            log("BURST settled analyses=\(lt.analysisCount - burstStart) visible=\(lt.debugVisible ? 1 : 0) on=\(folder.current?.url.lastPathComponent ?? "-")")
            TextRecognition.autoAnalyze = savedAuto
            Self.wrapAround = savedWrap
            pb.clearContents()
            if !savedPB.isEmpty { pb.writeObjects(savedPB) }
            log("done")
            NSApp.terminate(nil)
        }
        run()
    }

    func runPeekKeepTest() {
        guard let w = view.window else { return }
        let saved = ViewerViewController.peekKeepsPosition
        func center() -> String { String(format: "(%.0f,%.0f) size=%.0fx%.0f", w.frame.midX, w.frame.midY, w.frame.width, w.frame.height) }
        _ = diagnostics.beginPeek()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NSLog("PEEKKEEP entered: %@", center())
            w.setFrameOrigin(CGPoint(x: w.frame.minX + 200, y: w.frame.minY - 100))
            NSLog("PEEKKEEP moved +200,-100: %@", center())
            ViewerViewController.peekKeepsPosition = true
            self.goTo(self.folder.index + 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                NSLog("PEEKKEEP next (keep on): %@", center())
                ViewerViewController.peekKeepsPosition = false
                self.goTo(self.folder.index + 1)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    NSLog("PEEKKEEP next (keep off): %@", center())
                    ViewerViewController.peekKeepsPosition = saved
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// --windragtest <文件夹>：适应窗口时拖照片移动窗口、照片不动；放大后拖动平移照片、窗口不动；单击、双击照旧
    func runWindowDragTest() {
        guard let w = view.window else { return }
        ZoomableImageView.debugManualWindowDrag = true
        let center = imageView.convert(NSPoint(x: imageView.bounds.midX, y: imageView.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint) {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: imageView.mouseDown(with: e)
            case .leftMouseDragged: imageView.mouseDragged(with: e)
            default: imageView.mouseUp(with: e)
            }
        }
        // 窗口移动后，同一个屏幕位置在窗口里的坐标会变；按屏幕坐标模拟真实拖动
        func drag(by d: CGVector) {
            let startScreen = w.convertPoint(toScreen: center)
            mouse(.leftMouseDown, center)
            for k in 1...10 {
                let target = CGPoint(x: startScreen.x + d.dx * CGFloat(k) / 10, y: startScreen.y + d.dy * CGFloat(k) / 10)
                mouse(.leftMouseDragged, w.convertPoint(fromScreen: target))
            }
            mouse(.leftMouseUp, w.convertPoint(fromScreen: CGPoint(x: startScreen.x + d.dx, y: startScreen.y + d.dy)))
        }
        func state() -> String {
            let v = imageView.viewState
            return String(format: "win=(%.0f,%.0f) fit=%d zoom=%.2f center=(%.3f,%.3f)", w.frame.minX, w.frame.minY, v.fit ? 1 : 0, v.zoom, v.center.x, v.center.y)
        }
        NSLog("WINDRAG before: %@", state())
        drag(by: CGVector(dx: 120, dy: -80))
        NSLog("WINDRAG after fit drag (+120,-80): %@", state())
        imageView.toggleFitActual(at: imageView.convert(center, from: nil))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSLog("WINDRAG zoomed: %@", state())
            drag(by: CGVector(dx: 120, dy: -80))
            NSLog("WINDRAG after zoomed drag (+120,-80): %@", state())
            NSApp.terminate(nil)
        }
    }

    /// --pausetest <文件夹>：放映中单击暂停（不再换图）、再单击继续；双击仍是缩放、不暂停；拖动不暂停
    func runPauseTest() {
        let d = UserDefaults.standard
        let savedInterval = d.object(forKey: "slideshowInterval")
        diagnostics.setSlideshowInterval(2)
        guard let w = view.window else { return }
        let center = imageView.convert(NSPoint(x: imageView.bounds.midX, y: imageView.bounds.midY), to: nil)
        // 直接把事件交给图片视图：不抢前台、不进全屏，用户在用别的软件时也能测
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int) {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: imageView.mouseDown(with: e)
            case .leftMouseDragged: imageView.mouseDragged(with: e)
            default: imageView.mouseUp(with: e)
            }
        }
        func click(_ n: Int = 1) { mouse(.leftMouseDown, center, clicks: n); mouse(.leftMouseUp, center, clicks: n) }
        func state(_ tag: String) {
            NSLog("PAUSE %@ active=%d paused=%d key=%d appActive=%d front=%@ index=%d scale=%@", tag, slideshowActive ? 1 : 0, diagnostics.slideshowPaused ? 1 : 0,
                  w.isKeyWindow ? 1 : 0, NSApp.isActive ? 1 : 0, NSWorkspace.shared.frontmostApplication?.localizedName ?? "-", folder.index, imageView.fitDiagnostics)
            // 右键菜单里的放映项：放映中（含暂停）应是「停止」
            if let it = imageView.menu?.items.first(where: { $0.action == #selector(toggleSlideshow(_:)) }) {
                let enabled = validateMenuItem(it)
                NSLog("PAUSE %@ context item title=%@ enabled=%d", tag, it.title, enabled ? 1 : 0)
            }
        }
        var t = 0.0
        var idx = 0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.3) { self.diagnostics.scheduleSlideshowTimer() }
        at(2.0) { click() }
        let wait = NSEvent.doubleClickInterval + 0.3
        NSLog("PAUSE doubleClickInterval=%.2f", NSEvent.doubleClickInterval)
        at(wait) { state("1-after single click (expect paused)"); idx = self.folder.index }
        at(3.0) { NSLog("PAUSE 2-3s later indexSame=%d", self.folder.index == idx ? 1 : 0) }
        at(0.1) { click() }
        at(wait) { state("3-click again (expect playing)"); idx = self.folder.index }
        at(2.2) { NSLog("PAUSE 4-advanced after resume=%d", self.folder.index != idx ? 1 : 0) }
        at(0.1) { click(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { click(2) } }
        at(wait + 0.2) { state("5-double click (expect still playing)") }
        at(0.2) {
            self.imageView.fit()
            mouse(.leftMouseDown, center, clicks: 1)
            mouse(.leftMouseDragged, NSPoint(x: center.x + 80, y: center.y + 40), clicks: 1)
            mouse(.leftMouseUp, NSPoint(x: center.x + 80, y: center.y + 40), clicks: 1)
        }
        at(wait + 0.1) { state("6-drag (expect still playing)") }
        // 右键菜单开着的时候不换图：真的弹出菜单，开 3.2 秒（间隔 2 秒，不停的话至少换一张）再关掉。
        // 程序不在前台时，用户在别处点一下菜单就被系统收掉了：开的时间不够就不算这一步，不当成失败
        var menuHeldFully = false
        func popUp(seconds: Double) {
            guard let menu = self.imageView.menu,
                  let e = NSEvent.mouseEvent(with: .rightMouseDown, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            let before = self.folder.index
            var during = ""
            let probe = Timer(timeInterval: seconds - 0.2, repeats: false) { _ in
                during = MainActor.assumeIsolated { "held=\(self.slideshowHeldByMenu ? 1 : 0) timerRunning=\(self.diagnostics.slideshowTimerRunning ? 1 : 0) indexSame=\(self.folder.index == before ? 1 : 0)" }
            }
            let close = Timer(timeInterval: seconds, repeats: false) { _ in menu.cancelTracking() }
            RunLoop.main.add(probe, forMode: .common)
            RunLoop.main.add(close, forMode: .common)
            let t0 = Date()
            NSMenu.popUpContextMenu(menu, with: e, for: self.imageView)
            let open = Date().timeIntervalSince(t0)
            probe.invalidate()
            close.invalidate()
            menuHeldFully = open >= seconds - 0.1
            if !menuHeldFully {
                NSLog("PAUSE menu dismissed early after %.1fs (wanted %.1fs; another app took the click), step skipped", open, seconds)
                return
            }
            NSLog("PAUSE menu open %.1fs: while open %@ | after close held=%d timerRunning=%d paused=%d indexSame=%d", open, during,
                  self.slideshowHeldByMenu ? 1 : 0, self.diagnostics.slideshowTimerRunning ? 1 : 0, self.diagnostics.slideshowPaused ? 1 : 0, self.folder.index == before ? 1 : 0)
        }
        // 到这里应该正好暂停过 2 次（第 1、3 步），还没停过；后面每一步都核对次数
        func counts(_ toggles: Int) -> String {
            let ok = self.debugPauseToggles == toggles && self.debugSlideshowStops == 0
            return "toggles=\(self.debugPauseToggles) stops=\(self.debugSlideshowStops) (expect \(toggles), 0)" + (ok ? "" : " — outside input, result not valid")
        }
        at(0.3) { idx = self.folder.index; popUp(seconds: 3.2) }
        at(3.2 + 2.6) {
            if menuHeldFully { NSLog("PAUSE 7-after menu closed: advanced=%d (expect 1) %@", self.folder.index != idx ? 1 : 0, counts(2)) }
        }
        at(0.1) { click() }
        at(wait + 0.6) { state("8-paused by user before menu"); idx = self.folder.index; popUp(seconds: 1.0) }
        at(1.0 + 2.6) {
            if menuHeldFully {
                state("9-menu closed after user pause (expect paused, same photo)")
                NSLog("PAUSE 9 indexSame=%d %@", self.folder.index == idx ? 1 : 0, counts(3))
            }
            // 收尾接在这一步后面排，不单独定时：后台时定时会晚到，两步挨得近可能前后颠倒
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.stopSlideshow()
                if let savedInterval { d.set(savedInterval, forKey: "slideshowInterval") } else { d.removeObject(forKey: "slideshowInterval") }
                if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSApp.terminate(nil) }
            }
        }
    }

    /// --pantest <文件夹>：放大后往各方向拖很远，图片边缘应贴住窗口边缘不再移动；比窗口小的方向居中
    func runPanTest() {
        guard let w = view.window else { return }
        func drag(_ dx: CGFloat, _ dy: CGFloat) {
            let c = imageView.convert(NSPoint(x: imageView.bounds.midX, y: imageView.bounds.midY), to: nil)
            for (type, p) in [(NSEvent.EventType.leftMouseDown, c), (.leftMouseDragged, NSPoint(x: c.x + dx, y: c.y + dy)), (.leftMouseUp, NSPoint(x: c.x + dx, y: c.y + dy))] {
                guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                switch type {
                case .leftMouseDown: imageView.mouseDown(with: e)
                case .leftMouseDragged: imageView.mouseDragged(with: e)
                default: imageView.mouseUp(with: e)
                }
            }
        }
        func state(_ tag: String) {
            let f = imageView.debugImageFrame, b = imageView.bounds
            NSLog("PAN %@ frame=(%.0f,%.0f %.0fx%.0f) view=%.0fx%.0f left=%.0f right=%.0f bottom=%.0f top=%.0f", tag, f.minX, f.minY, f.width, f.height,
                  b.width, b.height, f.minX, f.maxX - b.width, f.minY, f.maxY - b.height)
        }
        imageView.actualSize()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            state("0-100%")
            drag(0, -5000); state("1-dragged far up (expect top=0)")
            drag(0, 10000); state("2-dragged far down (expect bottom=0)")
            drag(-8000, 0); state("3-dragged far left (expect right=0)")
            drag(8000, 0); state("4-dragged far right (expect left=0)")
            imageView.fit()
            imageView.debugToggle(at: CGPoint(x: 5, y: 5))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                state("5-zoom at corner (expect no gap: left<=0 bottom<=0)")
                NSApp.terminate(nil)
            }
        }
    }

    /// --thumbtest <输出目录> <文件夹>：缩略图大小切换后，栏高、格子大小、缩略图像素跟着变，照片区域让出空间
    func runThumbTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let saved = UserDefaults.standard.object(forKey: "thumbSize")
        func state(_ tag: String) {
            let layout = filmstrip.collectionView.collectionViewLayout as? NSCollectionViewFlowLayout
            let px = folder.items.first.flatMap { loader.cachedThumb(for: $0.url) }.map { max($0.width, $0.height) } ?? 0
            NSLog("THUMB %@ size=%.0f stripHeight=%.0f item=%.0f thumbPx=%d imageBottom=%.0f", tag, FilmstripView.thumbSize,
                  filmstrip.frame.height, layout?.itemSize.width ?? 0, px, imageView.frame.minY)
        }
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        at(0.5) { state("0-default") }
        for size in [128.0, 48.0] {
            at(0.2) { FilmstripView.thumbSize = size; SettingsWindowController.notify("thumbs") }
            at(1.5) { state("size \(Int(size))"); self.captureWindow(to: "\(outDir)/thumb-\(Int(size)).png", raw: true) }
        }
        at(0.3) {
            if let saved { UserDefaults.standard.set(saved, forKey: "thumbSize") } else { UserDefaults.standard.removeObject(forKey: "thumbSize") }
            NSApp.terminate(nil)
        }
    }

    /// 测试用：当前是否在贴合预览、窗口比例、是不是打开时自动进的
    /// 正在按照片比例预览（窗口临时变成照片的形状）
    func debugEnterPeek() { imageView.enterPeek() }

    var debugPeekState: String {
        let f = view.window?.frame ?? .zero
        let px = imageView.pixelSize
        return String(format: "peeking=%d fromOpen=%d windowRatio=%.3f imageRatio=%.3f filmstripHidden=%d",
                      diagnostics.peekActive ? 1 : 0, diagnostics.peekOpenedFromOpen ? 1 : 0, f.width / max(f.height, 1), px.width / max(px.height, 1), filmstrip.isHidden ? 1 : 0)
    }

    func debugPressEsc() {
        guard let w = view.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else { return }
        imageView.keyDown(with: e)
    }

    func debugPressNext() {
        guard let w = view.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124) else { return }
        imageView.keyDown(with: e)
    }

    func debugPressSpace() {
        guard let w = view.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                             context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) else { return }
        imageView.keyDown(with: e)
    }

    func runListTest() {
        NSLog("LIST opened=%@ count=%d items=%@", folder.current?.url.lastPathComponent ?? "-", folder.count,
              folder.items.map(\.url.lastPathComponent).joined(separator: ","))
        // 打开时就开始计时，直到画面出来（最多等 15 秒），量的是用户看到的等待时间
        let opened = Date()
        var i = 0
        func waitShown(_ start: Date, _ done: @escaping () -> Void) {
            // 当前这张的尺寸对上了才算显示出来，免得把上一张的画面当成这一张
            let want = folder.current.flatMap { loader.cachedInfo(for: $0.url)?.pixelSize }
            let shown = imageView.debugHasImage && want != nil && imageView.pixelSize == want
            if shown || Date().timeIntervalSince(start) > 15 { done(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { waitShown(start, done) }
        }
        func step() {
            guard i < folder.count else { NSApp.terminate(nil); return }
            let start = i == 0 ? opened : Date()
            if i > 0 { goTo(i) }
            waitShown(start) { [self] in
                let px = imageView.pixelSize
                NSLog("LIST %@ shown=%d size=%.0fx%.0f after=%.2fs", folder.current?.url.lastPathComponent ?? "-", imageView.debugHasImage ? 1 : 0,
                      px.width, px.height, Date().timeIntervalSince(start))
                i += 1
                if CommandLine.arguments.contains("--zoom-full"), i == 1 {
                    // 放大到 100%，等全分辨率图换上来，记录用了多久
                    let z = Date()
                    let before = imageView.debugImage?.width ?? 0
                    zoomActual(nil)
                    func waitFull() {
                        let w = imageView.debugImage?.width ?? 0
                        if w > before || Date().timeIntervalSince(z) > 20 {
                            NSLog("LIST zoom 100%%: backing %d -> %d after=%.2fs", before, w, Date().timeIntervalSince(z))
                            NSApp.terminate(nil)
                            return
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitFull() }
                    }
                    waitFull()
                    return
                }
                step()
            }
        }
        step()
    }

    /// --esctest <文件夹>：Esc 关闭开着时，放大先回适应窗口，再按关窗口；关着时不关窗口
    func runEscTest() {
        let saved = Self.escCloses
        func esc() {
            guard let w = view.window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: w.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false, keyCode: 53) else { return }
            imageView.keyDown(with: e)
        }
        Self.escCloses = false
        esc()
        NSLog("ESC off: window visible=%d", view.window?.isVisible == true ? 1 : 0)
        Self.escCloses = true
        imageView.actualSize()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            esc()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                NSLog("ESC on, zoomed -> fit=%d window visible=%d", imageView.isFit ? 1 : 0, view.window?.isVisible == true ? 1 : 0)
                Self.escCloses = saved   // 关窗口会退出进程，先恢复设置
                Self.escCloses = true
                NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                    Self.escCloses = saved
                    NSLog("ESC on, fit -> app terminating (window closed)")
                }
                esc()
            }
        }
    }

    /// --xhs-shots <输出目录> <文件夹>：小红书配图用的几张原始窗口截图
    func runXhsShots(outDir: String) {
        guard let window = view.window else { return }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        window.setFrame(CGRect(x: 0, y: 0, width: 1440, height: 900), display: true)
        window.center()
        var t = 0.0
        func at(_ dt: Double, _ f: @escaping () -> Void) { t += dt; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: f) }
        func cap(_ name: String) { captureWindow(to: "\(outDir)/\(name).png", raw: true) }
        at(0.3) { self.goTo(0) }
        at(1.6) { self.pokeControls() }
        at(0.4) { cap("browse") }
        at(0.2) { self.toggleInfoPanel(nil) }
        at(1.2) { self.pokeControls() }
        at(0.4) { cap("info") }
        at(0.2) { self.toggleInfoPanel(nil); self.goTo(2) }
        at(1.6) {
            // 哈尔施塔特：在湖边房子那里按 0
            let b = self.imageView.bounds
            self.imageView.debugToggle(at: CGPoint(x: b.width * 0.66, y: b.height * 0.62))
        }
        at(2.4) { self.pokeControls() }
        at(0.4) { cap("zoom") }
        // 贴合预览用最后一张（文件夹里放一张竖图，窗口收窄才看得出效果）
        at(0.2) { self.imageView.fit(); self.goTo(max(self.folder.count - 1, 0)) }
        at(1.4) { _ = self.diagnostics.beginPeek() }
        at(1.6) { cap("peek") }
        at(0.3) { self.diagnostics.endPeek() }
        at(1.0) { NSApp.terminate(nil) }
    }

    func runBrowseShots(outDir: String) {
        guard let window = view.window else { return }
        window.setFrame(CGRect(x: 0, y: 0, width: 1440, height: 900), display: true)
        window.center()
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        // --no-strip：收起缩略图栏，照片和窗口一样大，截出来没有黑边
        if CommandLine.arguments.contains("--no-strip"), filmstripHeight.constant > 0 { toggleFilmstrip(nil) }
        let total = folder.count
        for i in 0..<total {
            let t = 0.4 + Double(i) * 1.6
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.goTo(i) }
            DispatchQueue.main.asyncAfter(deadline: .now() + t + 1.0) { [weak self] in self?.pokeControls() }
            DispatchQueue.main.asyncAfter(deadline: .now() + t + 1.35) { [weak self] in
                self?.captureWindow(to: URL(fileURLWithPath: outDir)
                    .appendingPathComponent(String(format: "browse-%02d.png", i + 1)).path)
            }
        }
        // --idle：最后一张停着不动，等控件自己隐藏后再截一张（宣传片里「工具条自己让开」用）
        let idle = CommandLine.arguments.contains("--idle")
        let end = 0.4 + Double(total) * 1.6 + 0.5
        if idle {
            DispatchQueue.main.asyncAfter(deadline: .now() + end + 4.5) { [weak self] in
                self?.captureWindow(to: URL(fileURLWithPath: outDir)
                    .appendingPathComponent(String(format: "browse-%02d-idle.png", total)).path)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + end + (idle ? 5.5 : 0)) { NSApp.terminate(nil) }
    }

    func runShotSequence(outDir: String) {
        guard let window = view.window else { return }
        window.setFrame(CGRect(x: 0, y: 0, width: 1440, height: 900), display: true)
        window.center()
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        func shot(_ name: String, at actionTime: Double, capture captureTime: Double,
                  showControls: Bool = true, include: (() -> NSWindow?)? = nil,
                  _ action: @escaping () -> Void = {}) {
            DispatchQueue.main.asyncAfter(deadline: .now() + actionTime) { [weak self] in
                guard let self else { return }
                action()
            }
            // 抓拍前唤醒控件（静默 3 秒会触发自动隐藏），留 0.35s 淡入
            if showControls {
                DispatchQueue.main.asyncAfter(deadline: .now() + captureTime - 0.35) { [weak self] in
                    self?.pokeControls()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + captureTime) { [weak self] in
                guard let self else { return }
                self.captureWindow(to: URL(fileURLWithPath: outDir).appendingPathComponent(name).path,
                                   includePanel: include?())
            }
        }

        // 1 浏览主视图（全景 + 信息卡）
        shot("01-browse.png", at: 0.4, capture: 2.6) { self.goTo(4) }
        // 2 EXIF 面板（带 EXIF 的 HEIC）
        shot("02-exif.png", at: 3.2, capture: 6.6) {
            self.goTo(2)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.toggleInfoPanel(nil) }
        }
        // 3 100% 细节
        shot("03-zoom.png", at: 7.0, capture: 8.8) {
            self.toggleInfoPanel(nil)
            self.imageView.actualSize()
        }
        // 4 全屏沉浸（控件自动隐藏）
        shot("04-slideshow.png", at: 9.2, capture: 13.4, showControls: false) {
            self.imageView.fit()
            self.view.window?.toggleFullScreen(nil)
            self.diagnostics.pointerExitedControls()
        }
        // 5 导出面板（sheet 打开 + 预估大小就绪）
        shot("05-export.png", at: 13.8, capture: 19.6, include: { self.diagnostics.batchAlertWindow }) {
            if let window = self.view.window, window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.presentBatchSheetForShot() }
        }
        // 收尾退出
        DispatchQueue.main.asyncAfter(deadline: .now() + 22.0) {
            if let panel = self.exportSavePanel, let parent = panel.sheetParent {
                parent.endSheet(panel)
            }
            exit(0)
        }
    }

    /// 抓取自身窗口（.optionIncludingWindow 只渲染窗口自身内容，不受遮挡影响）；
    /// sheet 弹窗单独抓取后合成到相对位置。系统允许应用抓取自己的窗口，无需 TCC 授权
    /// raw：按窗口原尺寸保存，不规格化到商店截图尺寸
    func captureWindow(to path: String, includePanel: NSWindow? = nil, raw: Bool = false, target: NSWindow? = nil) {
        guard let window = target ?? view.window, let screen = window.screen ?? NSScreen.main else { return }
        let wid = CGWindowID(window.windowNumber)
        // AppKit 坐标（左下原点）→ CG 坐标（左上原点），限定只抓窗口矩形
        let f = window.frame
        let cgRect = CGRect(x: f.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        guard let img = CGWindowListCreateImage(cgRect, [.optionIncludingWindow],
                                                wid, .bestResolution) else {
            NSLog("SHOT capture failed")
            return
        }
        if raw {
            if let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                          "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
            }
            return
        }
        var sheetImg: CGImage?
        var sheetRel = CGPoint.zero   // sheet 左上角相对窗口左上角（点）
        if let sw = includePanel {
            let sf = sw.frame
            let sRect = CGRect(x: sf.minX, y: screen.frame.maxY - sf.maxY, width: sf.width, height: sf.height)
            sheetImg = CGWindowListCreateImage(sRect, [.optionIncludingWindow],
                                               CGWindowID(sw.windowNumber), .bestResolution)
            sheetRel = CGPoint(x: sf.minX - f.minX, y: f.maxY - sf.maxY)
        }
        // 统一规格化到 2880×1800（aspect-cover、无 alpha）
        let tw = 2880, th = 1800
        let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: tw, height: th))
        let s: CGFloat = max(CGFloat(tw) / CGFloat(img.width), CGFloat(th) / CGFloat(img.height))
        let w: CGFloat = CGFloat(img.width) * s
        let h: CGFloat = CGFloat(img.height) * s
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (CGFloat(tw) - w) / 2, y: (CGFloat(th) - h) / 2, width: w, height: h))
        // 点 → 画布像素换算：img 像素宽 / 窗口点宽 = backingScale，再乘画布缩放 s
        let backing = f.width > 0 ? CGFloat(img.width) / f.width : 2
        let k = s * backing
        if let sheetImg {
            let sheetW = CGFloat(sheetImg.width) * s
            let sheetH = CGFloat(sheetImg.height) * s
            let sheetX = sheetRel.x * k
            let sheetY = CGFloat(th) - sheetRel.y * k - sheetH
            ctx.draw(sheetImg, in: CGRect(x: sheetX, y: sheetY, width: sheetW, height: sheetH))
        }
        guard let out = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                         "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, out, nil)
        CGImageDestinationFinalize(dest)
        NSLog("SHOT saved \(path)")
    }
}
#endif
