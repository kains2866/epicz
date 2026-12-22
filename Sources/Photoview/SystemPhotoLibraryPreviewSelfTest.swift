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
        let defaults = UserDefaults.standard
        let savedToolbar = ["toolbarMode", "toolbarHidden"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedToolbar { defaults.set(value, forKey: key) } }
        ViewerViewController.toolbarMode = .edges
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
        do {
            let original = SystemPhotoLibraryViewController(source: FakeLibrary(), preferences: preferences)
            let host = NSWindow(contentViewController: original)
            defer { original.stop(); host.orderOut(nil) }
            let transition = LibraryPresentationWindow(host)
            transition.viewer = original
            let frame = host.frame.offsetBy(dx: 18, dy: 12)
            let center = NotificationCenter.default
            center.post(name: NSWindow.willEnterFullScreenNotification, object: host)
            transition.restore(frame)
            transition.failedToEnter()
            check(host.frame == frame, "failed entry restores the original viewer once")
            center.post(name: NSWindow.willEnterFullScreenNotification, object: host)
            transition.restore(frame)
            let folder = NSViewController()
            folder.view = NSView(frame: host.contentView!.bounds)
            host.contentViewController = folder
            host.setFrame(frame.offsetBy(dx: -20, dy: -14), display: false)
            let replacement = host.frame
            center.post(name: NSWindow.didExitFullScreenNotification, object: host)
            transition.failedToEnter()
            check(host.frame == replacement, "late fullscreen notifications preserve replacement content geometry")
        }
        let source = FakeLibrary()
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        let host = ViewerWindowController()
        guard let window = host.window, let folder = host.contentViewController as? ViewerViewController else { return 1 }
        let pauseText = L10n.t("msg.slidePaused", "已暂停 · 点一下继续")
        folder.flash(pauseText)
        let folderHint = folder.view.subviews.compactMap { $0 as? ViewerMessageHUD }.first
        check(folderHint?.message.stringValue == pauseText && folderHint?.isHidden == false,
              "folder messages still appear in the shared HUD")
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
        func cancelButton(in view: NSView) -> NSButton? {
            if view.isHidden { return nil }
            if let button = view as? NSButton, button.title == L10n.t("alert.cancel", "取消") { return button }
            return view.subviews.lazy.compactMap { cancelButton(in: $0) }.first
        }
        do {
            let folder = ViewerViewController()
            _ = folder.view
            folder.diagnostics.scheduleSlideshowTimer()
            defer { folder.stopSlideshow() }
            for (code, repeated, paused) in [(36, false, true), (36, true, true), (76, false, false),
                                             (49, false, true), (49, true, true), (49, false, false)] {
                let text = code == 49 ? " " : "\r"
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: repeated, keyCode: UInt16(code))!
                folder.imageView.keyDown(with: key)
                check(folder.diagnostics.slideshowPaused == paused, "folder slideshow handles Return and Space once per press")
            }
            let original = Shortcuts.combo(for: .slideshow)
            defer { Shortcuts.set(original, for: .slideshow) }
            let custom = KeyCombo(keyCode: 38, mods: .command, chars: "j")
            Shortcuts.set(custom, for: .slideshow)
            check(SlideshowHint.started(3).text.contains(custom.display), "slideshow hint uses the current shortcut")
        }
        // Hold a key across multiple events without touching files or the real library.
        do {
            let probe = ZoomableImageView()
            var commands: [ShortcutAction] = []
            probe.onCommand = { commands.append($0) }
            probe.onToggleFilmstrip = { commands.append(.filmstrip) }
            probe.onSlideshow = { commands.append(.slideshow) }
            probe.onTrash = { commands.append(.trash) }
            probe.onNavigate = { _ in commands.append(.next) }
            for action: ShortcutAction in [.mark, .rate1, .filmstrip, .slideshow, .trash, .next] {
                guard let combo = Shortcuts.combo(for: action) else { check(false, "missing binding for \(action)"); continue }
                commands.removeAll()
                for repeated in [false, true, true] {
                    if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers,
                        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: combo.chars,
                        charactersIgnoringModifiers: combo.chars, isARepeat: repeated, keyCode: combo.keyCode) {
                        probe.keyDown(with: key)
                    }
                }
                check(commands == Array(repeating: action, count: action == .next ? 3 : 1), "held shortcut dispatch for \(action)")
            }
        }
        // A busy PhotoKit request can leave wheel events queued after the user has stopped.
        do {
            let keys = ["wheelNavInverted", "mouseWheelZooms", "wheelNavigates", "hWheelNavigates"]
            let values = keys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(keys, values) { defaults.set(value, forKey: key) } }
            ZoomableImageView.wheelNavInverted = false
            ZoomableImageView.mouseWheelZooms = false
            ZoomableImageView.wheelNavigates = true
            ZoomableImageView.hWheelNavigates = true
            // The event and its dispatch time share a synthetic clock. Only age
            // introduces queueing, even if AppKit stalls between two events.
            let savedUptime = canvas.debugWheelUptime
            defer { canvas.debugWheelUptime = savedUptime }
            func scroll(_ dy: Int32, x: Int32 = 0, age: Double = 0, phase: Int64 = 0, momentum: Int64 = 0,
                        at time: TimeInterval) {
                let precise = phase != 0
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                                       wheelCount: 2, wheel1: dy, wheel2: x, wheel3: 0) else {
                    check(false, "cannot create wheel event"); return
                }
                cg.flags = []
                cg.timestamp = UInt64((time - age) * 1e9)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
                guard let event = NSEvent(cgEvent: cg) else { check(false, "cannot bridge wheel event"); return }
                canvas.debugWheelUptime = time
                canvas.scrollWheel(with: event)
            }
            finish()
            let original = source.mainRequest?.token
            scroll(-1, age: 0.65, at: 1)
            scroll(0, x: -1, age: 0.16, at: 1.1)
            check(source.mainRequest?.token == original, "queued vertical and horizontal events cannot start new photo requests")
            viewer.goFirst(nil)
            finish()
            scroll(-1, age: 0.14, at: 1.4)
            check(viewer.displayedAsset?.id == "1", "a fresh wheel step pages immediately")
            scroll(1, age: 0.14, at: 1.41)
            check(viewer.displayedAsset?.id == "0", "reversing the wheel takes priority over the same-direction throttle")
            viewer.goFirst(nil)
            finish()
            scroll(0, x: -1, momentum: 2, at: 1.5)
            check(viewer.displayedAsset?.id == "0", "horizontal mouse momentum cannot page")
            viewer.goFirst(nil)
            finish()
            let start: TimeInterval = 2
            scroll(-1, at: start)
            check(viewer.displayedAsset?.id == "1", "the wheel pages before the trackpad takes over")
            scroll(1, phase: 1, at: start + 0.01)
            scroll(50, phase: 2, at: start + 0.02)
            scroll(0, phase: 4, at: start + 0.03)
            check(viewer.displayedAsset?.id == "0", "a fresh trackpad gesture takes over from the wheel")
            scroll(-1, at: start + 0.08)
            check(viewer.displayedAsset?.id == "0", "the interrupted wheel stream cannot reclaim control")
            scroll(-1, at: start + 0.33)
            check(viewer.displayedAsset?.id == "1", "the wheel works again after a pause")
            viewer.goFirst(nil)
        }
        // PhotoKit can complete later with a draft, a cloud result, or a failure.
        do {
            let fadeKey = "fadeTransition"
            var clock = 0.0
            defer { viewer.pagingCadence = PagingCadence() }
            var cadence = PagingCadence(now: { clock })
            let intervals = [0.0, 0.50, 0.70, 0.90, 0.95, 1.00, 2.00].map { time in
                clock = time
                return Int(cadence.duration() * 1000)
            }
            check(intervals == [250, 250, 250, 120, 120, 0, 250], "paging cadence uses two consecutive intervals")
            folder.pagingCadence = PagingCadence(now: { clock })
            _ = folder.pagingCadence.duration()
            clock += 0.04
            _ = folder.pagingCadence.duration()
            clock += 0.04
            viewer.pagingCadence = PagingCadence(now: { clock })
            check(folder.pagingCadence.duration() == 0 && viewer.pagingCadence.duration() == 0.25,
                  "folder and library controllers keep independent cadence on the same clock")
            folder.pagingCadence = PagingCadence()
            viewer.pagingCadence = PagingCadence(now: { clock += 1; return clock })
            let savedFade = UserDefaults.standard.object(forKey: fadeKey)
            defer { UserDefaults.standard.set(savedFade, forKey: fadeKey) }
            guard let draft = CGContext(data: nil, width: 6, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage() else { return 1 }
            ZoomableImageView.fadeTransition = true
            do {
                let saved = defaults.object(forKey: "backdropStyle")
                defer { defaults.set(saved, forKey: "backdropStyle") }
                let probe = ZoomableImageView()
                probe.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
                for style in [ZoomableImageView.BackdropStyle.black, .glass, .photo] {
                    ZoomableImageView.backdropStyle = style
                    probe.set(image: pixel, logicalSize: CGSize(width: 8, height: 12), resetToFit: true, isNew: false)
                    guard let frame = probe.fadeFrame() else { return 1 }
                    probe.set(image: nil, resetToFit: true, isNew: false)
                    probe.holdPage(frame)
                    probe.set(image: draft, resetToFit: true, isNew: true, fadeFrom: frame)
                    check(probe.debugContentsAnimating == (style == .glass),
                          "only a transparent held page needs to fade in the uncovered landscape edges (\(style))")
                    probe.endFade()
                }
                guard let alpha = CGContext(data: nil, width: 4, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage(),
                      let blurred = ZoomableImageView.makeBackdrop(alpha) else { return 1 }
                probe.allowsBackdrop = true
                probe.backdropOverride = blurred
                probe.set(image: alpha, resetToFit: true, isNew: false)
                guard let frame = probe.fadeFrame() else { return 1 }
                probe.set(image: nil, resetToFit: true, isNew: false)
                probe.holdPage(frame)
                probe.set(image: pixel, resetToFit: true, isNew: true, fadeFrom: frame)
                check(probe.debugContentsAnimating, "transparent blurred backdrops do not expose the incoming edges")
                probe.endFade()
                guard let opaqueCtx = CGContext(data: nil, width: 4, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
                opaqueCtx.setFillColor(CGColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1))
                opaqueCtx.fill(CGRect(x: 0, y: 0, width: 4, height: 6))
                guard let opaqueAlpha = opaqueCtx.makeImage(),
                      let opaqueBlurred = ZoomableImageView.makeBackdrop(opaqueAlpha) else { return 1 }
                probe.backdropOverride = opaqueBlurred
                probe.set(image: opaqueAlpha, resetToFit: true, isNew: false)
                guard let opaqueFrame = probe.fadeFrame() else { return 1 }
                probe.set(image: nil, resetToFit: true, isNew: false)
                probe.holdPage(opaqueFrame)
                probe.set(image: pixel, resetToFit: true, isNew: true, fadeFrom: opaqueFrame)
                check(!probe.debugContentsAnimating,
                      "an opaque premultiplied backdrop keeps the incoming photo opaque during the fade")
                probe.endFade()
            }
            window.orderFront(nil)
            finish()
            canvas.zoom(toFitMultiple: 2)
            let outgoingFrame = canvas.imageFrame
            var firstFrames: [Bool] = []
            canvas.debugOnSet = { image, isNew in
                if image != nil { firstFrames.append(isNew) }
            }
            let loading = L10n.t("photoLibrary.loading", "正在载入…")
            var validateOutgoing: ((Bool) -> Void)?
            source.galleryValidator = { _, completion in validateOutgoing = completion; return nil }
            press(.next)
            source.galleryValidator = nil
            check(validateOutgoing != nil && !visibleHint(loading, in: viewer.view),
                  "paging hides the loading notice while PhotoKit validates the outgoing frame")
            validateOutgoing?(true)
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.045))
            check(!visibleHint(loading, in: viewer.view), "the held photo stays free of loading text")
            check(source.mainRequest?.asset == "1" && viewer.status == .loading && canvas.currentImage == nil
                && canvas.pixelSize == .zero && canvas.debugGhostFrame == outgoingFrame && canvas.debugFadeDuration == 0,
                "pending local paging retains the visible frame without exposing old pixels as the target")
            source.mainRequest?.finish(.image(draft, final: false))
            let firstDuration = canvas.debugFadeDuration
            check(canvas.unrotatedImage === draft && canvas.isShowingDraft && firstDuration == 0.25
                && canvas.debugGhostFrame == outgoingFrame && canvas.imageFrame != outgoingFrame
                && canvas.debugImagePresentationOpacity == 1,
                "the first target draft crossfades using the outgoing photo's original frame")
            finish()
            canvas.debugOnSet = nil
            check(canvas.unrotatedImage === pixel && !canvas.isShowingDraft && viewer.status == .ready
                && firstFrames == [true, false] && canvas.debugFadeDuration == firstDuration
                && canvas.debugGhostFrame == outgoingFrame,
                "the final target rendition replaces the draft without restarting the fade")
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.11))
            let oldAlpha = canvas.debugGhostPresentation
            let newAlpha = canvas.debugImagePresentationOpacity
            NSLog("LIBRARYPREVIEWTEST transition old=%.3f new=%.3f", oldAlpha, newAlpha)
            check(oldAlpha > 0 && oldAlpha < 1 && newAlpha == 1,
                  "the old page fades over a fully opaque target without a dark midpoint")
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            check(canvas.debugGhostFrame == nil && canvas.unrotatedImage === pixel, "the outgoing layer is released after the fade")

            press(.next)
            let superseded = source.mainRequest
            let lastDisplayed = canvas.debugGhostFrame
            viewer.goFirst(nil)
            superseded?.finish(.image(draft, final: true))
            check(superseded.map { source.cancelled.contains($0.token) } == true && canvas.currentImage == nil
                && lastDisplayed != nil && canvas.debugGhostFrame == lastDisplayed, "rapid paging holds the last displayed photo and ignores late pixels")
            finish()
            check(canvas.debugGhostFrame == lastDisplayed && canvas.debugFadeDuration == 0.25,
                  "rapid paging fades from the last displayed photo, never the skipped one")
            if let trace = viewer.pagingTrace {
                let events = trace.eventsByNavigation.suffix(3)
                let lifecycle: [PagingTrace.Event] = [.input, .selected, .firstPixel, .draft, .final, .cancel, .discard]
                check(events.map { $0.filter(lifecycle.contains) } == [
                    [.input, .selected, .firstPixel, .draft, .final],
                    [.input, .selected, .cancel, .discard],
                    [.input, .selected, .firstPixel, .final]
                ],
                      "each displayed page has one first pixel and skipped pages own their cancellations and late results")
            }

            var validations: [(String, (Bool) -> Void)] = []
            source.galleryValidator = { asset, completion in
                validations.append((asset.id, completion))
                return nil
            }
            press(.next)
            let skipped = source.mainRequest
            press(.next)
            source.galleryValidator = nil
            check(validations.map(\.0) == ["0", "0"], "a second jump revalidates the last displayed frame")
            validations.first?.1(true)
            skipped?.finish(.image(draft, final: true))
            check(canvas.currentImage == nil && canvas.debugGhostFrame == nil && !visibleHint(loading, in: viewer.view),
                  "a skipped validation cannot authorize pixels or interrupt the next notice delay")
            validations.dropFirst().first?.1(true)
            check(canvas.debugGhostFrame != nil, "only the latest validation may restore the outgoing frame")
            finish()
            viewer.goFirst(nil)
            finish()

            press(.next)
            validations.removeAll()
            source.galleryValidator = { asset, completion in validations.append((asset.id, completion)); return nil }
            firstFrames.removeAll()
            canvas.debugOnSet = { image, isNew in if image != nil { firstFrames.append(isNew) } }
            source.mainRequest?.finish(.image(draft, final: false))
            finish()
            source.galleryValidator = nil
            validations.forEach { $0.1(true) }
            canvas.debugOnSet = nil
            check(firstFrames.filter { $0 }.count == 1 && canvas.unrotatedImage === pixel,
                  "overlapping outgoing checks never start two transitions for the same target")
            press(.next)
            validations.removeAll()
            source.galleryValidator = { asset, completion in validations.append((asset.id, completion)); return nil }
            source.mainRequest?.finish(.image(draft, final: false))
            finish()
            source.galleryValidator = nil
            validations.reversed().forEach { $0.1(true) }
            check(validations.count == 2 && canvas.unrotatedImage === pixel && viewer.status == .ready,
                  "a delayed draft recheck cannot replace the final image")
            viewer.goFirst(nil)
            finish()

            press(.next)
            let pendingFinal = source.mainRequest
            validations.removeAll()
            source.galleryValidator = { asset, completion in validations.append((asset.id, completion)); return nil }
            pendingFinal?.finish(.image(pixel, final: true))
            source.galleryValidator = nil
            viewer.revalidateSnapshot()
            validations.first?.1(true)
            check(canvas.currentImage == nil && canvas.debugGhostFrame == nil,
                  "a queued recheck never installs pixels during scope validation")
            source.loads.last?.finish([album], assets)
            check(source.mainRequest?.token != pendingFinal?.token && source.mainRequest?.asset == "1",
                  "an interrupted recheck reloads the same target after scope confirmation")
            finish()
            check(viewer.status == .ready && canvas.unrotatedImage === pixel, "the confirmed target cannot remain blank")
            viewer.goFirst(nil)
            let inFlight = source.mainRequest
            viewer.revalidateSnapshot()
            inFlight?.finish(.image(draft, final: true))
            check(canvas.currentImage == nil, "scope validation rejects a still in flight")
            source.loads.last?.finish([album], assets)
            finish()
            check(viewer.status == .ready && canvas.unrotatedImage === pixel, "a dropped still restarts after validation")
            viewer.requestImage(network: true)
            let authorized = source.mainRequest
            viewer.revalidateSnapshot()
            authorized?.finish(.image(draft, final: false))
            check(authorized.map { !source.cancelled.contains($0.token) } == true && canvas.unrotatedImage === pixel,
                  "a draft during scope validation cannot interrupt a user-authorized download")
            authorized?.finish(.image(draft, final: true))
            source.loads.last?.finish([album], assets)
            check(source.mainRequest?.network == true && source.mainRequest?.token != authorized?.token,
                  "a completed download rejected during validation retains its network intent for the same version")
            finish()
            viewer.requestImage(network: true)
            viewer.revalidateSnapshot()
            source.mainRequest?.finish(.image(draft, final: true))
            if let cancel = cancelButton(in: viewer.view) { _ = cancel.sendAction(cancel.action, to: cancel.target) }
            let requestsBeforeRestore = source.requests.filter(\.network).count
            source.loads.last?.finish([album], assets)
            check(viewer.status == .cloud && source.requests.filter(\.network).count == requestsBeforeRestore,
                  "cancel during scope validation prevents a user-authorized download from restarting")
            viewer.requestImage(network: false)
            finish()

            press(.next)
            source.mainRequest?.finish(.failure)
            check(viewer.status == .failure(network: false) && canvas.currentImage == nil && canvas.debugGhostFrame == nil,
                  "a failed page leaves the canvas empty")
            viewer.requestImage(network: false)
            finish()
            check(canvas.currentImage != nil && canvas.debugGhostFrame == nil, "retry cannot resurrect the previous page")

            press(.next)
            source.mainRequest?.finish(.image(draft, final: false))
            source.mainRequest?.finish(.cloud)
            let download = source.mainRequest
            download?.progress(0.42)
            check(download?.network == true && viewer.status == .downloading(42) && canvas.unrotatedImage === draft
                && canvas.debugGhostFrame == nil, "cloud fallback keeps the target draft and drops the outgoing photo")
            if let cancel = cancelButton(in: viewer.view) { _ = cancel.sendAction(cancel.action, to: cancel.target) }
            download?.finish(.image(pixel, final: true))
            check(download.map { source.cancelled.contains($0.token) } == true && viewer.status == .cloud
                && canvas.unrotatedImage === draft && canvas.debugGhostFrame == nil,
                "a cancelled download rejects the late final frame")

            viewer.goFirst(nil)
            viewer.revalidateSnapshot()
            source.loads.last?.finish([album], assets)
            finish()
            check(canvas.currentImage != nil && canvas.debugGhostFrame == nil,
                  "revalidating access discards the outgoing frame even when the target stays selected")

            press(.next)
            check(source.mainRequest?.asset == "1" && viewer.status == .loading,
                  "the second photo is already requested when the first loses access")
            let loadCount = source.loads.count
            // Model a narrowed accessible set before the observer delivers its change.
            source.staleAssetIDs.insert("0")
            source.mainRequest?.finish(.image(draft, final: false))
            check(canvas.unrotatedImage === draft && canvas.isShowingDraft && canvas.debugGhostFrame == nil,
                  "an inaccessible outgoing photo cannot fade over the next draft before a change notification")
            finish()
            check(canvas.unrotatedImage === pixel && viewer.status == .ready && canvas.debugGhostFrame == nil
                  && source.loads.count == loadCount,
                  "the accessible target finishes without a fade or a scope reload")
            source.staleAssetIDs.remove("0")
            viewer.goFirst(nil)
            finish()

            ZoomableImageView.fadeTransition = false
            press(.next)
            check(canvas.debugGhostFrame != nil && canvas.currentImage == nil, "direct switching also avoids an empty frame")
            RunLoop.main.run(until: Date().addingTimeInterval(0.36))
            check(visibleHint(loading, in: viewer.view), "a slow page still shows loading feedback")
            var directRechecks = 0
            source.galleryValidator = { _, _ in directRechecks += 1; return nil }
            source.mainRequest?.finish(.image(draft, final: false))
            source.galleryValidator = nil
            check(!visibleHint(loading, in: viewer.view) && canvas.unrotatedImage === draft
                && canvas.debugGhostFrame == nil && directRechecks == 0,
                  "the first preview clears slow loading feedback and skips outgoing rechecks when fades are off")
            finish()
            check(canvas.debugFadeDuration == 0 && canvas.debugGhostFrame == nil,
                  "disabling the shared setting skips the transition")
            validateOutgoing = nil
            source.galleryValidator = { _, completion in validateOutgoing = completion; return nil }
            viewer.goFirst(nil)
            source.galleryValidator = nil
            RunLoop.main.run(until: Date().addingTimeInterval(0.36))
            check(visibleHint(loading, in: viewer.view), "slow validation cannot suppress loading indefinitely")
            source.mainRequest?.finish(.image(draft, final: false))
            validateOutgoing?(true)
            check(!visibleHint(loading, in: viewer.view) && canvas.debugGhostFrame == nil,
                  "a preview arriving before validation clears the notice and prevents a late overlay")
            finish()
            ZoomableImageView.fadeTransition = true
            viewer.pagingCadence = PagingCadence(now: { clock })
            clock += 1
            for (target, gap, expected) in [(1, 0.2, 0.25), (2, 0.2, 0.25), (1, 0.2, 0.12), (2, 0.05, 0.12), (1, 0.05, 0.0)] {
                clock += gap
                viewer.select(target)
                viewer.select(target)
                var rechecks = 0
                if expected == 0 {
                    source.galleryValidator = { _, _ in rechecks += 1; return nil }
                }
                finish()
                source.galleryValidator = nil
                check(canvas.debugFadeDuration == expected && (expected != 0 || (canvas.debugGhostFrame == nil && rechecks == 0)),
                      "manual selection ignores duplicate clicks, skips zero-fade rechecks, and adapts to the last two intervals (\(expected))")
            }
            // Live Photo still browsing keeps the manual cadence instead of resetting to 250 ms.
            let mixedAssets = FakeAssets(count: 3, liveIDs: ["1"])
            viewer.goFirst(nil)
            finish()
            viewer.revalidateSnapshot()
            source.loads.last?.finish([album], mixedAssets)
            finish()
            viewer.pagingCadence = PagingCadence(now: { clock })
            clock += 1
            for (target, gap, expected) in [(1, 0.2, 0.25), (2, 0.2, 0.25), (1, 0.2, 0.12), (2, 0.05, 0.12), (1, 0.05, 0.0)] {
                clock += gap
                viewer.select(target)
                finish()
                check(canvas.debugFadeDuration == expected,
                      "browsing Live Photo stills adapts fade cadence without resetting (\(expected))")
            }
            viewer.revalidateSnapshot()
            source.loads.last?.finish([album], assets)
            finish()
            viewer.goFirst(nil)
        }
        finish()
        let frame = window.frame
        let minimum = window.minSize
        press(.peek)
        let landscapeMinimum = window.contentRect(forFrameRect: NSRect(origin: .zero, size: window.minSize))
        check(abs(landscapeMinimum.width - 360) < 1 && abs(landscapeMinimum.height - 240) < 1,
              "landscape Peek uses the photo aspect for its minimum")
        check(
            canvas.isPeeking && window.frame != frame && strip.isHidden && albums.isHiddenOrHasHiddenAncestor,
            "Space fits the window and hides browser controls")
        let toolbarAction = #selector(ViewerViewController.toggleToolbar(_:))
        check(send(toolbarAction) && ViewerViewController.toolbarMode == .never && canvas.isPeeking && albums.isHiddenOrHasHiddenAncestor,
              "the View menu changes the shared setting while preview keeps its controls hidden")
        _ = send(toolbarAction)
        check(
            abs(canvas.bounds.width / canvas.bounds.height - 1.5) < 0.01, "landscape peek canvas matches the photo aspect ratio"
        )
        press(.next)
        source.changed?()
        source.loads.last?.finish([album], FakeAssets(count: 3, size: .init(width: 1600, height: 2400)))
        finish()
        let portraitMinimum = window.contentRect(forFrameRect: NSRect(origin: .zero, size: window.minSize))
        check(abs(portraitMinimum.width - 240) < 1 && abs(portraitMinimum.height - 360) < 1,
              "portrait Peek updates the minimum as well as the frame")
        check(
            canvas.isPeeking && abs(canvas.bounds.width / canvas.bounds.height - 2.0 / 3) < 0.01,
            "paging to portrait reshapes the actual canvas")
        press(.peek, type: .keyUp, time: 1)
        check(
            !canvas.isPeeking && window.frame == frame && window.minSize == minimum && !strip.isHidden
                && source.mainRequest?.asset == "0", "leaving peek restores the window, controls and original asset")
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        check(send(toolbarAction) && ViewerViewController.toolbarMode == .never &&
              viewer.tools.sort.isHiddenOrHasHiddenAncestor && !albums.isHiddenOrHasHiddenAncestor,
              "the View menu hides the shared toolbar buttons while the album picker stays visible")
        _ = send(toolbarAction)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for size in [NSSize(width: 640, height: 420), NSSize(width: 1000, height: 700)] {
                window.setContentSize(size)
                SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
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
                viewer.toggleSlideshow(nil)
                viewer.stopSlideshow()
                check(window.styleMask.contains(.fullScreen) && !viewer.titleBar.isHidden && !strip.isHidden,
                      "stopping playback restores browsing inside an existing full-screen space")
                let savedEscCloses = ViewerViewController.escCloses
                ViewerViewController.escCloses = false
                canvas.zoom(toFitMultiple: 2)
                canvas.onEscape?()
                ViewerViewController.escCloses = savedEscCloses
                wait { exited }
            }
            check(exited && window.frame == normalFrame,
                  "Escape leaves native fullscreen and restores the exact frame with Esc to close off")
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
        viewer.toggleToolbar(nil)
        viewer.toggleFilmstrip(nil)
        viewer.toggleSlideshow(nil)
        host.windowDidFailToEnterFullScreen(window)
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        check(!viewer.slideshow.active && ViewerViewController.toolbarMode == .never && strip.isHidden &&
              viewer.tools.sort.isHiddenOrHasHiddenAncestor && !albums.isHiddenOrHasHiddenAncestor,
              "failed full-screen entry preserves the shared toolbar setting and the hidden filmstrip")
        viewer.stopSlideshow()
        viewer.toggleToolbar(nil)
        viewer.toggleFilmstrip(nil)
        preferences.set(1, forKey: "slideshowInterval")
        let slideAction = #selector(ViewerViewController.toggleSlideshow(_:))
        func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.18)) }
        func visibleHint(_ text: String, in root: NSView) -> Bool {
            guard !root.isHiddenOrHasHiddenAncestor else { return false }
            if let label = root as? NSTextField, label.stringValue == text { return true }
            return root.subviews.contains { visibleHint(text, in: $0) }
        }
        press(.slideshow)
        viewer.view.layoutSubtreeIfNeeded()
        check(albums.isHiddenOrHasHiddenAncestor && strip.isHidden && canvas.frame.size == viewer.view.bounds.size,
              "slideshow opens with the entire canvas and browsing controls tucked away")
        check(visibleHint(SlideshowHint.started(1).text, in: viewer.view),
              "slideshow displays the interval and exit instructions")
        func movePointer(y: CGFloat) {
            let point = viewer.view.convert(NSPoint(x: viewer.view.bounds.midX, y: y), to: nil)
            if let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
                viewer.mouseMoved(with: event)
            }
        }
        movePointer(y: 5)
        let bar = find(ViewerActionBar.self, viewer.view)
        let stop = bar?.browseButtons.first { $0.action == slideAction }
        check(stop?.isHiddenOrHasHiddenAncestor == false && stop?.accessibilityLabel() == L10n.t("menu.slideshowStop", "停止幻灯片放映")
              && !strip.isHidden && canvas.frame.size == viewer.view.bounds.size,
              "the bottom edge reveals the shared stop control and floating filmstrip without resizing the photo")
        movePointer(y: viewer.view.bounds.midY)
        if let menu = canvas.menu {
            check(menu.items.contains { LibraryContextTarget.command(slideAction, in: $0) && viewer.validateMenuItem($0)
                && $0.title == L10n.t("menu.slideshowStop", "停止幻灯片放映") }, "the photo context menu offers Stop Slideshow")
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            tick()
            check(source.mainRequest?.asset == "2", "a photo stays selected while its context menu is tracking")
            check(bar?.isHidden == true && strip.isHidden, "moving away hides the playback controls")
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        }
        tick()
        check(source.mainRequest?.asset == "0", "slideshow timer wraps at the end")
        source.mainRequest?.finish(.cloud)
        let cloud = source.mainRequest
        tick()
        check(cloud?.network == true && source.mainRequest?.token == cloud?.token, "cloud preparation holds the timer")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
                if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
            }
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: NSEvent.doubleClickInterval + 0.1))
        check(visibleHint(pauseText, in: viewer.view), "single click displays the pause hint while loading")
        cloud?.finish(.failure)
        tick()
        check(source.mainRequest?.token == cloud?.token, "pause holds a failed slide")
        for (type, repeated, paused) in [(NSEvent.EventType.keyDown, false, false), (.keyDown, true, false),
                                         (.keyUp, false, false), (.keyDown, false, true), (.keyUp, false, true)] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                isARepeat: repeated, keyCode: 49) { window.sendEvent(event) }
            check(viewer.slideshow.paused == paused && viewer.peekKey == nil && !canvas.isPeeking,
                  "Space toggles only once without starting Peek")
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: SlideshowHint.paused.duration + 0.2))
        check(visibleHint(pauseText, in: viewer.view) && source.mainRequest?.token == cloud?.token,
              "the pause indicator and current slide persist beyond the hint duration")
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
            window.sendEvent(event)
        }
        check(visibleHint(L10n.t("msg.slideResumed", "继续播放"), in: viewer.view), "Return resumes playback and displays the resume hint")
        tick()
        check(source.mainRequest?.asset == "1", "resuming skips the failed download")
        source.mainRequest?.finish(.cloud)
        let exiting = source.mainRequest
        movePointer(y: 5)
        stop?.performClick(nil)
        check(visibleHint(L10n.t("msg.slideshowOff", "已停止幻灯片放映"), in: viewer.view) && !strip.isHidden && !viewer.titleBar.isHidden,
              "the revealed stop button restores the browser and displays the exit hint")
        exiting?.finish(.image(pixel, final: true))
        tick()
        check(
            exiting.map { source.cancelled.contains($0.token) } == true && !canvas.debugHasImage
                && source.mainRequest?.asset == "1", "exit cancels preparation and rejects late delivery")
        press(.next)
        let local = source.mainRequest
        press(.slideshow)
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
            window.sendEvent(escape)
        }
        check(!viewer.slideshow.active && !viewer.titleBar.isHidden, "Escape ends playback and restores the title bar")
        local?.finish(.cloud)
        check(
            local.map { source.cancelled.contains($0.token) } == true && source.mainRequest?.network == false,
            "exit during the local lookup prevents a late cloud download")
        press(.slideshow)
        source.mainRequest?.finish(.cloud)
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
