#if DEBUG && !FLIPIC_PRO
import AppKit
import ObjectiveC

@MainActor
enum EpiczBeforeAfterViewerSelfTest {
    static let bundleIdentifier = "io.epicz.beforeaftertest"

    static func run(viewer: ViewerViewController, menu: NSMenu?) async -> Int32 {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epicz-before-after-\(UUID().uuidString)", isDirectory: true)
        let before = directory.appendingPathComponent("10-hill.png")
        let after = directory.appendingPathComponent("10-hill-edited.png")
        let unpaired = directory.appendingPathComponent("20-river.png")
        let secondOriginal = directory.appendingPathComponent("40-sea.png")
        let finalOriginal = directory.appendingPathComponent("50-lake.png")
        let animated = directory.appendingPathComponent("60-animation.gif")
        var checks = 0
        var failures = 0

        func check(_ condition: @autoclosure () -> Bool, _ description: String) {
            checks += 1
            if !condition() {
                failures += 1
                print("BEFOREAFTERVIEWER FAIL \(description)")
            }
        }

        defer { print("BEFOREAFTERVIEWER summary checks=\(checks) failures=\(failures)") }
        check(EpiczBeforeAfterSelfTest.run() == 0, "matching and delivery direction")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            check(false, "create isolated fixture directory: \(error)")
            return 1
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try writePhoto(.systemRed, to: before, size: CGSize(width: 1600, height: 1200))
            try writePhoto(.systemBlue, to: after, size: CGSize(width: 440, height: 1440))
            try writePhoto(.systemGreen, to: unpaired)
            guard let gif = CGImageDestinationCreateWithURL(animated as CFURL, "com.compuserve.gif" as CFString, 2, nil),
                  let frame = CGImageSourceCreateWithURL(before as CFURL, nil) else { return 1 }
            CGImageDestinationAddImageFromSource(gif, frame, 0, nil)
            CGImageDestinationAddImageFromSource(gif, frame, 0, nil)
            guard CGImageDestinationFinalize(gif) else { return 1 }
            for name in ["30-tree.png", "30-tree_edited.png", "30-tree-edited.png"] {
                try writePhoto(.systemOrange, to: directory.appendingPathComponent(name))
            }
            for (url, width) in [(secondOriginal, 720), (finalOriginal, 960)] {
                try writePhoto(.systemYellow, to: url, size: CGSize(width: width, height: 480))
                try writePhoto(.systemBlue, to: directory
                    .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-edited.png"), size: CGSize(width: width + 10, height: 480))
            }
        } catch {
            check(false, "write synthetic photos: \(error)")
            return 1
        }

        let selector = NSSelectorFromString("toggleBeforeAfter:")
        let comparisonItem = item(for: selector, in: menu)
        check(comparisonItem != nil, "comparison appears in the viewer menu")
        check(ShortcutAction.beforeAfter.isAvailable && !ShortcutAction.beforeAfter.isPro,
              "free build exposes the comparison shortcut")
        guard let window = viewer.view.window, let comparisonItem else { return 1 }
        // Quiet mode cannot take keyboard focus away from the foreground app.
        func focused(_ action: () -> Void) {
            do { try SystemPhotoLibraryHostSelfTest.withKeyWindow(window, check: action) }
            catch { check(false, "could not focus comparison menu host: \(error)") }
        }
        focused { check(!viewer.validateMenuItem(comparisonItem), "comparison disabled without a photo") }
        check(comparisonItem.keyEquivalent.isEmpty, "unmodified B stays in the viewer")
        if let defaultKey = ShortcutAction.beforeAfter.defaultCombo {
            let savedShare = Shortcuts.combo(for: .share)
            Shortcuts.set(defaultKey, for: .share)
            check(Shortcuts.owner(of: defaultKey) == .share && Shortcuts.combo(for: .beforeAfter) == nil,
                  "an existing custom B assignment takes precedence over the new default")
            Shortcuts.set(savedShare, for: .share)
        } else {
            check(false, "comparison has a default shortcut")
        }
        let modified = KeyCombo(keyCode: 11, mods: [.command, .option], chars: "b")
        Shortcuts.set(modified, for: .beforeAfter)
        check(comparisonItem.keyEquivalent == modified.menuKey
              && comparisonItem.keyEquivalentModifierMask == modified.modifiers,
              "custom command shortcut updates the menu")
        Shortcuts.set(ShortcutAction.beforeAfter.defaultCombo, for: .beforeAfter)

        viewer.open(url: before)
        let ready = await waitUntil { viewer.imageView.debugHasImage }
        check(ready && viewer.folder.current?.url == before, "viewer loaded the original")
        do {
            let output = directory.appendingPathComponent("delivery", isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let delivered = output.appendingPathComponent(before.lastPathComponent)
            try writePhoto(.systemYellow, to: delivered, size: CGSize(width: 610, height: 500))
            let secondDelivery = output.appendingPathComponent(secondOriginal.lastPathComponent)
            let thirdDelivery = output.appendingPathComponent(finalOriginal.lastPathComponent)
            try writePhoto(.systemPurple, to: secondDelivery, size: CGSize(width: 620, height: 500))
            try writePhoto(.systemPurple, to: thirdDelivery, size: CGSize(width: 630, height: 500))
            let command = NSMenuItem(title: "", action: NSSelectorFromString("compareDelivery:"), keyEquivalent: "")
            command.representedObject = try DeliveryFolder(output)
            let routed = NSApp.sendAction(command.action!, to: viewer, from: command)
            check(routed, "favorite folder comparison command is available")
            if routed {
                let found = await waitUntil {
                    descendants(of: viewer.view).compactMap { $0 as? ZoomableImageView }.contains { $0.pixelSize.width == 610 }
                }
                check(found, "explicit favorite comparison uses same-stem delivery instead of local edit")
                try FileManager.default.removeItem(at: secondDelivery)
                press("\u{F703}", code: 124, in: window)
                let failed = await waitUntil { descendants(of: viewer.view).contains { $0.identifier?.rawValue == "beforeAfter.message" && !$0.isHidden } }
                check(failed && overlay()?.afterView.pixelSize.width == 610 && window.attachedSheet == nil,
                      "missing delivery leaves both panes intact and explains the failure")
                press("\u{F703}", code: 124, in: window)
                let reachedLast = await waitUntil { overlay()?.afterView.pixelSize.width == 630 }
                check(reachedLast && overlay()?.beforeView.pixelSize.width == 960, "retry skips the failed delivery pair")
                await postKey("b", code: 11, in: window)
                check(viewer.mainViewerActive && viewer.folder.current?.url == finalOriginal, "B returns to the local member of a delivery pair")
                viewer.open(url: before)
                try writePhoto(.systemBlue, to: output.appendingPathComponent(after.lastPathComponent))
                _ = NSApp.sendAction(command.action!, to: viewer, from: command)
                let manual = await waitUntil { window.attachedSheet is NSOpenPanel }
                check(manual, "multiple delivery candidates ask for the edited photo")
                (window.attachedSheet as? NSOpenPanel)?.cancel(nil)
                _ = await waitUntil { viewer.mainViewerActive }
            }
        } catch { check(false, "create delivery fixtures: \(error)") }
        focused {
            check(viewer.validateMenuItem(comparisonItem) && comparisonItem.state == .off,
                  "comparison menu enables for a photo")
        }
        window.makeFirstResponder(viewer.imageView)
        viewer.imageView.actualSize()
        let originalState = viewer.imageView.viewState
        press("b", code: 11, in: window)
        let loaded = await waitUntil {
            descendants(of: viewer.view).compactMap { $0 as? ZoomableImageView }
                .filter { $0 !== viewer.imageView && $0.debugHasImage }.count == 2
        }
        check(loaded && window.attachedSheet == nil, "B opens both matching photos without a chooser")
        focused {
            check(viewer.validateMenuItem(comparisonItem) && comparisonItem.state == .on && !viewer.mainViewerActive,
                  "active comparison updates viewer and menu state")
        }
        if let overlay = descendants(of: viewer.view).compactMap({ $0 as? EpiczBeforeAfterView }).first {
            let panes = descendants(of: overlay).compactMap { $0 as? ZoomableImageView }
            let previousZoom = overlay.viewState
            press("\u{F700}", code: 126, in: window)
            let synced = await waitUntil {
                overlay.viewState != previousZoom && panesMatch(overlay, panes)
            }
            check(synced, "Up Arrow zooms both comparison panes together")
            overlay.splitPosition = 0.3
            overlay.editedOpacity = 0.4
            check(overlay.splitPosition == 0.3 && overlay.editedOpacity == 0.4,
                  "the split position and edited opacity can be set independently")
            overlay.applyViewState(.init(fit: false, zoom: 1_000, center: CGPoint(x: 0.5, y: 0.5)))
            check(panesMatch(overlay, panes) && overlay.viewState.zoom < 1_000,
                  "unequal photos share the stricter zoom limit")
            overlay.applyViewState(.init(fit: false, zoom: 1.35, center: CGPoint(x: 0.5, y: 0.5)))
            if let landscape = panes.first(where: { $0.pixelSize.width > $0.pixelSize.height }) {
                landscape.debugPan(dx: 5_000, dy: 5_000)
                check(panesMatch(overlay, panes) && abs(overlay.viewState.center.x - 0.5) < 0.000001,
                      "dragging one photo uses the pan range shared by both aspect ratios")
            } else {
                check(false, "landscape comparison pane is available")
            }
        } else {
            check(false, "the comparison overlay is mounted in the viewer")
        }
        await postKey("b", code: 11, in: window, repeating: true)
        check(!viewer.mainViewerActive, "holding the toggle key keeps comparison open")
        await postKey("\u{1B}", code: 53, in: window)
        check(viewer.mainViewerActive && window.firstResponder === viewer.imageView
              && viewer.imageView.viewState == originalState, "Escape restores the viewer focus and zoom")
        check(viewer.folder.current?.url == before, "Escape keeps the selected file")
        press("b", code: 11, in: window, repeating: true)
        check(viewer.mainViewerActive, "repeat events do not reopen comparison after closing")

        for (character, code, keyName) in [("b", UInt16(11), "B"), ("\u{1B}", UInt16(53), "Escape")] {
            _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
            let slider = descendants(of: viewer.view).compactMap { $0 as? NSSlider }
                .first { $0.accessibilityLabel() == L10n.t("beforeAfter.opacity", "修图后透明度") }
            let focused = slider.map { window.makeFirstResponder($0) && window.firstResponder === $0 } ?? false
            check(focused, "opacity slider takes keyboard focus for \(keyName)")
            await postKey(character, code: code, in: window)
            check(viewer.mainViewerActive && window.firstResponder === viewer.imageView,
                  "\(keyName) exits comparison with the opacity slider focused")
            if !viewer.mainViewerActive { _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem) }
        }

        var observedWindowNumber: Int?
        let observer = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            observedWindowNumber = event.windowNumber
            return event
        }
        defer { if let observer { NSEvent.removeMonitor(observer) } }

        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.orderBack(nil)
        observedWindowNumber = nil
        await postKey("\u{1B}", code: 53, in: otherWindow)
        check(observedWindowNumber == otherWindow.windowNumber && !viewer.mainViewerActive,
              "Escape in another window leaves this comparison open")
        observedWindowNumber = nil
        await postKey("b", code: 11, in: otherWindow)
        check(observedWindowNumber == otherWindow.windowNumber && !viewer.mainViewerActive,
              "B in another window leaves this comparison open")
        await postKey("\u{F703}", code: 124, in: otherWindow)
        check(observedWindowNumber == otherWindow.windowNumber && overlay()?.afterView.pixelSize.width == 440,
              "arrows in another window leave this comparison alone")
        otherWindow.orderOut(nil)
        check(window.makeFirstResponder(window) && window.firstResponder === window,
              "the viewer window can hold focus without a comparison control")
        await postKey("\u{1B}", code: 53, in: window)
        check(viewer.mainViewerActive && window.firstResponder === viewer.imageView,
              "Escape exits comparison when the window itself is first responder")
        if !viewer.mainViewerActive { _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem) }

        for (character, code, keyName) in [("b", UInt16(11), "B"), ("\u{1B}", UInt16(53), "Escape")] {
            _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
            let closeButton = descendants(of: viewer.view).compactMap { $0 as? NSButton }
                .first { $0.title == L10n.t("beforeAfter.close", "关闭对比") }
            let focused = closeButton.map { window.makeFirstResponder($0) && window.firstResponder === $0 } ?? false
            check(focused, "close button takes keyboard focus for \(keyName)")
            await postKey(character, code: code, in: window)
            check(viewer.mainViewerActive && window.firstResponder === viewer.imageView,
                  "\(keyName) exits comparison with the close button focused")
            if !viewer.mainViewerActive { _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem) }
        }

        Shortcuts.set(modified, for: .beforeAfter)
        let menuTarget = comparisonItem.target
        comparisonItem.target = viewer
        focused {
            let handledInitialKey = pressMenuShortcut(modified, in: window, menu: menu)
            check(handledInitialKey && !viewer.mainViewerActive, "custom menu shortcut opens comparison on initial key down")
            _ = pressMenuShortcut(modified, in: window, menu: menu, repeating: true)
            check(!viewer.mainViewerActive, "custom menu key repeat does not close comparison")
            if viewer.mainViewerActive { _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem) }
            _ = pressMenuShortcut(modified, in: window, menu: menu)
            check(viewer.mainViewerActive, "custom menu shortcut closes comparison on the next press")
            _ = pressMenuShortcut(modified, in: window, menu: menu, repeating: true)
            check(viewer.mainViewerActive, "custom menu key repeat cannot reopen comparison after closing")
        }
        if !viewer.mainViewerActive { _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem) }
        comparisonItem.target = menuTarget
        Shortcuts.set(ShortcutAction.beforeAfter.defaultCombo, for: .beforeAfter)

        check(NSApp.sendAction(selector, to: viewer, from: comparisonItem), "menu dispatches the comparison action")
        check(!viewer.mainViewerActive, "menu opens comparison")
        await postKey("b", code: 11, in: window)
        check(viewer.mainViewerActive, "B closes a comparison opened by the menu")
        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        func overlay() -> EpiczBeforeAfterView? { descendants(of: viewer.view).compactMap { $0 as? EpiczBeforeAfterView }.first }
        func shown(_ width: CGFloat) async -> Bool {
            await waitUntil { overlay()?.beforeView.pixelSize.width == width && overlay()?.afterView.pixelSize.width == width + 10 }
        }
        func right() { press("\u{F703}", code: 124, in: window) }
        func left() { press("\u{F702}", code: 123, in: window) }
        _ = await waitUntil { overlay()?.afterView.pixelSize.width == 440 }
        overlay()?.splitPosition = 0.36
        overlay()?.editedOpacity = 0.5
        left()
        check(!viewer.mainViewerActive && overlay()?.afterView.pixelSize.width == 440, "left boundary retains the first pair")
        right()
        let second = await shown(720)
        check(second && !viewer.mainViewerActive && overlay()?.splitPosition == 0.36 && overlay()?.editedOpacity == 0.5,
              "Right skips duplicate, unpaired and ambiguous entries and preserves the controls")
        right()
        let third = await shown(960)
        check(third, "third pair replaces both panes")
        right()
        check(overlay()?.afterView.pixelSize.width == 970, "right boundary keeps the last pair")
        left()
        right()
        left()
        let returned = await shown(720)
        check(returned, "rapid directions commit only the last requested pair")
        await postKey("\u{1B}", code: 53, in: window)
        let strip = descendants(of: viewer.view).compactMap { $0 as? FilmstripView }.first
        check(viewer.mainViewerActive && viewer.folder.current?.url == secondOriginal &&
              strip?.collectionView.selectionIndexPaths == [IndexPath(item: viewer.folder.index, section: 0)],
              "Escape selects the corresponding photo and filmstrip item")
        viewer.open(url: before)

        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        viewer.open(url: unpaired)
        check(viewer.mainViewerActive && viewer.folder.current?.url == unpaired,
              "opening another photo tears down the old comparison")
        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        let openedChooser = await waitUntil { window.attachedSheet is NSOpenPanel }
        check(openedChooser, "unpaired photo opens the manual chooser")
        check((window.attachedSheet as? NSOpenPanel)?.message == L10n.t("beforeAfter.chooseAfter", "选择修图后照片"),
              "unpaired source stays selected as Before")
        if let sheet = window.attachedSheet {
            await postKey("b", code: 11, in: sheet)
            check(window.attachedSheet === sheet && !viewer.mainViewerActive,
                  "the native file chooser keeps ownership of typed characters")
        }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        let cancelled = await waitUntil { viewer.mainViewerActive && window.attachedSheet == nil }
        check(cancelled && viewer.folder.current?.url == unpaired, "chooser cancellation restores the viewer")

        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        if await waitUntil({ window.attachedSheet is NSOpenPanel }), let partner = window.attachedSheet as? NSOpenPanel {
            check(complete(partner, selecting: after, in: window), "select only the missing partner")
            let loaded = await waitUntil {
                guard let overlay = descendants(of: viewer.view).compactMap({ $0 as? EpiczBeforeAfterView }).first else { return false }
                return overlay.beforeView.pixelSize.width == 1600 && overlay.afterView.pixelSize.width == 440
            }
            check(loaded && viewer.folder.current?.url == unpaired, "fallback reuses the selected folder photo")
            viewer.toggleBeforeAfter(nil)
        } else { check(false, "missing partner picker") }

        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        if await waitUntil({ window.attachedSheet is NSOpenPanel }), let partner = window.attachedSheet as? NSOpenPanel {
            check(complete(partner, selecting: unpaired, in: window), "choosing the same file requests a fresh pair")
            if await waitUntil({ window.attachedSheet != nil && window.attachedSheet !== partner }), let alert = window.attachedSheet {
                window.endSheet(alert, returnCode: .alertFirstButtonReturn)
            } else { check(false, "missing same-file warning") }
        }
        if await waitUntil({ window.attachedSheet is NSOpenPanel }), let first = window.attachedSheet as? NSOpenPanel {
            let intervening = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
            window.beginSheet(intervening, completionHandler: nil)
            check(complete(first, selecting: before, in: window), "confirm the original in the first chooser")
            let busy = await waitUntil { window.attachedSheet === intervening }
            check(busy && !viewer.mainViewerActive, "another sheet keeps the pending manual comparison alive")
            if busy { window.endSheet(intervening) }
            if await waitUntil({ window.attachedSheet is NSOpenPanel && window.attachedSheet !== first }),
               let second = window.attachedSheet as? NSOpenPanel {
                check(complete(second, selecting: after, in: window), "confirm the edited photo in the second chooser")
                let manualPairLoaded = await waitUntil {
                    guard window.attachedSheet == nil,
                          let overlay = descendants(of: viewer.view).compactMap({ $0 as? EpiczBeforeAfterView }).first
                    else { return false }
                    let sizes = descendants(of: overlay).compactMap { ($0 as? ZoomableImageView)?.pixelSize }
                    return sizes == [CGSize(width: 1600, height: 1200), CGSize(width: 440, height: 1440)]
                }
                check(manualPairLoaded && !viewer.mainViewerActive && viewer.folder.current?.url == unpaired,
                      "two manual selections load the original and edit without changing the viewer selection")
                right()
                check(!viewer.mainViewerActive && overlay()?.afterView.pixelSize.width == 440, "manual pair stays visible without a sequence")
            } else {
                check(false, "confirming the original opens the second chooser")
            }
        } else {
            check(false, "manual pairing opens the first chooser")
        }

        viewer.open(url: unpaired)
        viewer.toggleBeforeAfter(nil)
        let choosing = await waitUntil { window.attachedSheet is NSOpenPanel }
        viewer.open(url: before)
        let detached = await waitUntil { window.attachedSheet == nil }
        check(choosing && detached && viewer.mainViewerActive, "switching sources cancels the picker without reopening it")
        let extra = ViewerWindowController()
        if let host = extra.window, let other = extra.contentViewController as? ViewerViewController {
            extra.showWindow(nil)
            other.open(url: unpaired)
            other.toggleBeforeAfter(nil)
            let picker = await waitUntil { host.attachedSheet is NSOpenPanel }
            host.close()
            let finished = await waitUntil { host.attachedSheet == nil && other.mainViewerActive }
            check(picker && finished && window.attachedSheet == nil, "closing the owning window releases its picker")
        } else { check(false, "missing second viewer") }
        viewer.open(url: animated)
        let playing = await waitUntil { viewer.imageView.isAnimated }
        focused { check(playing && !viewer.validateMenuItem(comparisonItem), "animated GIF disables comparison") }
        viewer.toggleBeforeAfter(nil)
        check(viewer.mainViewerActive && window.attachedSheet == nil, "direct action also rejects an animated GIF")
        viewer.open(url: before)
        _ = await waitUntil { !viewer.imageView.isAnimated && viewer.imageView.debugHasImage }
        viewer.isProcessing = true
        focused { check(!viewer.validateMenuItem(comparisonItem), "comparison disabled while a file operation is running") }
        viewer.isProcessing = false
        _ = NSApp.sendAction(selector, to: viewer, from: comparisonItem)
        viewer.toggleCompare(nil)
        check(viewer.compareView != nil
              && !descendants(of: viewer.view).contains { $0 is EpiczBeforeAfterView },
              "entering side-by-side comparison removes the before-and-after overlay")
        focused {
            check(!viewer.validateMenuItem(comparisonItem) && comparisonItem.state == .off,
                  "comparison action is disabled while side-by-side comparison is active")
        }

        return failures == 0 ? 0 : 1
    }

    private static func item(for action: Selector, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.action == action { return item }
            if let found = self.item(for: action, in: item.submenu) { return found }
        }
        return nil
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private static func press(_ characters: String, code: UInt16, in window: NSWindow, repeating: Bool = false) {
        guard let event = keyEvent(characters, code: code, modifiers: [], in: window, repeating: repeating) else { return }
        window.firstResponder?.keyDown(with: event)
    }

    private static func postKey(_ characters: String, code: UInt16, in window: NSWindow, repeating: Bool = false) async {
        guard let event = keyEvent(characters, code: code, modifiers: [], in: window, repeating: repeating) else { return }
        NSApp.postEvent(event, atStart: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private static func pressMenuShortcut(_ combo: KeyCombo, in window: NSWindow, menu: NSMenu?,
                                         repeating: Bool = false) -> Bool {
        guard let event = keyEvent(combo.chars, code: combo.keyCode, modifiers: combo.modifiers,
                                   in: window, repeating: repeating)
        else { return false }
        return menu?.performKeyEquivalent(with: event) == true
    }

    private static func keyEvent(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags,
                                 in window: NSWindow, repeating: Bool) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code)
    }

    private static func panesMatch(_ overlay: EpiczBeforeAfterView, _ panes: [ZoomableImageView]) -> Bool {
        let expected = overlay.viewState
        return panes.count == 2 && panes.allSatisfy {
            let state = $0.viewState
            return state.fit == expected.fit && abs(state.zoom - expected.zoom) < 0.000001
                && abs(state.center.x - expected.center.x) < 0.000001
                && abs(state.center.y - expected.center.y) < 0.000001
        }
    }

    private static func complete(_ panel: NSOpenPanel, selecting url: URL, in window: NSWindow) -> Bool {
        guard let original = class_getInstanceMethod(NSOpenPanel.self, #selector(getter: NSOpenPanel.url)),
              let replacement = class_getInstanceMethod(NSOpenPanel.self, #selector(NSOpenPanel.comparisonTestURL))
        else { return false }
        panel.comparisonTestSelection = url
        method_exchangeImplementations(original, replacement)
        window.endSheet(panel, returnCode: .OK)
        panel.orderOut(nil)
        method_exchangeImplementations(original, replacement)
        panel.comparisonTestSelection = nil
        return true
    }

    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    private static func writePhoto(_ color: NSColor, to url: URL, size: CGSize = CGSize(width: 1600, height: 1200)) throws {
        let image = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }
}

private var comparisonTestSelectionKey: UInt8 = 0

private extension NSOpenPanel {
    var comparisonTestSelection: URL? {
        get { objc_getAssociatedObject(self, &comparisonTestSelectionKey) as? URL }
        set { objc_setAssociatedObject(self, &comparisonTestSelectionKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    @objc func comparisonTestURL() -> URL? {
        comparisonTestSelection ?? comparisonTestURL()
    }
}
#endif
