#if DEBUG
import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum SystemPhotoLibraryLUTSelfTest {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    private final class Details: LibraryDetailsProviding {
        var requests = 0
        var deliver: ((Result<URL, Error>) -> Void)?

        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void { {} }
        func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
            requests += 1
            deliver = completion
            return {}
        }
        nonisolated func validateCurrent(_ item: LibraryImageItem) throws {}
    }

    static func run(layoutOnly: Bool = false) -> Int32 {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("epicz-library-lut-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: scratch) }
            try preview(in: scratch, layoutOnly: layoutOnly)
            NSLog("LIBRARYLUTTEST summary 0 failures")
            return 0
        } catch {
            NSLog("LIBRARYLUTTEST FAIL %@", String(describing: error))
            return 1
        }
    }

    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private static func verifyNarrowPreview(_ viewer: SystemPhotoLibraryViewController, window: NSWindow, hud: NSView,
                                            title: NSTextField, note: NSTextField, close: NSButton,
                                            savedVersion: String, previewTitle: String, minimumHeight: Bool) throws {
        let root = viewer.view
        let canvas = viewer.canvas
        let originalSize = root.bounds.size
        let originalAppearance = window.appearance
        let originalDocking = UserDefaults.standard.object(forKey: "infoPanelDocked")
        ViewerViewController.infoPanelDocked = true
        var info: InfoPanelView?
        defer {
            canvas.endPeek()
            if info != nil { viewer.toggleInfoPanel(nil) }
            window.setContentSize(originalSize)
            window.appearance = originalAppearance
            UserDefaults.standard.set(originalDocking, forKey: "infoPanelDocked")
        }
        func findPanel(in view: NSView) -> InfoPanelView? {
            (view as? InfoPanelView) ?? view.subviews.lazy.compactMap { findPanel(in: $0) }.first
        }
        guard let noteCell = note.cell, let overlayHost = viewer.overlayArea.owningView else {
            throw Failure(description: "missing preview note cell or overlay host")
        }
        let rtl = root.userInterfaceLayoutDirection == .rightToLeft
        if CommandLine.arguments.contains("-AppleTextDirection"), !rtl {
            throw Failure(description: "the fixture did not exercise AppKit right-to-left layout")
        }
        let compactText = L10n.t("lut.preview.photosSavedCompact", "分享和拷贝均使用已存版本。")
        let compactTitle = L10n.t("lut.preview.titleCompact", "LUT 预览")
        var failures: [String] = []
        func checkLayout(_ scenario: String, width: CGFloat, height: CGFloat? = nil, docked: Bool? = nil) {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                root.layoutSubtreeIfNeeded()
                let frame = hud.convert(hud.bounds, to: root)
                let infoFrame = info.map { $0.convert($0.bounds, to: root) } ?? .zero
                let closePoint = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: root.superview)
                let hit = root.hitTest(closePoint)
                let reachesClose = hit === close || hit?.isDescendant(of: close) == true
                let noteHeight = noteCell.cellSize(forBounds: CGRect(x: 0, y: 0, width: note.bounds.width, height: 10_000)).height
                let noteFits = note.bounds.width > 0 && note.bounds.height >= floor(noteHeight)
                let titleFits = title.bounds.width + 1 >= title.intrinsicContentSize.width
                let buttonFits = close.bounds.width + 1 >= close.intrinsicContentSize.width
                let panelFits = docked.map { info?.isHidden == false && info?.docked == $0 && !frame.intersects(infoFrame) }
                    ?? (info?.isHidden != false)
                let titleFrame = title.convert(title.bounds, to: hud)
                let closeFrame = close.convert(close.bounds, to: hud)
                let noteFrame = note.convert(note.bounds, to: hud)
                let contained = [titleFrame, closeFrame, noteFrame].allSatisfy(hud.bounds.contains)
                let closeFollowsTitle = rtl ? closeFrame.maxX <= titleFrame.minX : titleFrame.maxX <= closeFrame.minX
                let peekControlsFit = closeFollowsTitle && !titleFrame.union(closeFrame).intersects(noteFrame)
                    && closeFrame.width >= 24 && closeFrame.height >= 24
                    && close.imagePosition == .imageOnly && close.toolTip == close.title && close.accessibilityLabel() == close.title
                let copyMatches = canvas.isPeeking
                    ? title.stringValue == compactTitle && note.stringValue == compactText && peekControlsFit
                    : title.stringValue == previewTitle && note.stringValue == savedVersion && close.imagePosition != .imageOnly
                let overlayFrame = viewer.overlayArea.frame
                let overlayHUD = hud.convert(hud.bounds, to: overlayHost)
                let topOffset = overlayHost.isFlipped ? overlayHUD.minY - overlayFrame.minY : overlayFrame.maxY - overlayHUD.maxY
                let offsetFits = abs(topOffset - (canvas.isPeeking ? 6 : 48)) < 1
                let histogram = viewer.inspect.histogramView
                let histogramClear = !canvas.isPeeking || histogram.isHidden || !frame.intersects(histogram.convert(histogram.bounds, to: root))
                let heightFits = height.map { abs(canvas.bounds.height - $0) < 1 && abs(window.frame.height - $0) < 1 } ?? true
                let status = "\(scenario) \(appearance.rawValue) window=\(window.frame.size) canvas=\(canvas.bounds.size) HUD=\(frame) "
                    + "offset=\(topOffset) Info=\(infoFrame) closeHit=\(reachesClose) titleFits=\(titleFits) buttonFits=\(buttonFits) "
                    + "note=\(note.bounds.size) requiredHeight=\(noteHeight) copy=\(copyMatches) histogramClear=\(histogramClear) rtl=\(rtl)"
                if abs(canvas.bounds.width - width) < 1 && heightFits && panelFits && reachesClose && close.isEnabled
                    && canvas.bounds.contains(hud.convert(hud.bounds, to: canvas)) && contained && titleFits && noteFits && buttonFits
                    && copyMatches && offsetFits && histogramClear {
                    NSLog("LIBRARYLUTTEST ok %@", status)
                } else {
                    failures.append(status)
                }
            }
        }
        func checkPeek(_ scenario: String, minimumHeight: Bool = false) {
            canvas.enterPeek()
            if canvas.isPeeking {
                if minimumHeight {
                    // Resize the full-size content window while Space preview owns its minimum frame.
                    window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
                }
                // The 4:9 fixture reaches the 360-point long-edge minimum at 160 × 360.
                checkLayout(scenario, width: 160, height: minimumHeight ? 360 : nil)
                canvas.endPeek()
            } else {
                failures.append("could not enter Space preview")
            }
        }
        checkPeek("Space preview")
        if minimumHeight { checkPeek("Minimum Space preview", minimumHeight: true) }
        window.setContentSize(NSSize(width: 640, height: 420))
        viewer.toggleInfoPanel(nil)
        info = findPanel(in: root)
        checkLayout("floating Info", width: 640, docked: false)
        window.setContentSize(NSSize(width: ViewerViewController.dockMinImageWidth + InfoPanelView.width, height: 420))
        checkLayout("docked Info", width: ViewerViewController.dockMinImageWidth, docked: true)
        checkPeek("Space preview with Info hidden")
        if !failures.isEmpty { throw Failure(description: failures.joined(separator: "\nLIBRARYLUTTEST FAIL ")) }
    }

    private static func verifyKeyboardDismissal(_ viewer: SystemPhotoLibraryViewController, window: NSWindow, hud: NSView,
                                               close: NSButton, savedVersion: String, restorePreview: () throws -> Void) throws {
        let canvas = viewer.canvas
        let originalFrame = window.frame
        let minimumSize = NSSize(width: 160, height: 360)
        defer { canvas.endPeek() }
        func press(_ code: UInt16, _ chars: String) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: chars,
                                               charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else {
                throw Failure(description: "missing keyboard event")
            }
            window.sendEvent(event)
        }
        func enterMinimumPeek() throws {
            canvas.enterPeek()
            window.setFrame(NSRect(origin: window.frame.origin, size: minimumSize), display: true)
            try restorePreview()
            viewer.view.layoutSubtreeIfNeeded()
            guard canvas.isPeeking, canvas.bounds.size == minimumSize, window.makeFirstResponder(canvas) else {
                throw Failure(description: "could not focus the minimum Space preview")
            }
        }
        for (code, chars) in [(UInt16(36), "\r"), (UInt16(49), " ")] {
            try enterMinimumPeek()
            let source = canvas.unfilteredDisplayImage
            try press(48, "\t")
            guard window.firstResponder === close else {
                throw Failure(description: "Tab did not focus Close Preview in the minimum Space preview")
            }
            try press(code, chars)
            guard canvas.isPeeking, canvas.lutPreviewImage == nil, canvas.unfilteredDisplayImage === source,
                  hud.isHiddenOrHasHiddenAncestor, window.firstResponder === canvas else {
                throw Failure(description: "key \(code) did not close the LUT preview and restore canvas focus")
            }
            canvas.endPeek()
        }
        try enterMinimumPeek()
        try press(53, "\u{1B}")
        let labels = descendants(hud).compactMap { ($0 as? NSTextField)?.stringValue }
        guard !canvas.isPeeking, window.frame.size == originalFrame.size, canvas.lutPreviewImage != nil,
              !hud.isHiddenOrHasHiddenAncestor, labels.contains(savedVersion), close.imagePosition != .imageOnly else {
            throw Failure(description: "Escape did not restore the regular LUT indicator after the minimum Space preview")
        }
    }

    private static func preview(in scratch: URL, layoutOnly: Bool) throws {
        func expect(_ success: Bool, _ message: String) throws {
            if !success { throw Failure(description: message) }
        }
        func wait(_ message: String, for ready: () -> Bool) throws {
            let deadline = Date(timeIntervalSinceNow: 5)
            while !ready() {
                try expect(deadline > Date(), message)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
        }
        func previewHUD(in view: NSView) -> NSView? {
            descendants(view).first { $0.identifier?.rawValue == "viewer.lutPreview" && !$0.isHiddenOrHasHiddenAncestor }
        }
        let store = try EpiczLUTStore.applicationSupport()
        let file = scratch.appendingPathComponent("fixture.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "1 0 0\n", count: 17 * 17 * 17)).write(to: file, atomically: true, encoding: .utf8)
        let imported = try store.importCube(from: file)
        let asset = imported.asset
        let preset = try store.savePreset(named: UUID().uuidString, lut: asset, intensity: 0.5)
        defer {
            try? store.removePreset(id: preset.id)
            try? FileManager.default.removeItem(at: store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube"))
        }
        func image(_ color: CGColor, width: Int, height: Int = 2) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: EpiczLUT.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw Failure(description: "missing fixture context")
            }
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: 2))
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.35, blue: 0.6, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard let image = ctx.makeImage() else { throw Failure(description: "missing fixture pixels") }
            return image
        }
        func bytes(_ image: CGImage?) -> Data? {
            guard let image, let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                                 bytesPerRow: image.width * 4, space: EpiczLUT.sRGB,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = ctx.data else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return Data(bytes: data, count: ctx.bytesPerRow * ctx.height)
        }
        let draft = try image(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), width: 2)
        let final = try image(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), width: 4, height: 9)
        let assetSize = CGSize(width: final.width, height: final.height)
        let source = FakeLibrary()
        let details = Details()
        let viewer = SystemPhotoLibraryViewController(source: source, details: details)
        let style: NSWindow.StyleMask = layoutOnly ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.titled]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: style, backing: .buffered, defer: false)
        if layoutOnly {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
        }
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        let action = #selector(ViewerViewController.toggleLUTPanel(_:))
        let command = NSMenuItem(title: "", action: action, keyEquivalent: "")
        try expect(!viewer.validateMenuItem(command), "empty library enabled LUT Filters")
        source.loads.last?.finish([], FakeAssets(count: 2, size: assetSize))
        guard let canvas = descendants(root).compactMap({ $0 as? ZoomableImageView }).first,
              let request = source.mainRequest,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: "F",
                                           charactersIgnoringModifiers: "F", isARepeat: false, keyCode: 3) else {
            throw Failure(description: "missing canvas, request or key event")
        }
        try expect(canvas.menu?.items.contains {
            ($0.representedObject as? LibraryContextTarget)?.action == action && $0.target === viewer
        } == true, "canvas menu lacks its window's LUT command")
        request.finish(.image(draft, final: false))
        viewer.toggleHistogram(nil)
        canvas.keyDown(with: event)
        guard let panel = window.childWindows?.first(where: { $0.windowController is EpiczLUTPanel }), panel.isVisible,
              let content = panel.contentView else { throw Failure(description: "library shortcut did not open the LUT panel") }
        guard let popup = descendants(content).compactMap({ $0 as? NSPopUpButton }).first,
              let slider = descendants(content).compactMap({ $0 as? NSSlider }).first else { throw Failure(description: "missing LUT controls") }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            panel.setContentSize(panel.contentMinSize)
            content.layoutSubtreeIfNeeded()
            try expect([popup as NSView, slider].allSatisfy { content.bounds.contains($0.convert($0.bounds, to: content)) },
                       "filter or strength control clipped at minimum size in \(appearance.rawValue)")
        }
        let originalCombo = Shortcuts.combo(for: .lutPanel)
        defer { Shortcuts.set(originalCombo, for: .lutPanel) }
        Shortcuts.set(KeyCombo(keyCode: 3, mods: [.option, .shift], chars: "f"), for: .lutPanel)
        guard let rebound = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option, .shift], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: "F", charactersIgnoringModifiers: "F",
                                             isARepeat: false, keyCode: 3) else { throw Failure(description: "missing remapped key event") }
        canvas.keyDown(with: event)
        try expect(panel.isVisible, "old shortcut still toggled the LUT panel")
        canvas.keyDown(with: rebound)
        try expect(!panel.isVisible, "remapped shortcut did not close the LUT panel")
        canvas.keyDown(with: rebound)
        try expect(panel.isVisible, "remapped shortcut did not reopen the LUT panel")
        try wait("missing preset") { popup.itemTitles.contains(preset.name) }
        popup.selectItem(withTitle: preset.name)
        _ = popup.sendAction(popup.action, to: popup.target)
        func checkGrade(_ original: CGImage, _ intensity: Double) throws {
            let token = EpiczExportLUTToken.encode(.init(assetID: asset.id, assetName: asset.name, intensity: intensity))
            let expected = try bytes(EpiczLUTRendering.renderExport(image: original, token: token, store: store))
            try expect(expected != nil && expected != bytes(original), "fixture LUT did not change the source")
            try wait("preview differs from the export renderer at \(intensity)") { bytes(canvas.lutPreviewImage) == expected }
            let histogram = canvas.lutPreviewImage.flatMap(PhotoHistogram.compute)
            try wait("inspection does not match the visible LUT preview") {
                histogram != nil && viewer.inspect.histogramView.histogram == histogram
            }
            try expect(canvas.unfilteredDisplayImage === original, "grading replaced the unfiltered source")
        }
        try checkGrade(draft, 0.5)
        guard let hud = previewHUD(in: root) else { throw Failure(description: "the rendered photo has no LUT preview indicator") }
        let previewTitle = L10n.t("lut.preview.title", "LUT 预览")
        let savedVersion = L10n.t("lut.preview.photosSaved", "分享和拷贝使用已保存的版本。")
        try expect([previewTitle, savedVersion].allSatisfy { title in
            descendants(hud).contains { ($0 as? NSTextField)?.stringValue == title }
        }, "the canvas did not identify the preview and the Photos version used for Share and Copy")
        guard let close = descendants(hud).compactMap({ $0 as? NSButton }).first(where: {
            $0.title == L10n.t("lut.preview.close", "关闭预览")
        }) else { throw Failure(description: "the LUT indicator has no Close Preview button") }
        func strength(_ value: Double) {
            slider.doubleValue = value
            _ = slider.sendAction(slider.action, to: slider.target)
        }
        strength(0.9)
        strength(0.25)
        request.finish(.image(final, final: true))
        try checkGrade(final, 0.25)
        try EpiczLUTRenderingSelfTest.verifyPreviewLayout(hud, close: close, in: canvas, named: "photos")
        guard let note = descendants(hud).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == savedVersion }),
              let title = descendants(hud).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == previewTitle }) else {
            throw Failure(description: "missing LUT preview labels")
        }
        try verifyNarrowPreview(viewer, window: window, hud: hud, title: title, note: note, close: close,
                                savedVersion: savedVersion, previewTitle: previewTitle, minimumHeight: layoutOnly)
        if layoutOnly {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                try verifyKeyboardDismissal(viewer, window: window, hud: hud, close: close, savedVersion: savedVersion) {
                    popup.selectItem(withTitle: preset.name)
                    _ = popup.sendAction(popup.action, to: popup.target)
                    try wait("the minimum Space preview did not show the LUT indicator") { previewHUD(in: root) != nil }
                }
            }
            NSLog("LIBRARYLUTTEST ok minimum Space preview keyboard activation and Escape")
            return
        }
        let defaults = UserDefaults.standard
        let previousFormat = defaults.object(forKey: "export.format")
        defer { defaults.set(previousFormat, forKey: "export.format") }
        guard let png = BatchExportUI.exportFormats.firstIndex(where: { $0.uti.identifier == "public.png" }) else {
            throw Failure(description: "missing PNG format")
        }
        defaults.set(png, forKey: "export.format")
        viewer.exportDirectory = scratch
        let export = NSMenuItem(title: "", action: #selector(viewer.exportAs(_:)), keyEquivalent: "")
        let copyTitle = L10n.t("menu.exportCopy", "导出副本…")
        try expect(viewer.validateMenuItem(export) && export.title == copyTitle, "the Photos export command did not identify the copy")
        viewer.exportAs(nil)
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            let copy = NSMenuItem(title: "", action: #selector(viewer.copyImage(_:)), keyEquivalent: "")
            try expect(viewer.validateMenuItem(copy), "missing copy before export scope refresh")
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            try expect(!viewer.validateMenuItem(copy), "export reactivation permits copy of unvalidated pixels")
            source.loads.last?.finish([], FakeAssets(count: 2, size: assetSize))
            try expect(viewer.validateMenuItem(copy) && viewer.photoExport != nil, "validated export did not restore Copy")
        }
        // A cloud-only saved rendition can arrive after the user changes the preview.
        strength(0.75)
        try checkGrade(final, 0.75)
        let presented = canvas.lutPreviewImage
        let stage = scratch.appendingPathComponent("prepared")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let saved = stage.appendingPathComponent("Photo.png")
        guard let encoder = CGImageDestinationCreateWithURL(saved as CFURL, "public.png" as CFString, 1, nil) else {
            throw Failure(description: "missing PNG encoder")
        }
        CGImageDestinationAddImage(encoder, final, nil)
        try expect(CGImageDestinationFinalize(encoder), "cannot write the synthetic saved rendition")
        let folderSource = scratch.appendingPathComponent("Original.png")
        try FileManager.default.copyItem(at: saved, to: folderSource)
        details.deliver?(.success(saved))
        guard let sheet = viewer.photoExport?.sheet else { throw Failure(description: "library export sheet missing") }
        // The save panel service mirrors its title asynchronously once the sheet attaches.
        try expect(sheet.panel.title == copyTitle, "the Photos export sheet did not identify the copy")
        try wait("export did not inherit the live LUT strength") { sheet.accessory.options.selectedLUT?.intensity == 0.75 }
        try wait("save sheet did not select the fixture directory") {
            sheet.panel.url?.deletingLastPathComponent().resolvingSymlinksInPath().path == scratch.resolvingSymlinksInPath().path
        }
        guard let output = sheet.panel.url else { throw Failure(description: "missing destination") }
        try expect(output.pathExtension == "png" && sheet.panel.allowedContentTypes == [.png],
                   "the first suggested destination must match the inherited PNG format")
        try sheet.accessory.panel(sheet.panel, validate: output)
        window.endSheet(sheet.panel, returnCode: .OK)
        try wait("export did not finish") { viewer.photoExport == nil }
        guard let result = CGImageSourceCreateWithURL(output as CFURL, nil), CGImageSourceGetType(result) as String? == "public.png",
              let decoded = CGImageSourceCreateImageAtIndex(result, 0, nil) else {
            throw Failure(description: "confirmed Photos export did not write an image")
        }
        try expect(bytes(decoded) == bytes(presented), "decoded PNG differs from the visible preview")

        let folderWindow = ViewerWindowController()
        defer { folderWindow.close() }
        guard let folder = folderWindow.contentViewController as? ViewerViewController else { throw Failure(description: "missing folder viewer") }
        folderWindow.showWindow(nil)
        folder.open(url: folderSource)
        try wait("folder did not load the unfiltered fixture") {
            folder.imageView.currentImage != nil && !folder.imageView.isShowingDraft
        }
        folder.toggleHistogram(nil)
        folder.toggleClipping(nil)
        viewer.toggleClipping(nil)
        let originalHistogram = PhotoHistogram.compute(final)
        try wait("folder fixture must initially contain clipped highlights") {
            originalHistogram?.highlightPercent ?? 0 > 0 && folder.inspect.histogramView.histogram == originalHistogram
        }
        _ = folder.setViewerLUT(.init(asset: asset, lut: imported.lut, intensity: 0.75))
        try wait("folder did not display the matching LUT") { bytes(folder.imageView.lutPreviewImage) == bytes(presented) }
        func inspectionMatches(_ histogram: PhotoHistogram?) -> Bool {
            histogram != nil && viewer.inspect.histogramView.histogram == histogram && folder.inspect.histogramView.histogram == histogram
                && canvas.debugInspectMaskBytes != nil && canvas.debugInspectMaskBytes == folder.imageView.debugInspectMaskBytes
        }
        let gradedHistogram = presented.flatMap(PhotoHistogram.compute)
        try expect(gradedHistogram?.highlightPercent == 0, "LUT fixture did not remove clipped highlights")
        try wait("folder and Photos inspection differ with a visible LUT") { inspectionMatches(gradedHistogram) }
        let gradedMask = canvas.debugInspectMaskBytes
        _ = folder.setViewerLUT(nil)
        let savedPresetName = UUID().uuidString
        defer {
            if let saved = (try? store.loadPresets())?.first(where: { $0.name == savedPresetName }) {
                try? store.removePreset(id: saved.id)
            }
        }
        guard let name = descendants(content).compactMap({ $0 as? NSTextField }).first(where: \.isEditable),
              let save = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                  $0.title == L10n.t("lut.panel.save", "保存预设")
              }) else { throw Failure(description: "missing Save Preset controls") }
        name.stringValue = savedPresetName
        try expect(save.isEnabled && save.sendAction(save.action, to: save.target), "Save Preset was unavailable")
        try expect(close.sendAction(close.action, to: close.target), "the Close Preview action did not run")
        try expect(canvas.lutPreviewImage == nil && canvas.unfilteredDisplayImage === final && previewHUD(in: root) == nil,
                   "Close Preview did not restore the original and remove the indicator")
        try wait("the new preset never appeared") { popup.itemTitles.contains(savedPresetName) }
        let savedPreset = try store.loadPresets().first { $0.name == savedPresetName }
        try expect(savedPreset?.lut == asset && savedPreset?.intensity == 0.75, "Save Preset lost the LUT or strength")
        try expect(popup.indexOfSelectedItem == 0, "saving a preset interfered with closing the preview")
        try wait("turning the LUT off did not restore both viewers’ histogram and clipping mask") {
            inspectionMatches(originalHistogram) && canvas.debugInspectMaskBytes != gradedMask
        }
        popup.selectItem(withTitle: preset.name)
        _ = popup.sendAction(popup.action, to: popup.target)
        viewer.exportAs(nil)
        try expect(details.requests == 1, "an unresolved LUT started an export")
        try checkGrade(final, 0.5)
        guard let owner = panel.windowController as? EpiczLUTPanel else { throw Failure(description: "missing LUT panel owner") }
        let invalid = scratch.appendingPathComponent("invalid.cube")
        try Data("invalid cube".utf8).write(to: invalid)
        owner.importCube(from: invalid)
        try wait("failed import did not report an error") { owner.exportBlockReason != nil && owner.exportBlockReason != L10n.t("lut.panel.working", "正在处理 LUT…") }
        try expect(previewHUD(in: root) == nil && canvas.lutPreviewImage == nil, "a failed LUT import left the earlier preview visible")
        viewer.exportAs(nil)
        try expect(details.requests == 1, "failed LUT exported a different selection")
        popup.selectItem(withTitle: preset.name)
        _ = popup.sendAction(popup.action, to: popup.target)
        strength(0.4)
        viewer.navigateForward(nil)
        request.finish(.image(final, final: true))
        try expect(canvas.unfilteredDisplayImage == nil && canvas.lutPreviewImage == nil && previewHUD(in: root) == nil,
                   "navigation retained stale pixels or their indicator")
        source.mainRequest?.finish(.image(draft, final: true))
        try checkGrade(draft, 0.4)
        strength(0.9)
        source.changed?()
        let revised = FakeAssets(count: 2, size: assetSize, modificationDate: Date(timeIntervalSinceReferenceDate: 5000))
        source.loads.last?.finish([], revised)
        try expect(canvas.lutPreviewImage == nil && canvas.unfilteredDisplayImage == nil, "same-size edit retained the old rendition")
        guard let cmyk = CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceCMYK(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage() else {
            throw Failure(description: "missing unsupported color fixture")
        }
        source.mainRequest?.finish(.image(cmyk, final: false))
        let failureText = L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") + " · " + asset.name
        try wait("unsupported preview did not report its error") {
            descendants(root).contains { ($0 as? NSTextField)?.stringValue == failureText && !$0.isHiddenOrHasHiddenAncestor }
        }
        viewer.exportAs(nil)
        try expect(details.requests == 1, "failed preview started a graded export")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([], revised)
        viewer.exportAs(nil)
        try expect(details.requests == 1, "a same-photo reload forgot its failed preview before the replacement arrived")
        strength(0)
        viewer.exportAs(nil)
        try expect(details.requests == 2 && slider.isEnabled, "zero strength retained a stale failure or discarded the selected filter")
        canvas.onEscape?()
        popup.selectItem(at: 0)
        _ = popup.sendAction(popup.action, to: popup.target)
        viewer.exportAs(nil)
        try expect(details.requests == 3, "Off did not restore ungraded export after render failure")
        canvas.onEscape?()
        popup.selectItem(withTitle: preset.name)
        _ = popup.sendAction(popup.action, to: popup.target)
        source.mainRequest?.finish(.image(cmyk, final: false))
        try wait("could not reproduce the failed grade before upgrading") {
            descendants(root).contains { ($0 as? NSTextField)?.stringValue == failureText && !$0.isHiddenOrHasHiddenAncestor }
        }
        strength(0.9)
        let edited = try image(CGColor(srgbRed: 0.4, green: 0.6, blue: 0.1, alpha: 1), width: draft.width)
        source.mainRequest?.finish(.image(edited, final: true))
        try checkGrade(edited, 0.9)
        viewer.exportAs(nil)
        try expect(details.requests == 4, "a successful final rendition did not restore export")
        canvas.onEscape?()
        strength(0)
        try wait("zero strength did not preserve the original pixels") { bytes(canvas.lutPreviewImage) == bytes(edited) }
        try expect(previewHUD(in: root) == nil, "zero intensity presented an active LUT preview")
        strength(0.6)
        try checkGrade(edited, 0.6)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        viewer.clipboard.pasteboard = board
        try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
            viewer.focusCanvas()
            viewer.copyImage(nil)
        }
        guard let tiff = board.data(forType: .tiff), let copy = CGImageSourceCreateWithData(tiff as CFData, nil) else {
            throw Failure(description: "Copy did not put the saved image on the isolated pasteboard")
        }
        try expect(bytes(CGImageSourceCreateImageAtIndex(copy, 0, nil)) == bytes(edited), "Copy used the visible LUT grade")
        let shareDirectory = scratch.appendingPathComponent("share")
        try FileManager.default.createDirectory(at: shareDirectory, withIntermediateDirectories: false)
        let shareFile = shareDirectory.appendingPathComponent("Saved.png")
        guard let shareEncoder = CGImageDestinationCreateWithURL(shareFile as CFURL, "public.png" as CFString, 1, nil) else {
            throw Failure(description: "missing PNG encoder for share")
        }
        CGImageDestinationAddImage(shareEncoder, edited, nil)
        try expect(CGImageDestinationFinalize(shareEncoder), "cannot write the saved share fixture")
        let savedBytes = try Data(contentsOf: shareFile)
        var sharedBytes: Data?
        viewer.presentShare = { files, _, finish in
            sharedBytes = files.urls.first.flatMap { try? Data(contentsOf: $0) }
            finish()
            return {}
        }
        viewer.shareCurrent(nil)
        details.deliver?(.success(shareFile))
        try expect(details.requests == 5 && sharedBytes == savedBytes, "Share did not hand off the saved rendition")
        try expect(previewHUD(in: root) === hud, "sharing or copying cleared the visible LUT preview")
        source.permission = .denied
        popup.selectItem(at: 0)
        _ = popup.sendAction(popup.action, to: popup.target)
        try wait("revocation did not clear the pending grade and its panel") {
            source.stops == 1 && canvas.unfilteredDisplayImage == nil && canvas.lutPreviewImage == nil && !panel.isVisible
        }
    }
}
#endif
