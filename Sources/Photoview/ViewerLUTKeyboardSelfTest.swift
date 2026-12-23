#if DEBUG
import AppKit
import ImageIO

@MainActor
enum ViewerLUTKeyboardSelfTest {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run(in directory: URL) async -> Int32 {
        let checks: [(String, () async throws -> Void)] = [
            ("shortcut recorder", { try await recorder() }),
            ("LUT editor Escape", { try await panelEscape(in: directory) }),
            ("folder", { try await folder(in: directory) }),
            ("Photos", { try await photos(in: directory) }),
        ]
        var failures: Int32 = 0
        for (name, check) in checks {
            do {
                try await check()
                NSLog("LUTKEYBOARD ok %@", name)
            } catch {
                failures += 1
                NSLog("LUTKEYBOARD FAIL %@: %@", name, String(describing: error))
            }
        }
        NSLog("LUTKEYBOARD summary %d viewers, %d failures", checks.count, failures)
        return failures == 0 ? 0 : 1
    }

    private static func recorder() async throws {
        let previous = Shortcuts.combo(for: .toggleApp), press = HotKey.onPress
        let window = NSPanel(contentRect: .init(x: 0, y: 0, width: 220, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        var registrations: [UInt16] = [], fired = 0
        HotKey.simulateRegistration = { registrations.append($0.keyCode); return true }
        HotKey.onPress = { fired += 1 }
        defer {
            window.close()
            HotKey.simulateRegistration = nil
            Shortcuts.set(previous, for: .toggleApp)
            HotKey.onPress = press
        }
        let binding = KeyCombo(keyCode: 44, mods: [.control, .option, .shift, .command], chars: "/")
        Shortcuts.set(binding, for: .toggleApp)
        try expect(HotKey.isRegistered, "isolated combination not registered")
        let recorder = ShortcutRecorder(action: .toggleApp)
        window.contentView?.addSubview(recorder)
        window.makeKeyAndOrderFront(nil)
        HotKey.enqueue(HotKey.generation)
        recorder.performClick(nil)
        try expect(recorder.isRecording && !HotKey.isRegistered, "recording kept the global registration")
        await Task.yield()
        try expect(fired == 0, "stale Carbon callback reached the application")
        let next = KeyCombo(keyCode: 40, mods: [.control, .option], chars: "k")
        Shortcuts.transaction { Shortcuts.set(nil, for: .toggleApp); Shortcuts.set(next, for: .toggleApp) }
        window.makeFirstResponder(nil)
        try expect(!recorder.isRecording && HotKey.isRegistered && registrations == [44, 40], "focus loss did not restore the latest binding once")
        HotKey.enqueue(HotKey.generation)
        try await Task.sleep(nanoseconds: 30_000_000)
        try expect(fired == 1, "restored registration did not fire once")
        recorder.performClick(nil)
        let escape = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53), "missing escape")
        recorder.keyDown(with: escape)
        try expect(!recorder.isRecording && HotKey.isRegistered, "escape left the recorder active")
        recorder.performClick(nil)
        recorder.removeFromSuperview()
        try expect(!recorder.isRecording && HotKey.isRegistered, "pane replacement left the recorder active")
        window.contentView?.addSubview(recorder)
        recorder.performClick(nil)
        window.close()
        try expect(!recorder.isRecording && HotKey.isRegistered, "close did not restore registration")
        HotKey.simulateRegistration = { _ in false }
        HotKey.update()
        try expect(HotKey.registrationFailed && !HotKey.isRegistered, "registration failure not reported")
    }

    private static func panelEscape(in directory: URL) async throws {
        let store = EpiczLUTStore(rootDirectory: directory.appendingPathComponent("KeyLUTs"))
        let imported = try store.importCube(from: writeCube(in: directory, name: "Editor.cube"))
        let controller = ViewerWindowController()
        let host = try unwrap(controller.window, "missing Escape host")
        controller.showWindow(nil)
        let panel = EpiczLUTPanel(store: store)
        defer { panel.close(); host.close() }
        panel.show(attachedTo: host, sender: nil)
        let window = try unwrap(panel.window, "missing LUT window")
        let content = try unwrap(window.contentView, "missing editor content")
        func nameField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(nameField).first
        }
        let field = try unwrap(nameField(content), "missing preset name")
        panel.showSelection(.init(asset: imported.asset, lut: imported.lut, intensity: 0.5))
        try await wait("preset name not ready") { field.isEnabled }
        func escape(repeat repeated: Bool = false) throws {
            let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: repeated, keyCode: 53), "missing Escape event")
            window.sendEvent(event)
        }
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            window.makeFirstResponder(field)
            let editor = try unwrap(field.currentEditor() as? NSTextView, "missing field editor")
            editor.setMarkedText("未", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            try expect(editor.hasMarkedText(), "composition did not start")
            try escape()
            try expect(window.isVisible && field.isEnabled, "composition Escape closed the LUT window")
            editor.unmarkText()
            window.makeFirstResponder(field)
            field.currentEditor()?.string = "Draft"
            try escape()
            try expect(window.isVisible && field.currentEditor() == nil && field.isEnabled, "Escape did not end just the name edit")
            try escape(repeat: true)
            try expect(window.isVisible, "a repeating Escape closed the panel")
        }
        let child = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 160, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(child, completionHandler: nil)
        try escape()
        try expect(window.isVisible, "sheet Escape dismissed its parent")
        if child.sheetParent === window { window.endSheet(child) }
        try await wait("child sheet did not detach") { window.attachedSheet == nil }
        window.makeFirstResponder(nil)
        try escape()
        try expect(!window.isVisible && host.isVisible && field.isEnabled, "Escape did not close just the LUT panel")
    }

    private static func folder(in directory: URL) async throws {
        let root = directory.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let pixels = try image()
        for name in ["A.png", "B.png"] {
            let url = root.appendingPathComponent(name)
            let destination = try unwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil), "missing fixture encoder")
            CGImageDestinationAddImage(destination, pixels, nil)
            try expect(CGImageDestinationFinalize(destination), "could not write synthetic photo")
        }
        let cube = try writeCube(in: directory, name: "Folder.cube")
        // Border export resolves the inherited asset from the isolated app's managed store.
        let imported = try EpiczLUTStore.applicationSupport().importCube(from: cube)
        let controller = ViewerWindowController()
        let window = try unwrap(controller.window, "missing folder window")
        let viewer = try unwrap(controller.contentViewController as? ViewerViewController, "missing folder viewer")
        controller.showWindow(nil)
        defer { window.close() }
        viewer.open(url: root.appendingPathComponent("A.png"))
        let canvas = viewer.imageView
        try await wait("folder photo did not load") { canvas.unfilteredDisplayImage != nil && !canvas.isShowingDraft }
        try await verifyFolderExit(controller, viewer: viewer, window: window)
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            let old = Shortcuts.combo(for: .peek), begin = canvas.onPeekBegin
            defer { viewer.cleanup?.finish(nil); canvas.onPeekBegin = begin; Shortcuts.set(old, for: .peek) }
            let key = KeyCombo(keyCode: 41, mods: [.option, .command], chars: ";")
            Shortcuts.set(key, for: .peek)
            var calls = 0
            canvas.onPeekBegin = { calls += 1; return false }
            let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: key.modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: ";", charactersIgnoringModifiers: ";",
                isARepeat: false, keyCode: key.keyCode), "missing preview shortcut")
            _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            try expect(calls == 1, "custom preview shortcut did not reach browsing canvas")
            viewer.toggleCleanup(nil)
            try expect(viewer.cleanup?.window?.isVisible == true, "missing folder cleanup window")
            window.makeKeyAndOrderFront(nil)
            _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
            try expect(calls == 1, "preview shortcut reached hidden canvas during cleanup")
        }
        let strip = try unwrap(descendant(FilmstripView.self, in: viewer.view), "missing folder filmstrip")
        try await verify(window: window, canvas: canvas, strip: strip, toggleGrid: { viewer.toggleCompare(nil) }, grid: { viewer.compareView }) { intensity in
            let task = viewer.setViewerLUT(.init(asset: imported.asset, lut: imported.lut, intensity: intensity))
            if intensity == 0 {
                try expect(task == nil && viewer.activeExportLUT == nil && canvas.lutPreviewImage == nil, "dormant LUT remained active")
            } else {
                await (try unwrap(task, "folder did not start rendering the LUT")).value
            }
        }
        let rename = NSMenuItem(title: "", action: #selector(ViewerViewController.batchRename(_:)), keyEquivalent: "")
        try expect(!viewer.validateMenuItem(rename), "rename enabled during comparison")
        viewer.toggleCompare(nil)
        try await wait("folder did not return to browsing") { viewer.compareView == nil && canvas.canStraighten }
        viewer.addBorder(nil)
        try expect(viewer.border != nil, "border did not open")
        try expect(viewer.border?.lutToken != nil, "border copy did not inherit the active LUT")
        let save = try unwrap(NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first {
            $0.action == #selector(ViewerViewController.saveRotation(_:))
        }, "missing Save Changes menu command")
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            try expect(viewer.validateMenuItem(save) && NSApp.sendAction(save.action!, to: viewer, from: save), "border save disabled")
        }
        try expect(viewer.border == nil && viewer.isProcessing, "menu did not start a border save")
        try await wait("border write did not finish") { !viewer.isProcessing }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        try expect(files.contains { !["A.png", "B.png"].contains($0.lastPathComponent) && CGImageSourceCreateWithURL($0 as CFURL, nil) != nil }, "border copy missing")
        viewer.showStartPage()
        try expect(!viewer.validateMenuItem(rename), "rename enabled without a folder")
    }

    private static func verifyFolderExit(_ controller: ViewerWindowController, viewer: ViewerViewController,
                                         window: NSWindow) async throws {
        let target = Straighten.saveTarget, remind = Straighten.remindUnsaved
        defer { Straighten.saveTarget = target; Straighten.remindUnsaved = remind }
        Straighten.saveTarget = .ask
        Straighten.remindUnsaved = true
        let source = viewer.folder.current?.url
        viewer.imageView.rotate(clockwise: 1)
        try expect(viewer.protectsEditDraft, "rotation did not protect the folder")
        let blocker = AppDelegate.updateBlocker(in: NSApp)
        try expect(blocker?.resolve != nil, "update missed the pending folder rotation")
        var returnedToUpdate = false
        blocker?.resolve? { returnedToUpdate = true }
        let decision = try unwrap(window.attachedSheet, "update did not locate the folder draft")
        window.endSheet(decision, returnCode: .alertThirdButtonReturn)
        try await wait("update decision did not detach") { window.attachedSheet == nil }
        try expect(!returnedToUpdate && viewer.protectsEditDraft && viewer.folder.current?.url == source,
                   "staying in the editor advanced the update or changed the photo")
        Straighten.saveTarget = .copy
        Straighten.remindUnsaved = false
        viewer.isProcessing = true
        var retried = false
        viewer.requestQuit { retried = true }
        try expect(!retried && !controller.windowShouldClose(window), "busy folder skipped pending autosave")
        viewer.isProcessing = false
        Straighten.saveTarget = .ask
        Straighten.remindUnsaved = true
        viewer.closePhotosOrWindow(nil)
        let close = try unwrap(window.attachedSheet, "Command-W skipped unsaved changes")
        window.endSheet(close, returnCode: .alertThirdButtonReturn)
        try await wait("Command-W cancellation did not finish") { window.attachedSheet == nil }
        try expect(viewer.folder.current?.url == source && viewer.imageView.hasPendingRotation,
                   "cancelling Command-W lost the draft")
        try expect(!controller.windowShouldClose(window), "window close skipped unsaved changes")
        let prompt = try unwrap(window.attachedSheet, "missing window close decision")
        window.endSheet(prompt, returnCode: .alertThirdButtonReturn)
        try await wait("close cancellation did not finish") { window.attachedSheet == nil }
        var resumes = 0
        viewer.requestQuit { resumes += 1 }
        let quit = try unwrap(window.attachedSheet, "quit skipped unsaved changes")
        window.endSheet(quit, returnCode: .alertSecondButtonReturn)
        try await wait("explicit discard did not resume quit") { resumes == 1 }
        try expect(!viewer.protectsEditDraft && viewer.folder.current?.url == source, "discard changed the current photo")
    }

    private static func photos(in directory: URL) async throws {
        let file = try writeCube(in: directory, name: "Photos.cube")
        let store = try EpiczLUTStore.applicationSupport()
        let imported = try store.importCube(from: file)
        let preset = try store.savePreset(named: "Keyboard fixture", lut: imported.asset, intensity: 0.5)
        let source = FakeLibrary()
        let viewer = SystemPhotoLibraryViewController(source: source, details: SystemPhotoLibraryToolsSelfTest.Details())
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        try unwrap(source.loads.last, "missing Photos library request").finish([], FakeAssets(count: 2))
        try unwrap(source.mainRequest, "missing Photos image request").finish(.image(try image(), final: true))
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) { viewer.toggleLUTPanel(nil) }
        let panel = try unwrap(window.childWindows?.first { $0.windowController is EpiczLUTPanel }, "missing Photos LUT panel")
        let content = try unwrap(panel.contentView, "missing panel content")
        let popup = try unwrap(descendant(NSPopUpButton.self, in: content), "missing preset picker")
        let slider = try unwrap(descendant(NSSlider.self, in: content), "missing strength slider")
        try await wait("LUT preset did not load") { popup.itemTitles.contains(preset.name) }
        panel.close()
        let canvas = viewer.canvas
        try await verify(window: window, canvas: canvas, strip: viewer.strip, toggleGrid: { viewer.toggleCompare(nil) }, grid: { viewer.comparison?.grid }) { intensity in
            popup.selectItem(withTitle: preset.name)
            _ = popup.sendAction(popup.action, to: popup.target)
            try await wait("Photos LUT strength control did not become ready") { slider.isEnabled }
            slider.doubleValue = intensity
            _ = slider.sendAction(slider.action, to: slider.target)
            let original = try unwrap(canvas.unfilteredDisplayImage, "missing Photos source pixels")
            try await wait("Photos LUT did not render at strength \(intensity)") {
                guard let preview = canvas.lutPreviewImage else { return false }
                return (preview === original) == (intensity == 0)
            }
        }
    }

    private static func verifyHelp(window: NSWindow, canvas: ZoomableImageView) throws {
        let original = canvas.onToggleInfo, escape = canvas.onEscape
        var calls = 0, escapes = 0
        canvas.onToggleInfo = { calls += 1 }
        canvas.onEscape = { escapes += 1 }
        defer { canvas.onToggleInfo = original; canvas.onEscape = escape }
        let info = try unwrap(Shortcuts.combo(for: .info), "missing info shortcut")
        let host = try unwrap(window.contentView, "missing help host")
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            try expect(window.makeFirstResponder(canvas), "cannot focus viewer")
            for hover in [false, true] {
                let panel = try unwrap(ContextHelpPanel.present(.current(window.contentViewController), at: host, hover: hover), "missing help panel")
                defer { if panel.parent != nil { panel.close() } }
                try expect(!panel.canBecomeKey && window.firstResponder === canvas, "help took keyboard focus")
                let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: info.modifiers,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "i", charactersIgnoringModifiers: "i",
                    isARepeat: false, keyCode: info.keyCode), "missing info event")
                NSApp.sendEvent(event)
                try expect(panel.parent == nil && calls == 1, "help intercepted or duplicated the info shortcut")
                calls = 0
            }
            let delegate = try unwrap(NSApp.delegate as? AppDelegate, "missing app delegate")
            delegate.showContextHelp(nil)
            let panel = try unwrap(window.childWindows?.first { $0 is ContextHelpPanel }, "help action did not show a panel")
            let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53), "missing Escape event")
            NSApp.sendEvent(event)
            try expect(panel.parent == nil && escapes == 0, "Escape leaked through help")
            NSApp.sendEvent(event)
            try expect(escapes == 1, "help kept intercepting Escape after dismissal")
        }
    }

    private static func verify(window: NSWindow, canvas: ZoomableImageView, strip: FilmstripView,
                               toggleGrid: () -> Void, grid: () -> CompareView?, showPreview: (Double) async throws -> Void) async throws {
        try verifyHelp(window: window, canvas: canvas)
        let tab = KeyCombo(keyCode: 48, chars: "\t")
        let backTab = KeyCombo(keyCode: 48, mods: .shift, chars: "\t")
        let customPane = KeyCombo(keyCode: 41, chars: ";")
        let savedPane = Shortcuts.combo(for: .comparePane)
        let savedStrip = Shortcuts.combo(for: .filmstrip)
        defer {
            Shortcuts.set(savedStrip, for: .filmstrip)
            Shortcuts.set(savedPane, for: .comparePane)
        }
        Shortcuts.set(tab, for: .comparePane)
        let hud = try unwrap(canvas.subviews.first { $0.identifier?.rawValue == "viewer.lutPreview" }, "missing LUT HUD")
        let close = try unwrap(descendant(NSButton.self, in: hud), "missing Close Preview button")
        let source = try unwrap(canvas.unfilteredDisplayImage, "missing original pixels")
        func press(_ combo: KeyCombo, from responder: NSView? = nil) throws {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                if let responder { try expect(window.makeFirstResponder(responder), "could not establish starting focus") }
                let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers,
                                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                        characters: combo == backTab ? "\u{19}" : combo.chars,
                                                        charactersIgnoringModifiers: combo.chars, isARepeat: false,
                                                        keyCode: combo.keyCode), "could not create keyboard event")
                window.sendEvent(event)
            }
        }
        func expectHiddenHUD() throws {
            try press(tab, from: canvas)
            try expect(close.isHiddenOrHasHiddenAncestor && window.firstResponder !== close, "Tab focused a hidden Close Preview button")
        }

        try expectHiddenHUD()
        try await showPreview(0.5)
        try press(tab, from: canvas)
        try expect(window.firstResponder === close && grid() == nil, "default Tab did not focus Close Preview from the browsing canvas")
        try press(backTab)
        try expect(window.firstResponder !== close && canvas.lutPreviewImage != nil, "Shift-Tab did not leave Close Preview")
        try press(tab, from: canvas)
        try press(KeyCombo(keyCode: 36, chars: "\r"))
        try expect(window.firstResponder === canvas && canvas.lutPreviewImage == nil && canvas.unfilteredDisplayImage === source,
                   "Return did not close the preview and restore canvas focus")
        try expectHiddenHUD()

        try await showPreview(0.5)
        Shortcuts.set(customPane, for: .comparePane)
        Shortcuts.set(tab, for: .filmstrip)
        let wasHidden = strip.isHidden
        try press(tab, from: canvas)
        try expect(strip.isHidden != wasHidden && window.firstResponder !== close && canvas.lutPreviewImage != nil,
                   "Tab did not honor the user's binding for the filmstrip")
        try press(tab, from: canvas)
        Shortcuts.set(savedStrip, for: .filmstrip)
        try press(tab, from: canvas)
        try expect(window.firstResponder === close, "Tab did not focus Close Preview after rebinding the comparison key")
        try press(KeyCombo(keyCode: 49, chars: " "))
        try expect(window.firstResponder === canvas && canvas.lutPreviewImage == nil && !canvas.isPeeking,
                   "Space did not close the preview and restore canvas focus")

        try await showPreview(0.5)
        try press(tab, from: canvas)
        try expect(window.firstResponder === close, "could not focus Close Preview before changing the strength")
        try await showPreview(0)
        try expect(window.firstResponder === canvas, "hiding the focused Close Preview did not restore canvas focus")
        try expectHiddenHUD()

        try await showPreview(0.5)
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            _ = window.makeFirstResponder(canvas)
            toggleGrid()
        }
        let comparison = try unwrap(grid(), "could not open the comparison grid")
        try expect(close.isHiddenOrHasHiddenAncestor, "side-by-side comparison left the LUT close button visible")
        let first = comparison.panes[0].imageView
        let second = comparison.panes[1].imageView
        try expect(window.firstResponder === second, "comparison did not focus its candidate")
        try press(customPane)
        try expect(window.firstResponder === first, "comparison did not honor its custom pane shortcut")
        Shortcuts.set(tab, for: .comparePane)
        try press(tab)
        try expect(window.firstResponder === second, "default Tab did not cycle the comparison pane")
        if window.contentViewController is ViewerViewController {
            let modified = KeyCombo(keyCode: 41, mods: [.option, .command], chars: ";")
            Shortcuts.set(modified, for: .comparePane)
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                _ = window.makeFirstResponder(nil)
                let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modified.modifiers,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: ";", charactersIgnoringModifiers: ";",
                    isARepeat: false, keyCode: modified.keyCode), "missing comparison key")
                try expect(NSApp.mainMenu?.performKeyEquivalent(with: event) == true && window.firstResponder === first,
                           "modified shortcut missed active comparison pane")
            }
        }
    }

    private static func image() throws -> CGImage {
        let context = try unwrap(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: EpiczLUT.sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), "missing fixture image context")
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        return try unwrap(context.makeImage(), "missing fixture pixels")
    }

    private static func writeCube(in directory: URL, name: String) throws -> URL {
        let file = directory.appendingPathComponent(name)
        let cube = "LUT_3D_SIZE 17\n" + String(repeating: "1 0 0\n", count: 17 * 17 * 17)
        try cube.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private static func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
    }

    private static func wait(_ message: String, until ready: () -> Bool) async throws {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !ready() {
            try expect(deadline > Date(), message)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }

    private static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }
}
#endif
