#if DEBUG
import AppKit

@MainActor
enum SystemPhotoLibraryPreviewSelfTest {
    static func drag(_ hit: NSView, from start: NSPoint, in window: NSWindow) {
        let manual = ZoomableImageView.debugManualWindowDrag
        ZoomableImageView.debugManualWindowDrag = true
        defer { ZoomableImageView.debugManualWindowDrag = manual }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let point = NSPoint(x: start.x + (type == .leftMouseDragged ? 12 : 0), y: start.y)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            switch type {
            case .leftMouseDown: hit.mouseDown(with: event)
            case .leftMouseDragged: hit.mouseDragged(with: event)
            default: hit.mouseUp(with: event)
            }
        }
    }

    static func run() -> Int32 {
        var checks = 0
        var failures: Int32 = 0
        func check(_ ok: Bool, _ message: String) {
            checks += 1
            if !ok {
                failures += 1
                NSLog("LIBRARYPREVIEWTEST FAIL %@", message)
            }
        }
        func find<T: NSView>(_ type: T.Type, _ view: NSView) -> T? {
            if let found = view as? T { return found }
            return view.subviews.lazy.compactMap { find(type, $0) }.first
        }
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let source = FakeLibrary()
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        host.contentViewController = viewer
        window.setContentSize(.init(width: 800, height: 600))
        let album = LibraryAlbum(id: "recent-preview-fixture", title: "Fixture")
        let assets = FakeAssets(count: 3)
        source.loads.last?.finish([album], assets)
        guard let canvas = find(ZoomableImageView.self, viewer.view), let strip = find(FilmstripView.self, viewer.view),
            let albums = find(NSPopUpButton.self, viewer.view),
            let pixel = CGContext(
                data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { return 1 }
        defer {
            viewer.stop()
            window.orderOut(nil)
        }
        func finish() {
            source.mainRequest?.finish(.image(pixel, final: true))
            viewer.view.layoutSubtreeIfNeeded()
        }
        func press(_ action: ShortcutAction, type: NSEvent.EventType = .keyDown, time: TimeInterval = 0) {
            guard let combo = Shortcuts.combo(for: action),
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: combo.modifiers, timestamp: time,
                    windowNumber: window.windowNumber, context: nil, characters: combo.chars,
                    charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode)
            else { return }
            window.makeFirstResponder(canvas)
            window.sendEvent(event)
        }
        func send(_ selector: Selector) -> Bool {
            viewer.responds(to: selector) && NSApp.sendAction(selector, to: viewer, from: nil)
        }
        finish()
        let frame = window.frame
        let minimum = window.minSize
        press(.peek)
        check(
            canvas.isPeeking && window.frame != frame && strip.isHidden && albums.isHiddenOrHasHiddenAncestor,
            "Space fits the window and hides browser controls")
        check(
            abs(canvas.bounds.width / canvas.bounds.height - 1.5) < 0.01, "landscape peek canvas matches the photo aspect ratio"
        )
        press(.next)
        source.changed?()
        source.loads.last?.finish([album], FakeAssets(count: 3, size: .init(width: 1600, height: 2400)))
        finish()
        check(
            canvas.isPeeking && abs(canvas.bounds.width / canvas.bounds.height - 2.0 / 3) < 0.01,
            "paging to portrait reshapes the actual canvas")
        press(.peek, type: .keyUp, time: 1)
        check(
            !canvas.isPeeking && window.frame == frame && window.minSize == minimum && !strip.isHidden
                && source.mainRequest?.asset == "0", "leaving peek restores the window, controls and original asset")
        check(
            send(#selector(ViewerViewController.toggleToolbar(_:))) && albums.isHiddenOrHasHiddenAncestor,
            "View menu hides the toolbar")
        _ = send(#selector(ViewerViewController.toggleToolbar(_:)))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for size in [NSSize(width: 640, height: 420), NSSize(width: 1000, height: 700)] {
                window.setContentSize(size)
                viewer.view.layoutSubtreeIfNeeded()
                guard let tools = find(SystemPhotoLibraryToolsView.self, viewer.view) else { return 1 }
                let albumFrame = albums.convert(albums.bounds, to: viewer.view)
                let toolsFrame = tools.convert(tools.bounds, to: viewer.view)
                let counter = viewer.position.convert(viewer.position.bounds, to: viewer.view)
                let filename = viewer.filenameHUD.convert(viewer.filenameHUD.bounds, to: viewer.view)
                check(abs(counter.midY - filename.midY) <= 1 && viewer.position.alignment == .center,
                      "photo counter aligns with the filename at \(Int(size.width)) pt")
                let separated = viewer.view.userInterfaceLayoutDirection == .rightToLeft
                    ? toolsFrame.maxX < albumFrame.minX : albumFrame.maxX < toolsFrame.minX
                check(
                    !tools.sort.isHiddenOrHasHiddenAncestor
                        && tools.slideshow.isHiddenOrHasHiddenAncestor
                        && viewer.view.bounds.contains(toolsFrame) && separated,
                    "localized toolbar fits \(appearance.rawValue) at \(Int(size.width))")
            }
        }
        finish()
        canvas.zoom(toFitMultiple: 2)
        let beforeFullScreen = window.frame
        let beforeZoom = canvas.viewState
        press(.peek)
        press(.next)
        finish()
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        check(
            !canvas.isPeeking && !strip.isHidden && source.mainRequest?.asset == "0",
            "fullscreen entry restores original selection before the animation")
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        finish()
        check(
            window.frame == beforeFullScreen && abs(canvas.viewState.zoom - beforeZoom.zoom) < 0.01,
            "fullscreen exit restores normal frame and zoom")
        press(.peek)
        press(.next)
        finish()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        canvas.endPeek()
        source.loads.last?.finish([album], FakeAssets(count: 3, size: .init(width: 1600, height: 2400)))
        finish()
        check(
            source.mainRequest?.asset == "0" && abs(canvas.viewState.zoom - beforeZoom.zoom) < 0.01,
            "peek exit during access revalidation restores the original asset and zoom")
        finish()
        press(.peek)
        press(.next)
        finish()
        source.changed?()
        canvas.endPeek()
        source.loads.last?.finish([album], FakeAssets(count: 3, size: .init(width: 1600, height: 2400)))
        finish()
        check(source.mainRequest?.asset == "0" && abs(canvas.viewState.zoom - beforeZoom.zoom) < 0.01,
              "peek exit during an observed change restores the original asset and zoom")
        if CommandLine.arguments.contains("--native-fullscreen") {
            window.alphaValue = 0
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.orderFront(nil)
            let normalFrame = window.frame
            press(.peek)
            var entered = false
            var exited = false
            let center = NotificationCenter.default
            let entry = center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) {
                _ in entered = true
            }
            let exit = center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in
                exited = true
            }
            func wait(for condition: () -> Bool) {
                let deadline = Date(timeIntervalSinceNow: 6)
                while !condition() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
            }
            window.toggleFullScreen(nil)
            wait { entered }
            check(
                entered && !canvas.isPeeking && window.styleMask.contains(.fullScreen), "native fullscreen ends temporary peek")
            if window.styleMask.contains(.fullScreen) {
                viewer.view.layoutSubtreeIfNeeded()
                check(canvas.convert(canvas.bounds, to: viewer.view).maxY == viewer.view.bounds.maxY,
                      "the photo reaches the top of the fullscreen viewer")
                window.toggleFullScreen(nil)
                wait { exited }
            }
            check(exited && window.frame == normalFrame, "native fullscreen exit restores the exact frame")
            entered = false
            exited = false
            _ = send(#selector(viewer.toggleSlideshow(_:)))
            wait { entered }
            check(entered && window.styleMask.contains(.fullScreen), "starting slideshow enters native fullscreen")
            _ = send(#selector(viewer.toggleSlideshow(_:)))
            wait { exited }
            check(exited && window.frame == normalFrame, "stopping slideshow leaves its fullscreen space")
            entered = false
            exited = false
            _ = send(#selector(viewer.toggleSlideshow(_:)))
            _ = send(#selector(viewer.toggleSlideshow(_:)))
            wait { exited }
            check(entered && exited && window.frame == normalFrame,
                  "stop during fullscreen entry restores the window (entered=\(entered), exited=\(exited), frame=\(window.frame), original=\(normalFrame))")
            entered = false
            exited = false
            _ = send(#selector(viewer.toggleSlideshow(_:)))
            wait { entered }
            // Exercise the delegate recovery path while the real window is still fullscreen.
            center.post(name: NSWindow.willExitFullScreenNotification, object: window)
            host.windowDidFailToExitFullScreen(window)
            wait { exited }
            check(exited && window.frame == normalFrame, "a rejected system exit retries slideshow-owned fullscreen")
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil); wait { exited } }
            center.removeObserver(entry)
            center.removeObserver(exit)
            canvas.endPeek()
            window.orderOut(nil)
        }
        let zoom = #selector(viewer.toggleLibraryPagingZoom(_:))
        check(send(zoom), "View menu exposes paging zoom preference")
        finish()
        canvas.zoom(toFitMultiple: 2)
        let state = canvas.viewState
        press(.next)
        finish()
        check(!state.fit && abs(canvas.viewState.zoom - state.zoom) < 0.01, "paging retains zoom when enabled")
        _ = send(zoom)
        press(.next)
        finish()
        check(canvas.isFit, "paging fits when retention is disabled")
        preferences.set(1, forKey: "slideshowInterval")
        let slideAction = #selector(ViewerViewController.toggleSlideshow(_:))
        func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.18)) }
        press(.slideshow)
        tick()
        check(source.mainRequest?.asset == "0", "slideshow timer wraps at the end")
        source.mainRequest?.finish(.cloud)
        let cloud = source.mainRequest
        tick()
        check(cloud?.network == true && source.mainRequest?.token == cloud?.token, "cloud preparation holds the timer")
        canvas.onSingleClick?()
        cloud?.finish(.failure)
        tick()
        check(source.mainRequest?.token == cloud?.token, "pause holds a failed slide")
        canvas.onSingleClick?()
        tick()
        check(source.mainRequest?.asset == "1", "resuming skips the failed download")
        source.mainRequest?.finish(.cloud)
        let exiting = source.mainRequest
        _ = send(slideAction)
        exiting?.finish(.image(pixel, final: true))
        tick()
        check(
            exiting.map { source.cancelled.contains($0.token) } == true && !canvas.debugHasImage
                && source.mainRequest?.asset == "1", "exit cancels preparation and rejects late delivery")
        press(.next)
        let local = source.mainRequest
        press(.slideshow)
        _ = send(slideAction)
        local?.finish(.cloud)
        check(
            local.map { source.cancelled.contains($0.token) } == true && source.mainRequest?.network == false,
            "exit during the local lookup prevents a late cloud download")
        press(.slideshow)
        source.mainRequest?.finish(.cloud)
        func cancelButton(in view: NSView) -> NSButton? {
            if view.isHidden { return nil }
            if let button = view as? NSButton, button.title == L10n.t("alert.cancel", "取消") { return button }
            return view.subviews.lazy.compactMap { cancelButton(in: $0) }.first
        }
        if let cancel = cancelButton(in: viewer.view) { _ = cancel.sendAction(cancel.action, to: cancel.target) }
        let item = NSMenuItem(title: "", action: slideAction, keyEquivalent: "")
        check(
            viewer.validateMenuItem(item) && item.title == L10n.t("menu.slideshow", "幻灯片放映"),
            "cancelling the cloud download exits playback")
        viewer.goFirst(nil)
        finish()
        _ = send(zoom)
        canvas.zoom(toFitMultiple: 2)
        press(.next)
        albums.selectItem(at: 1)
        _ = albums.sendAction(albums.action, to: albums.target)
        source.loads.last?.finish([album], assets)
        finish()
        check(canvas.isFit, "a pending page zoom cannot cross album boundaries")
        press(.slideshow)
        press(.next)
        for _ in 0..<assets.count {
            source.mainRequest?.finish(.failure)
            tick()
        }
        check(viewer.validateMenuItem(item) && item.title == L10n.t("menu.slideshow", "幻灯片放映"),
              "a full pass of failed images stops playback")
        let reopened = FakeLibrary()
        let second = SystemPhotoLibraryViewController(source: reopened, preferences: preferences)
        _ = second.view
        check(reopened.loads.first?.album == album.id, "reopening restores the last album ID")
        reopened.loads.last?.finish([album], FakeAssets(count: 2, offset: 10))
        check(reopened.mainRequest?.asset == "10", "accessible recent album uses its own asset snapshot")
        reopened.changed?()
        let requestsBeforeRemoval = reopened.requests.count
        reopened.loads.last?.finish([], assets)
        check(
            reopened.loads.count == 3 && reopened.loads.last?.album == nil && reopened.requests.count == requestsBeforeRemoval,
            "unavailable recent album falls back before displaying assets")
        second.stop()
        let denied = FakeLibrary()
        denied.permission = .denied
        let refused = SystemPhotoLibraryViewController(source: denied, preferences: preferences)
        _ = refused.view
        check(denied.loads.isEmpty && denied.requests.isEmpty, "denied access never loads the remembered scope")
        if let language = UserDefaults.standard.string(forKey: "appLanguage") {
            check(
                AppLanguage.identifier == language && AppLanguage.available.contains(language),
                "requested localization loaded from the bundle")
        }
        NSLog(
            "LIBRARYPREVIEWTEST summary checks=%d failures=%d language=%@", checks, failures, AppLanguage.identifier ?? "system"
        )
        return failures
    }
}
#endif
