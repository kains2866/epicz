#if DEBUG
import AppKit
import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO

enum EpiczLUTRenderingSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    static func runViewer(_ viewer: ViewerViewController, in directory: URL) async -> Int32 {
        let checks: [(String, @MainActor () async throws -> Void)] = [
            ("Shift-F and the View menu route to LUT Filters", { try shortcut(viewer, in: directory) }),
            ("a saved Shift-F assignment takes precedence over the new default", legacyShortcut),
            ("Shift-F closes the focused LUT window without reacting to repeats", { try panelShortcut(viewer, in: directory) }),
            ("paging cancels stale work and restores the untouched source", { try await viewerPaging(viewer, in: directory) }),
            ("leaving cleanup resumes a LUT that was rendering on entry", { try await cleanupPreview(viewer, in: directory) }),
            ("viewer grades original pixels before downsampling for display", { try await nonlinearViewerPreview(viewer, in: directory) }),
            ("single and batch exports inherit the viewer LUT", { try await viewerExport(viewer, in: directory) }),
            ("export size estimate distinguishes qualities that round differently", { try await fractionalQualityEstimate(viewer, in: directory) }),
            ("closing the save sheet discards its queued export preview", { try await closeExportSheet(viewer) }),
            ("dismissing batch export discards a pending source preview", { try await closeBatchExport(viewer) }),
            ("closing a viewer clears the displayed LUT and cancels pending work", { try await closedViewerPreview(in: directory) }),
            ("a queued preview releases its owner during a blocked decode", { try await releaseWaitingPreview(in: directory) }),
            ("single and batch export wait for the requested viewer LUT", { try await pendingViewerLUTExport(in: directory) }),
            ("interactive imports reuse verified bytes across windows", { try await interactiveImports(in: directory) }),
        ]
        var failures = 0
        for (name, check) in checks {
            do {
                try await check()
                print("LUTVIEWERTEST ok \(name)")
            } catch {
                failures += 1
                print("LUTVIEWERTEST FAIL \(name): \(error)")
            }
        }
        print("LUTVIEWERTEST summary \(checks.count) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }

    @MainActor
    private static func lutPreviewHUD(in view: NSView) -> NSView? {
        guard !view.isHidden else { return nil }
        if view.identifier?.rawValue == "viewer.lutPreview" { return view }
        return view.subviews.lazy.compactMap { lutPreviewHUD(in: $0) }.first
    }

    @MainActor
    static func verifyPreviewLayout(_ hud: NSView, close: NSButton, in canvas: ZoomableImageView, named name: String) throws {
        let window = try unwrap(canvas.window)
        let content = try unwrap(window.contentView)
        let originalSize = content.bounds.size
        let originalAppearance = window.appearance
        defer {
            window.setContentSize(originalSize)
            window.appearance = originalAppearance
        }
        for width in [640, 920] {
            window.setContentSize(NSSize(width: width, height: 460))
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                let frame = hud.convert(hud.bounds, to: canvas)
                let center = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: content.superview)
                let hit = content.hitTest(center)
                try expect(!frame.isEmpty && canvas.bounds.contains(frame) && (hit === close || hit?.isDescendant(of: close) == true),
                           "the \(name) LUT preview or its button is obscured at \(width) in \(theme) mode")
                try capture(window, named: "\(name)-lut-preview-\(width)-\(theme)")
            }
        }
    }

    @MainActor
    private static func capture(_ window: NSWindow, named name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["EPICZ_LUT_SCREENSHOTS"] else { return }
        if !window.isVisible { window.orderFront(nil) }
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let image = try unwrap(CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                      [.bestResolution, .boundsIgnoreFraming]), "could not capture \(name)")
        let png = try unwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name + ".png"))
    }

    @MainActor
    private static func closedViewerPreview(in directory: URL) async throws {
        let controller = ViewerWindowController()
        let window = try unwrap(controller.window)
        let viewer = try unwrap(controller.contentViewController as? ViewerViewController)
        controller.showWindow(nil)
        defer { if window.isVisible { window.close() } }
        viewer.open(url: try viewerPhotos(in: directory)[0])
        try await waitForPreview("closing test photo did not finish loading") {
            viewer.imageView.unrotatedImage?.width == 64 && !viewer.imageView.isShowingDraft
        }
        let fixture = try fixture(in: directory)
        await (try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.8)))).value
        try expect(lutPreviewHUD(in: viewer.view) != nil, "the rendered LUT did not show its canvas controls")
        let leaving = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.4)))
        viewer.showStartPage()
        await leaving.value
        try expect(leaving.isCancelled && viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil,
                   "the start page retained a preview")
        viewer.open(url: try viewerPhotos(in: directory)[1])
        try await waitForPreview("next photo did not finish loading") {
            viewer.imageView.unrotatedImage != nil && !viewer.imageView.isShowingDraft
        }
        try expect(viewer.imageView.lutPreviewImage == nil, "the new source inherited an old preview")
        await (try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.8)))).value
        let pending = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.5)))
        window.close()
        try expect(pending.isCancelled && viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil,
                   "closing the viewer retained its preview or failed to cancel work")
        await pending.value
        try expect(viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil,
                   "a cancelled LUT reappeared after closing")
    }

    @MainActor
    private static func interactiveImports(in directory: URL) async throws {
        let root = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = EpiczLUTStore(rootDirectory: root.appendingPathComponent("store"))
        let a = EpiczLUTPanel(store: store), b = EpiczLUTPanel(store: store)
        defer { a.close(); b.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = try [a, b].map { descendants(try unwrap($0.window?.contentView)) }
        let buttons = views.flatMap { $0.compactMap { $0 as? NSButton }.filter { $0.title == L10n.t("lut.panel.import", "导入 .cube…") } }
        try await waitForPreview("library unavailable") { buttons.count == 2 && buttons.allSatisfy(\.isEnabled) }
        var choices: [EpiczLUTAsset] = []
        for panel in [a, b] { panel.onChange = { if let asset = $0?.asset { choices.append(asset) } } }
        let source = root.appendingPathComponent("Sun.cube"), other = root.appendingPathComponent("Moon.cube")
        let bytes = cube("0 1 0")
        try bytes.write(to: source)
        try bytes.write(to: other)
        a.importCube(from: source)
        b.importCube(from: other)
        try await waitForPreview("parallel import failed") { choices.count == 2 && buttons.allSatisfy(\.isEnabled) }
        let cubes = store.rootDirectory.appendingPathComponent("Cubes")
        try expect(choices[0] == choices[1] && (try FileManager.default.contentsOfDirectory(atPath: cubes.path)).count == 1,
                   "identical interactive imports allocated two files")
        let first = choices[0]
        let menus = try views.map { try unwrap($0.compactMap { $0 as? NSPopUpButton }.first) }
        let field = try unwrap(views[0].compactMap { $0 as? NSTextField }.first { $0.isEditable })
        func press(_ key: String) throws {
            let button = try unwrap(views[0].compactMap { $0 as? NSButton }.first { $0.title == L10n.t(key, "") })
            try expect(button.isEnabled && button.sendAction(button.action, to: button.target), "preset command disabled")
        }
        field.stringValue = "Morning"
        try press("lut.panel.save")
        try await waitForPreview("saving did not refresh both panels") { menus.allSatisfy { $0.itemTitles.contains("Morning") } && buttons.allSatisfy(\.isEnabled) }
        let saved = try unwrap(store.loadPresets().first)
        field.stringValue = "Evening"
        try press("lut.panel.rename")
        try await waitForPreview("rename did not refresh both panels") { menus.allSatisfy { $0.itemTitles.contains("Evening") } && buttons.allSatisfy(\.isEnabled) }
        try expect(store.loadPresets().map(\.id) == [saved.id], "renaming changed the preset identity")
        let sameName = root.appendingPathComponent(first.name + ".cube")
        try cube("1 1 0").write(to: sameName)
        a.importCube(from: sameName)
        try await waitForPreview("different bytes were ignored") { choices.count == 3 && buttons.allSatisfy(\.isEnabled) }
        try expect(choices[2].name == first.name && choices[2].id != first.id, "same-name imports lost distinct content")
        let second = choices[2]
        func archive(_ remove: Bool, _ asset: EpiczLUTAsset, blocked: Bool = false) async throws {
            a.setArchived(remove, asset: asset)
            try await waitForPreview("asset change never finished") { buttons.allSatisfy(\.isEnabled) }
            try expect(store.archivedAssets().contains(asset) == (remove && !blocked), "asset guard or recovery failed")
        }
        try await archive(true, second, blocked: true)
        a.clearSelection()
        b.clearSelection()
        try await archive(true, first, blocked: true)
        let exports = EpiczExportPresetStore(directory: root)
        try exports.save(EpiczExportPreset(name: "Test", format: .jpeg, quality: 85, options: .saved,
                                          lut: .init(assetID: second.id, assetName: second.name, intensity: 0.4)))
        try await archive(true, second, blocked: true)
        try exports.delete(named: "Test")
        let snapshot = try store.cubeData(second)
        try await archive(true, second)
        try expect(menus.allSatisfy { $0.itemTitles.filter { $0 == first.name }.count == 1 }, "peer retained archived item")
        try expect(store.cubeData(second) == snapshot && (try Data(contentsOf: sameName)) == snapshot, "archive lost recipe or source bytes")
        try await archive(false, second)
        try expect(menus.allSatisfy { Set($0.itemTitles.filter { $0.hasPrefix(first.name + " · ") }).count == 2 }, "peer did not restore the asset")
        try await archive(true, second)
        b.importCube(from: sameName)
        try await waitForPreview("reimport failed to restore same UUID") { choices.count == 4 && choices.last == second && buttons.allSatisfy(\.isEnabled) }
        let broken = cubes.appendingPathComponent("\(first.id.uuidString).cube")
        try Data("bad".utf8).write(to: broken)
        try bytes.write(to: source)
        let legacy = try store.importCube(from: source).asset
        let preset = try store.savePreset(named: "Legacy", lut: legacy, intensity: 1)
        b.importCube(from: source)
        try await waitForPreview("legacy import did not complete") { choices.count == 5 }
        try expect(choices.last == legacy && (try store.loadPresets()).contains(preset) && (try Data(contentsOf: broken)) == Data("bad".utf8),
                   "import reused corrupt data or rewrote an old ID")
    }

    @MainActor
    private static func pendingViewerLUTExport(in directory: URL) async throws {
        let store = try EpiczLUTStore.applicationSupport()
        let root = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        func addPreset(_ name: String, sample: String) throws -> EpiczLUTPreset {
            let source = root.appendingPathComponent("\(name).cube")
            try cube(sample).write(to: source)
            return try store.savePreset(named: name, lut: store.importCube(from: source).asset, intensity: 1)
        }
        let first = try addPreset("First \(UUID())", sample: "1 0 0")
        let missing = try addPreset("Missing \(UUID())", sample: "0 1 0")
        let next = try addPreset("Next \(UUID())", sample: "0 0 1")
        let managed = store.rootDirectory.appendingPathComponent("Cubes", isDirectory: true)
        defer {
            for preset in [first, missing, next] {
                try? store.removePreset(id: preset.id)
                try? FileManager.default.removeItem(at: managed.appendingPathComponent("\(preset.lut.id.uuidString).cube"))
            }
        }
        try FileManager.default.removeItem(at: managed.appendingPathComponent("\(missing.lut.id.uuidString).cube"))

        let controller = ViewerWindowController()
        let window = try unwrap(controller.window)
        let viewer = try unwrap(controller.contentViewController as? ViewerViewController)
        controller.showWindow(nil)
        defer { if window.isVisible { window.close() } }
        let photos = try viewerPhotos(in: root)
        viewer.open(url: photos[0])
        try await waitForPreview("export test photo did not load") {
            viewer.imageView.unrotatedImage?.width == 64 && !viewer.imageView.isShowingDraft
        }
        viewer.toggleLUTPanel(nil)
        let panel = try unwrap(window.childWindows?.first { $0.windowController is EpiczLUTPanel })
        let content = try unwrap(panel.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let popup = try unwrap(descendants(content).compactMap { $0 as? NSPopUpButton }.first)
        try await waitForPreview("viewer LUT presets did not populate") { popup.itemTitles.contains(next.name) }
        func choose(_ name: String) throws {
            try expect(popup.itemTitles.contains(name), "viewer LUT selector is missing \(name)")
            popup.selectItem(withTitle: name)
            try expect(popup.sendAction(popup.action, to: popup.target), "viewer LUT selector action did not run")
        }
        func dismissSavePanel() async throws {
            guard viewer.exportAccessory != nil else { return }
            try await waitForPreview("save sheet did not attach") { window.attachedSheet is NSSavePanel }
            try unwrap(window.attachedSheet as? NSSavePanel).cancel(nil)
            try await waitForPreview("save sheet did not dismiss") { viewer.exportAccessory == nil }
        }

        let oldBatchHandler = BatchExportUI.debugBatchHandler
        defer { BatchExportUI.debugBatchHandler = oldBatchHandler }
        var batch: BatchAccessory?
        BatchExportUI.debugBatchHandler = { _, _, accessory in batch = accessory; return nil }
        var failures: [String] = []
        let waiting = L10n.t("lut.panel.working", "正在处理 LUT…")
        let loadFailed = L10n.f("lut.panel.error.load", "无法载入“%@”。请重新导入原始 .cube 文件，并重新保存相关预设。", missing.lut.name)
        func expectBlocked(single: Bool, reason: String, phase: String) {
            batch = nil
            viewer.exportAs(nil)
            let opened = single ? viewer.exportAccessory != nil : batch != nil
            if opened || viewer.debugFlashText != reason { failures.append("\(phase) \(single ? "single" : "batch")") }
        }

        try expect(viewer.exportableTargets().count == 1, "single export fixture has multiple selected photos")
        try choose(first.name)
        expectBlocked(single: true, reason: waiting, phase: "loading from Off")
        try await dismissSavePanel()
        try await waitForPreview("the first LUT did not render") { viewer.imageView.lutPreviewImage != nil }

        viewer.selectAll(nil)
        try expect(viewer.exportableTargets().count == 2, "batch export fixture did not select both photos")
        try choose(missing.name)
        expectBlocked(single: false, reason: waiting, phase: "switching from a valid LUT")
        try await waitForPreview("missing LUT load did not report failure") {
            descendants(content).contains { ($0 as? NSTextField)?.stringValue == loadFailed }
        }
        try expect(viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil,
                   "a failed LUT selection retained an earlier grade")
        panel.close()
        expectBlocked(single: false, reason: loadFailed, phase: "failed selection with panel closed")

        viewer.open(url: photos[0])
        try expect(viewer.exportableTargets().count == 1, "could not restore a single selected photo")
        expectBlocked(single: true, reason: loadFailed, phase: "failed selection after reopening the photo")
        try await dismissSavePanel()

        viewer.toggleLUTPanel(nil)
        try choose(next.name)
        try await waitForPreview("the replacement LUT did not render") {
            guard let image = viewer.imageView.lutPreviewImage else { return false }
            return (try? pixelBytes(image)) == [0, 0, 255, 255]
        }
        viewer.selectAll(nil)
        batch = nil
        viewer.exportAs(nil)
        let recovered = try unwrap(batch, "a successful replacement did not re-enable batch export")
        let token = EpiczExportLUTToken.encode(.init(assetID: next.lut.id, assetName: next.lut.name, intensity: 1))
        try await waitForPreview("batch did not receive the newly selected LUT") { recovered.options.options.effect == token }

        viewer.open(url: photos[0])
        try choose(L10n.t("lut.panel.off", "关闭"))
        viewer.exportAs(nil)
        try expect(try unwrap(viewer.exportAccessory, "Off did not re-enable single export").options.options.effect == nil,
                   "Off inherited an earlier viewer LUT")
        try await dismissSavePanel()

        let lutPanel = try unwrap(panel.windowController as? EpiczLUTPanel)
        let invalidCube = root.appendingPathComponent("Invalid.cube")
        try Data("# missing LUT data\n".utf8).write(to: invalidCube)
        lutPanel.importCube(from: invalidCube)
        expectBlocked(single: true, reason: waiting, phase: "importing an automatically selected LUT")
        try await dismissSavePanel()
        let importFailed = L10n.f("lut.panel.error.format", "无法解析“%@”。请重新导出有效的 UTF-8 3D .cube 文件。", invalidCube.lastPathComponent)
        try await waitForPreview("invalid LUT import did not report failure") {
            descendants(content).contains { ($0 as? NSTextField)?.stringValue == importFailed }
        }
        expectBlocked(single: true, reason: importFailed, phase: "failed LUT import")
        try await dismissSavePanel()
        try choose(L10n.t("lut.panel.off", "关闭"))
        viewer.exportAs(nil)
        try expect(viewer.exportAccessory != nil, "Off did not clear the failed import")
        try await dismissSavePanel()
        try expect(failures.isEmpty, "export did not block and explain: \(failures.joined(separator: ", "))")

        let supplied = EpiczLUTPanel.Selection(asset: next.lut, lut: try store.load(next.lut), intensity: 0.75)
        let slider = try unwrap(descendants(content).compactMap { $0 as? NSSlider }.first)
        let originalChange = lutPanel.onChange
        var changes = 0
        lutPanel.onChange = { changes += 1; originalChange?($0) }
        try choose(first.name)
        lutPanel.showSelection(supplied)
        try expect(lutPanel.exportBlockReason == nil && slider.isEnabled, "supplied selection remained blocked by the previous load")
        try choose(missing.name)
        panel.close()
        viewer.toggleLUTPanel(nil)
        lutPanel.onChange = { changes += 1; originalChange?($0) }
        lutPanel.showSelection(supplied)
        let imported = root.appendingPathComponent("Deferred.cube")
        try cube("1 1 0").write(to: imported)
        let importButton = try unwrap(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == L10n.t("lut.panel.import", "导入 .cube…") })
        try await waitForPreview("library did not reopen") { importButton.isEnabled }
        lutPanel.importCube(from: imported)
        lutPanel.showSelection(supplied)
        try await waitForPreview("superseded import did not populate the library") { importButton.isEnabled && popup.itemTitles.contains("Deferred") }
        lutPanel.importCube(from: invalidCube)
        lutPanel.showSelection(supplied)
        try await waitForPreview("superseded failed import did not finish") { importButton.isEnabled && viewer.imageView.lutPreviewImage != nil }
        try expect(changes == 4 && popup.title == next.lut.name && slider.doubleValue == 0.75 && lutPanel.exportBlockReason == nil
                   && !descendants(content).contains { ($0 as? NSTextField)?.stringValue == importFailed }, "stale work overwrote the supplied filter or error state")
        viewer.selectAll(nil)
        batch = nil
        viewer.exportAs(nil)
        try await waitForPreview("supplied selection did not reach export") { batch?.options.selectedLUT == supplied.exportReference }
    }

    @MainActor
    private static func shortcut(_ viewer: ViewerViewController, in directory: URL) throws {
        let window = try unwrap(viewer.view.window)
        let event = try shiftF(window.windowNumber)
        try expect(Shortcuts.action(for: event)?.rawValue == "lutPanel", "Shift-F is not routed to LUT Filters")
        let selector = NSSelectorFromString("toggleLUTPanel:")
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        try expect(menus.contains { $0.items.contains { $0.action == selector } }, "View menu has no LUT Filters action")
        let files = try viewerPhotos(in: directory)
        viewer.open(url: files[0])
        viewer.imageView.keyDown(with: event)
        let panel = try unwrap(window.childWindows?.first { $0.windowController is EpiczLUTPanel })
        try expect(panel.isVisible, "Shift-F did not show the viewer's LUT panel")
        viewer.imageView.keyDown(with: try shiftF(window.windowNumber, repeat: true))
        try expect(panel.isVisible, "key repeat toggled the panel")
        viewer.imageView.keyDown(with: event)
        try expect(!panel.isVisible, "second Shift-F did not close the panel")
    }

    @MainActor
    private static func legacyShortcut() throws {
        let previous = Shortcuts.combo(for: .histogram)
        defer { Shortcuts.set(previous, for: .histogram) }
        let shiftF = KeyCombo(keyCode: 3, mods: .shift, chars: "f")
        Shortcuts.set(shiftF, for: .histogram)
        try expect(Shortcuts.owner(of: shiftF) == .histogram, "the existing shortcut lost Shift-F")
        try expect(Shortcuts.combo(for: .lutPanel) == nil && Shortcuts.owner(of: shiftF, excluding: .histogram) == nil,
                   "LUT settings still claim the occupied default")
        Shortcuts.set(nil, for: .histogram)
        try expect(Shortcuts.combo(for: .lutPanel) == shiftF, "the LUT default did not return after Shift-F was freed")
    }

    @MainActor
    private static func panelShortcut(_ viewer: ViewerViewController, in directory: URL) throws {
        let window = try unwrap(viewer.view.window)
        viewer.open(url: try viewerPhotos(in: directory)[0])
        viewer.imageView.keyDown(with: try shiftF(window.windowNumber))
        let panel = try unwrap(window.childWindows?.first { $0.windowController is EpiczLUTPanel })
        defer { if panel.isVisible { panel.close() } }
        panel.makeFirstResponder(nil)
        panel.sendEvent(try shiftF(panel.windowNumber, repeat: true))
        try expect(panel.isVisible, "key repeat closed the focused LUT panel")
        panel.sendEvent(try shiftF(panel.windowNumber))
        try expect(!panel.isVisible, "Shift-F was ignored inside the LUT panel")
    }

    @MainActor
    private static func viewerPaging(_ viewer: ViewerViewController, in directory: URL) async throws {
        let files = try viewerPhotos(in: directory)
        let originalBytes = try Data(contentsOf: files[0])
        let fixture = try fixture(in: directory)
        let previous = viewer.imageView.unrotatedImage
        viewer.open(url: files[0])
        try await waitForPreview("first photo did not finish loading") {
            viewer.folder.current?.url.lastPathComponent == files[0].lastPathComponent
                && viewer.imageView.unrotatedImage?.width == 64 && viewer.imageView.unrotatedImage !== previous
                && !viewer.imageView.isShowingDraft
        }
        let first = try unwrap(viewer.imageView.unrotatedImage)
        let initial = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.5)))
        await initial.value
        let preview = try unwrap(viewer.imageView.lutPreviewImage)
        let hud = try unwrap(lutPreviewHUD(in: viewer.view), "the rendered photo has no LUT preview indicator")
        try expect(viewer.imageView.unrotatedImage === first && viewer.imageView.debugImage === first,
                   "applying LUT replaced the viewer's source pixels")
        try expect(try pixelBytes(preview) != pixelBytes(first), "viewer pixels did not change")

        viewer.imageView.rotate(clockwise: 1)
        try await waitForPreview("rotation did not rerender the LUT") { viewer.imageView.lutPreviewImage?.width == 32 }
        try expect(viewer.imageView.unrotatedImage === first && viewer.imageView.rotationTurns == 1,
                   "the LUT lost the viewer's rotation or original image")
        viewer.imageView.resetRotation()
        let stale = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.25)))
        let secondIndex = try unwrap(viewer.folder.items.firstIndex { $0.url.lastPathComponent == files[1].lastPathComponent })
        viewer.goTo(secondIndex)
        try expect(stale.isCancelled, "paging did not cancel the outstanding LUT render")
        try expect(viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil,
                   "paging retained the previous LUT image or indicator")
        await stale.value
        try await waitForPreview("second photo did not display its own LUT preview") {
            viewer.folder.current?.url.lastPathComponent == files[1].lastPathComponent && viewer.imageView.lutPreviewImage?.width == 80
        }
        let second = try unwrap(viewer.imageView.unrotatedImage)
        let secondPreview = try unwrap(viewer.imageView.lutPreviewImage)
        let secondOriginal = try unwrap(ImageLoader.decodedFull(url: files[1]))
        let expected = try fixture.lut.render(secondOriginal, intensity: 0.25)
        try expect(try pixelBytes(secondPreview) == pixelBytes(expected), "paging displayed stale or cumulatively filtered pixels")

        try expect(lutPreviewHUD(in: viewer.view) === hud, "the second photo did not display the shared LUT controls")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let closeTitle = L10n.t("lut.preview.close", "关闭预览")
        let close = try unwrap(descendants(hud).compactMap { $0 as? NSButton }.first { $0.title == closeTitle },
                               "the LUT indicator has no Close Preview button")
        try verifyPreviewLayout(hud, close: close, in: viewer.imageView, named: "folder")
        let pending = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 1)))
        try expect(close.sendAction(close.action, to: close.target), "the Close Preview action did not run")
        try expect(pending.isCancelled && viewer.imageView.lutPreviewImage == nil && viewer.imageView.unrotatedImage === second,
                   "closing the LUT preview did not immediately restore the original")
        await pending.value
        let currentBytes = try Data(contentsOf: files[0])
        try expect(viewer.imageView.lutPreviewImage == nil && lutPreviewHUD(in: viewer.view) == nil && currentBytes == originalBytes,
                   "a cancelled render reappeared or changed the original file")
        try expect(viewer.setViewerLUT(fixture.selection(intensity: 0)) == nil, "zero strength launched a render")
        try expect(lutPreviewHUD(in: viewer.view) == nil, "zero intensity presented an active LUT preview")
        viewer.setViewerLUT(nil)
    }

    @MainActor
    private static func viewerExport(_ viewer: ViewerViewController, in directory: URL) async throws {
        let files = try viewerPhotos(in: directory)
        let fixture = try fixture(in: directory)
        let window = try unwrap(viewer.view.window)
        let previous = viewer.imageView.unrotatedImage
        viewer.open(url: files[0])
        try await waitForPreview("export source did not finish loading") {
            viewer.folder.current?.url.lastPathComponent == files[0].lastPathComponent
                && viewer.imageView.unrotatedImage?.width == 64 && viewer.imageView.unrotatedImage !== previous
                && !viewer.imageView.isShowingDraft
        }
        let task = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.625)))
        await task.value
        defer { viewer.setViewerLUT(nil) }
        let oldStore = EpiczExportPresetUI.debugLUTStore
        EpiczExportPresetUI.debugLUTStore = { fixture.store }
        defer { EpiczExportPresetUI.debugLUTStore = oldStore }

        let command = NSMenuItem(title: "", action: #selector(viewer.exportAs(_:)), keyEquivalent: "")
        let copyTitle = L10n.t("menu.exportCopy", "导出副本…")
        try expect(viewer.validateMenuItem(command) && command.title == copyTitle, "the file command did not identify the export as a copy")
        let hidden = fixture.managed.appendingPathExtension("hidden")
        try FileManager.default.moveItem(at: fixture.managed, to: hidden)
        viewer.setViewerLUT(fixture.selection(intensity: 0))
        try expect(viewer.activeExportLUT == nil, "zero strength retained the export reference")
        viewer.exportAs(nil)
        let inactive = try unwrap(viewer.exportAccessory, "zero intensity blocked export")
        try await waitForPreview("zero intensity export sheet did not attach") { window.attachedSheet is NSSavePanel }
        try inactive.validateConfirmation()
        try expect(inactive.options.selectedLUT == nil && inactive.options.options.effect == nil,
                   "zero intensity inherited a missing managed LUT")
        (window.attachedSheet as? NSSavePanel)?.cancel(nil)
        try await waitForPreview("zero intensity save panel did not dismiss") { viewer.exportAccessory == nil }
        try FileManager.default.moveItem(at: hidden, to: fixture.managed)
        await (try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.625)))).value
        viewer.exportAs(nil)
        let accessory = try unwrap(viewer.exportAccessory, "single export accessory did not open")
        try await waitForPreview("save panel did not attach") { window.attachedSheet is NSSavePanel }
        let panel = try unwrap(window.attachedSheet as? NSSavePanel, "save panel vanished")
        try expect(panel.title == copyTitle && panel.message.contains(L10n.t("exp.copy.lutHint", "可在 LUT 菜单中更改或移除副本的滤镜。")),
                   "the save panel did not explain the export copy and its filter option")
        defer {
            if panel.sheetParent != nil { panel.cancel(nil) }
        }
        try await waitForPreview("single export did not validate the inherited LUT") {
            accessory.options.selectedLUT?.assetID == fixture.asset.id
        }
        try accessory.validateConfirmation()
        let options = accessory.options.options
        var limited = options
        limited.maxLongEdge = nil
        limited.maxBytes = 52_428
        accessory.popup.selectItem(withTitle: "JPEG")
        accessory.options.isPNG = false
        accessory.options.apply(limited, lut: accessory.options.selectedLUT)
        try await waitForPreview("single export did not preview the inherited LUT with a byte limit") {
            accessory.preview.debugOutputSize?.w == 64
        }
        accessory.options.selectLUT(nil)
        try expect(accessory.options.options.effect == nil && viewer.imageView.lutPreviewImage != nil,
                   "changing the export LUT also changed the viewer")
        panel.cancel(nil)
        try await waitForPreview("the save panel did not dismiss") { viewer.exportAccessory == nil }
        try expect(options.effect == fixture.token(0.625), "the single export lost the active LUT or intensity")
        try await verifyFolderExportHUD(viewer, source: files[0], in: directory)
        let original = try unwrap(ImageLoader.decodedFull(url: files[0]), "export source could not be decoded")
        let preview = try unwrap(viewer.imageView.lutPreviewImage)
        let output = try unwrap(ImageExporter.encode(original, source: nil, uti: "public.png", quality: 85,
                                                      options: options, lutStore: fixture.store))
        let source = try unwrap(CGImageSourceCreateWithData(output.data as CFData, nil))
        let decoded = try unwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try expect(try pixelBytes(decoded) == pixelBytes(preview), "exported pixels differ from viewer preview")

        let oldHandler = BatchExportUI.debugBatchHandler
        defer { BatchExportUI.debugBatchHandler = oldHandler }
        var batchAccessory: BatchAccessory?
        BatchExportUI.debugBatchHandler = { _, _, accessory in
            batchAccessory = accessory
            return nil
        }
        viewer.selectAll(nil)
        viewer.exportAs(nil)
        let batch = try unwrap(batchAccessory, "batch export accessory did not open")
        batch.preview.resume()
        try await waitForPreview("batch export did not validate the inherited LUT") {
            batch.options.selectedLUT?.assetID == fixture.asset.id
        }
        try expect(try batch.confirmedSettings().options.effect == options.effect,
                   "batch export did not inherit the same LUT")
        batch.popup.selectItem(withTitle: "JPEG")
        batch.options.isPNG = false
        batch.options.apply(limited, lut: batch.options.selectedLUT)
        try await waitForPreview("batch export did not preview the inherited LUT with a byte limit") {
            batch.preview.debugOutputSize?.w == 64
        }
    }

    @MainActor
    private static func verifyFolderExportHUD(_ viewer: ViewerViewController, source: URL, in directory: URL) async throws {
        let window = try unwrap(viewer.view.window)
        let content = try unwrap(window.contentView)
        let originalSize = content.bounds.size
        let originalAppearance = window.appearance
        defer {
            window.setContentSize(originalSize)
            window.appearance = originalAppearance
        }
        let destination = directory.appendingPathComponent("HUD-Copy.png")
        let originalSizeInBytes = Int64(try Data(contentsOf: source).count)
        viewer.runExport(sourceURL: source, turns: 0, destURL: destination, uti: "public.png", quality: 1,
                         options: ExportOptions(), currentBytes: originalSizeInBytes) { message in
            viewer.flash(message, seconds: 4)
        }
        try await waitForPreview("the export did not display its result") {
            viewer.debugLastFlash.contains(destination.lastPathComponent)
        }
        try expect(FileManager.default.fileExists(atPath: destination.path), "the export did not create its copy")
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let hud = try unwrap(lutPreviewHUD(in: content), "export dismissed the LUT preview")
        let result = try unwrap(descendants(content).compactMap { $0 as? ViewerMessageHUD }.first {
            $0.message.stringValue == viewer.debugLastFlash && !$0.isHiddenOrHasHiddenAncestor
        }, "the export result is not visible")
        let close = try unwrap(descendants(hud).compactMap { $0 as? NSButton }.first, "missing Close Preview")
        window.setContentSize(NSSize(width: 640, height: 460))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded()
            let previewFrame = hud.convert(hud.bounds, to: content)
            let resultFrame = result.convert(result.bounds, to: content)
            let closePoint = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: content.superview)
            let hit = content.hitTest(closePoint)
            try expect(!result.isHiddenOrHasHiddenAncestor && content.bounds.contains(resultFrame) && !resultFrame.isEmpty
                       && content.bounds.contains(previewFrame) && !previewFrame.intersects(resultFrame)
                       && (hit === close || hit?.isDescendant(of: close) == true),
                       "native export result \(resultFrame) covers the LUT preview \(previewFrame) in \(appearance.rawValue)")
            print("LUTVIEWERTEST ok \(appearance.rawValue) export result=\(resultFrame) preview=\(previewFrame) closeHit=true")
        }
    }

    @MainActor
    private static func fractionalQualityEstimate(_ viewer: ViewerViewController, in directory: URL) async throws {
        let width = 512
        let height = 512
        var seed: UInt32 = 17
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { (samples: UnsafeMutableRawBufferPointer) in
            for offset in stride(from: 0, to: samples.count, by: 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let gray = UInt8(seed >> 24)
                samples[offset] = gray
                samples[offset + 1] = gray
                samples[offset + 2] = gray
                samples[offset + 3] = 255
            }
        }
        let profile = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try unwrap(CGDataProvider(data: pixels as CFData))
        let image = try unwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: width * 4, space: profile,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let source = directory.appendingPathComponent("estimate-\(UUID().uuidString).png")
        _ = try unwrap(ImageExporter.write(image, to: source, uti: "public.png", quality: 1))
        let defaults = UserDefaults.standard
        let originalFormat = defaults.object(forKey: "export.format")
        defer { defaults.set(originalFormat, forKey: "export.format") }
        defaults.set(0, forKey: "export.format")
        viewer.open(url: source)
        try await waitForPreview("estimate fixture did not load") {
            viewer.folder.current?.url == source && viewer.imageView.unrotatedImage?.width == width
                && !viewer.imageView.isShowingDraft
        }
        viewer.exportAs(nil)
        let accessory = try unwrap(viewer.exportAccessory)
        let window = try unwrap(viewer.view.window)
        defer { (window.attachedSheet as? NSSavePanel)?.cancel(nil) }
        try await waitForPreview("estimate save panel did not attach") { window.attachedSheet is NSSavePanel }
        accessory.options.debugSet(long: width, megabytes: 10, srgb: false, strip: false)
        let options = accessory.options.options
        let full = try unwrap(ImageLoader.decodedFull(url: source))
        let low = try unwrap(ImageExporter.encode(full, source: source, uti: "public.jpeg", quality: 85.1, options: options))
        let high = try unwrap(ImageExporter.encode(full, source: source, uti: "public.jpeg", quality: 85.9, options: options))
        try expect(low.quality == 85 && high.quality == 86 && low.data.count != high.data.count,
                   "fixture did not yield distinct encoded qualities and sizes")
        func expected(_ outcome: ImageExporter.Outcome) -> String {
            let bytes = ByteCountFormatter.string(fromByteCount: Int64(outcome.data.count), countStyle: .file)
            return L10n.f("exp.estimateTuned", "预计大小： %1$@（质量 %2$d，长边 %3$d 像素）",
                          bytes, outcome.quality, max(outcome.width, outcome.height))
        }
        accessory.slider.doubleValue = 85.1
        accessory.slider.sendAction(accessory.slider.action, to: accessory.slider.target)
        try await waitForPreview("estimate for quality 85.1 did not match encoding") {
            accessory.estimateLabel.stringValue == expected(low)
        }
        accessory.slider.doubleValue = 85.9
        accessory.slider.sendAction(accessory.slider.action, to: accessory.slider.target)
        try await waitForPreview("estimate for quality 85.9 reused the rounded-down 85.1 result") {
            accessory.estimateLabel.stringValue == expected(high)
        }
        accessory.slider.doubleValue = 85.1
        accessory.slider.sendAction(accessory.slider.action, to: accessory.slider.target)
        try await waitForPreview("estimate did not return to the cached 85.1 result") {
            accessory.estimateLabel.stringValue == expected(low)
        }
    }

    @MainActor
    private static func closeExportSheet(_ viewer: ViewerViewController) async throws {
        let window = try unwrap(viewer.view.window)
        viewer.open(url: try unwrap(viewer.folder.current?.url))
        viewer.exportAs(nil)
        let pane = try unwrap(viewer.exportAccessory?.preview)
        defer { (window.attachedSheet as? NSSavePanel)?.cancel(nil) }
        try await waitForPreview { window.attachedSheet is NSSavePanel && pane.deliveredCount > 0 }
        let baseline = pane.deliveredCount
        let drops = pane.droppedCount
        let gate = PreviewGate()
        defer { gate.resume.signal() }
        pane.renderHook = gate.pause
        pane.render(force: true)
        try await waitForPreview("save preview did not reach the gate") { gate.started.isSet }
        try unwrap(window.attachedSheet as? NSSavePanel).cancel(nil)
        try await waitForPreview("save sheet did not dismiss") { viewer.exportAccessory == nil }
        gate.resume.signal()
        try await waitForPreview { pane.deliveredCount > baseline || pane.droppedCount > drops }
        try expect(pane.deliveredCount == baseline, "the dismissed save sheet delivered a stale preview")
    }

    @MainActor
    private static func closeBatchExport(_ viewer: ViewerViewController) async throws {
        let window = try unwrap(viewer.view.window)
        let source = try unwrap(viewer.folder.current?.url)
        let saved = BatchExportUI.debugBatchHandler
        defer { BatchExportUI.debugBatchHandler = saved }
        var pending: ExportPreviewPane?
        BatchExportUI.debugBatchHandler = { _, _, accessory in
            pending = accessory.preview
            return nil
        }
        BatchExportUI.promptAndRun(urls: [source], picked: true, mode: .export, in: window,
                                   setProcessing: { _ in })
        let pane = try unwrap(pending)
        try await waitForPreview { pane.debugIsIdle }
        try expect(!pane.debugBaseReady && pane.deliveredCount == 0, "the dismissed batch panel rendered its pending source")
        pane.resume()
        try await waitForPreview("the reopened batch panel did not restart its source preview") {
            pane.debugBaseReady && pane.deliveredCount == 1
        }
    }

    @MainActor
    private static func cleanupPreview(_ viewer: ViewerViewController, in directory: URL) async throws {
        let files = try viewerPhotos(in: directory)
        let fixture = try fixture(in: directory)
        let previous = viewer.imageView.unrotatedImage
        viewer.open(url: files[0])
        try await waitForPreview("cleanup test photo did not load") {
            viewer.folder.current?.url.lastPathComponent == files[0].lastPathComponent
                && viewer.imageView.unrotatedImage?.width == 64 && viewer.imageView.unrotatedImage !== previous
                && !viewer.imageView.isShowingDraft
        }
        defer { viewer.setViewerLUT(nil) }
        let task = try unwrap(viewer.setViewerLUT(fixture.selection(intensity: 0.75)))
        viewer.toggleCleanup(nil)
        let cleanup = try unwrap(viewer.cleanup)
        let window = try unwrap(cleanup.window)
        try expect(window !== viewer.view.window && window.isVisible, "cleanup did not open independently")
        await task.value
        try expect(viewer.imageView.lutPreviewImage == nil, "a LUT render reached the viewer during cleanup")
        viewer.toggleCleanup(nil)
        try expect(viewer.cleanup === cleanup, "the repeated command replaced the cleanup session")
        cleanup.finish(nil)
        try expect(viewer.cleanup == nil && !window.isVisible, "cleanup did not detach on close")
        try await waitForPreview("leaving cleanup did not restore the selected LUT") { viewer.imageView.lutPreviewImage != nil }
        try expect(task.isCancelled, "entering cleanup did not cancel the pending render")
    }

    @MainActor
    private static func nonlinearViewerPreview(_ viewer: ViewerViewController, in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let contrastRow = String(repeating: "0 0 0\n", count: 14) + String(repeating: "1 1 1\n", count: 3)
        let contrast = Data(("LUT_3D_SIZE 17\n" + String(repeating: contrastRow, count: 17 * 17)).utf8)
        try contrast.write(to: fixture.managed, options: .atomic)
        let selection = EpiczLUTPanel.Selection(asset: fixture.asset, lut: try fixture.store.load(fixture.asset), intensity: 1)
        let photos = fixture.store.rootDirectory.deletingLastPathComponent().appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let source = photos.appendingPathComponent("Stripes.png")
        let stripe = Data([0, 0, 0, 255, 255, 255, 255, 255])
        var pixels = Data()
        for _ in 0..<(512 * 64 / 2) { pixels.append(stripe) }
        let space = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try unwrap(CGDataProvider(data: pixels as CFData))
        let stripes = try unwrap(CGImage(width: 512, height: 64, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: 512 * 4, space: space,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        _ = try unwrap(ImageExporter.write(stripes, to: source, uti: "public.png", quality: 1))
        viewer.open(url: source)
        try await waitForPreview("striped photo did not load") {
            viewer.folder.current?.url.lastPathComponent == source.lastPathComponent && !viewer.imageView.isShowingDraft
                && viewer.imageView.unrotatedImage?.width == 512
        }
        let original = try unwrap(ImageLoader.decodedFull(url: source), "striped source could not be decoded")
        let reduced = try unwrap(ImageExporter.scaled(original, longEdge: 64), "striped source could not be downsampled")
        let onNeedsDetail = viewer.imageView.onNeedsDetail
        viewer.imageView.onNeedsDetail = nil
        defer { viewer.imageView.onNeedsDetail = onNeedsDetail }
        viewer.adoptDisplay(reduced, logicalSize: CGSize(width: 512, height: 64), resetToFit: true, isNew: false)
        defer { viewer.setViewerLUT(nil) }
        let task = try unwrap(viewer.setViewerLUT(selection), "viewer did not request a LUT render for the striped source")
        await task.value
        let actual = try unwrap(viewer.imageView.lutPreviewImage, "viewer did not finish a LUT render for the striped source")
        let encoded = try unwrap(ImageExporter.encode(original, source: source, uti: "public.png", quality: 85,
                                                       options: ExportOptions(keepMetadata: false, effect: fixture.token(1)),
                                                       lutStore: fixture.store), "full-resolution PNG encoding failed")
        let png = try unwrap(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let exported = try unwrap(CGImageSourceCreateImageAtIndex(png, 0, nil))
        let expected = try unwrap(ImageExporter.scaled(exported, longEdge: 64))
        let ungradedReduction = try selection.lut.render(reduced, intensity: 1)
        try expect(try pixelBytes(ungradedReduction) != pixelBytes(expected), "fixture does not expose grading order")
        try expect(actual.width == expected.width && actual.height == expected.height, "viewer retained the full LUT output")
        try expect(try pixelBytes(actual) == pixelBytes(expected), "viewer graded the already-downsampled pixels")
    }

    private static func viewerPhotos(in directory: URL) throws -> [URL] {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        return try [64, 80].map { width in
            let context = try unwrap(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: space,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: 0.2, green: CGFloat(width) / 100, blue: 0.6, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: 32))
            let file = folder.appendingPathComponent("\(width).png")
            _ = try unwrap(ImageExporter.write(try unwrap(context.makeImage()), to: file, uti: "public.png", quality: 1))
            return file
        }
    }

    private static func shiftF(_ windowNumber: Int, repeat isRepeat: Bool = false) throws -> NSEvent {
        try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift],
                                   timestamp: 0, windowNumber: windowNumber, context: nil,
                                   characters: "F", charactersIgnoringModifiers: "F", isARepeat: isRepeat, keyCode: 3))
    }

    @MainActor
    static func run(in directory: URL) async -> Int32 {
        let checks: [(String, @MainActor () async throws -> Void)] = [
            ("preview and export match at fractional strength and preserve Display P3", {
                try await parity(in: directory)
            }),
            ("export throws for invalid tokens, missing assets and corrupt cubes", {
                try exportErrors(in: directory)
            }),
            ("export cache tracks mtime, replacement and store identity", {
                try cacheInvalidation(in: directory)
            }),
            ("cache hits still validate managed paths", { try cachedPathValidation(in: directory) }),
            ("concurrent exports use the correct strength", { try await concurrentExports(in: directory) }),
            ("preview supersedes queued requests, supports cancellation and reports errors", {
                try await previewRequests(in: directory)
            }),
            ("another viewer can render while a cancelled synchronous decode is still blocked", {
                try await independentViewerDecodes(in: directory)
            }),
            ("viewer requests release decoded source pixels after rendering", {
                try await releaseViewerSource(in: directory)
            }),
            ("sixty slider changes share a bounded source and deliver the final strength", {
                try await sliderBurst(in: directory)
            }),
            ("tiled viewer matches export across tile boundaries, EXIF rotation and crop", {
                try await tiledViewerParity(in: directory)
            }),
            ("a tiled 16-bit preview preserves its profile, precision and transparency", {
                try await deepViewerParity(in: directory)
            }),
            ("a missing LUT blocks single and batch exports", { try missingExport(in: directory) }),
            ("a batch export reports the reason a LUT failed", { try batchLUTError(in: directory) }),
            ("the export pane clears stale pixels and retries a restored LUT", {
                try await missingExportPreview(in: directory)
            }),
            ("the export pane applies a nonlinear LUT before downsampling for display", {
                try await sizedPreview(in: directory)
            }),
            ("the LUT export pane matches pixels after a byte-limit resize", {
                try await byteLimitedPreview(in: directory)
            }),
            ("changing options discards the old preview before the replacement debounce", {
                try await changingExportOptions(in: directory)
            }),
            ("a cancelled encoding does not start its first LUT stage", {
                try cancelledBeforeRendering(in: directory)
            }),
            ("cancelling during a synchronous effect discards the uncapped encoding", {
                try cancelledDuringEffect()
            }),
            ("a blocked preview does not block a separate export", {
                try await independentExportRendering(in: directory)
            }),
            ("cancellation on the last quality probe never returns or writes stale bytes", {
                try cancellationDuringFinalProbe(in: directory)
            }),
            ("the PNG on disk and the export preview have the graded pixels", { try exportPixels(in: directory) }),
            ("malformed, unreadable, and unrenderable LUT effects fail encoding", { try failedEncoding(in: directory) }),
            ("a failed LUT render during resizing discards earlier encodings", { try failedResize(in: directory) }),
            ("legacy Pro effects and their fallback still apply", { try legacyEffect(in: directory) })
        ]
        var failures = 0
        for (name, check) in checks {
            do {
                try await check()
                print("LUTRENDERTEST ok \(name)")
            } catch {
                failures += 1
                print("LUTRENDERTEST FAIL \(name): \(error)")
            }
        }
        print("LUTRENDERTEST summary \(checks.count) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }

    private final class DecodeProbe: @unchecked Sendable {
        let resume = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var opens = 0
        private weak var image: CGImage?

        var openCount: Int { lock.withLock { opens } }
        var hasStarted: Bool { openCount > 0 }
        var holdsImage: Bool { lock.withLock { image != nil } }

        func track(_ image: CGImage) {
            lock.withLock {
                self.image = image
                opens += 1
            }
        }
    }

    private final class PreviewGate: Sendable {
        let started = AtomicFlag()
        let resume = DispatchSemaphore(value: 0)

        func pause() {
            started.set()
            _ = resume.wait(timeout: .now() + 5)
        }
    }

    @MainActor
    private static func releaseWaitingPreview(in directory: URL) async throws {
        let file = try viewerPhotos(in: directory)[0]
        let selection = try fixture(in: directory).selection(intensity: 0.8)
        let source = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: 0, degrees: 0,
                                                    crop: nil, displayLongEdge: 32)
        let gate = PreviewGate()
        defer { gate.resume.signal() }
        var preview: EpiczLUTRendering.Preview? = .init()
        weak var owner = preview
        var published = false
        let running = try unwrap(preview).request(source: source, selection: selection, load: { _ in
            gate.pause()
            return nil
        }, completion: { _ in published = true })
        try await waitForPreview("decode never started") { gate.started.isSet }
        let queued = try unwrap(preview).request(source: source, selection: selection) { _ in published = true }
        try await waitForPreview("second request never queued") { preview?.hasWaitingRequest == true }
        preview = nil
        try expect(owner == nil && queued.isCancelled, "queued request kept its owner alive")
        await queued.value
        gate.resume.signal()
        await running.value
        try expect(!published, "a released preview delivered a stale result")
    }

    @MainActor
    private static func independentViewerDecodes(in directory: URL) async throws {
        let file = try viewerPhotos(in: directory)[0]
        let selection = try fixture(in: directory).selection(intensity: 0.8)
        let source = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: 0, degrees: 0,
                                                    crop: nil, displayLongEdge: 32)
        let other = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: 0, degrees: 0,
                                                   crop: nil, displayLongEdge: 32)
        let probe = DecodeProbe()
        let first = EpiczLUTRendering.Preview()
        let second = EpiczLUTRendering.Preview()
        var staleCallback = false
        let blocked = first.request(source: source, selection: selection, load: { url in
            guard let image = ImageLoader.decodedFull(url: url) else { return nil }
            probe.track(image)
            _ = probe.resume.wait(timeout: .now() + 5)
            return image
        }, completion: { _ in staleCallback = true })
        defer { probe.resume.signal() }
        try await waitForPreview("first viewer did not enter decode") { probe.hasStarted }
        first.cancel()
        var result: Result<CGImage, Error>?
        let ready = second.request(source: other, selection: selection) { result = $0 }
        defer { ready.cancel() }
        try await waitForPreview("the other viewer waited for the cancelled decode") { result != nil }
        try expect(try unwrap(result).get().width == 32, "second viewer did not render")
        try expect(probe.holdsImage, "the blocked decoder returned before the second viewer rendered")
        probe.resume.signal()
        await blocked.value
        try expect(!staleCallback, "the cancelled decoder published a preview")
    }

    @MainActor
    private static func sliderBurst(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let photo = directory.appendingPathComponent("\(UUID()).png")
        let context = try unwrap(CGContext(data: nil, width: 3072, height: 2048, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: EpiczLUT.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.8, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3072, height: 2048))
        let original = try unwrap(context.makeImage())
        _ = try unwrap(ImageExporter.export(original, source: nil, to: photo, uti: "public.png", quality: 100,
                                            options: ExportOptions(keepMetadata: false)))
        let source = EpiczLUTRendering.ViewerSource(url: photo, revision: UUID(), turns: 1, degrees: 0, crop: nil, displayLongEdge: 800)
        let probe = DecodeProbe()
        let load: @Sendable (URL) -> CGImage? = { url in
            guard let image = ImageLoader.decodedFull(url: url) else { return nil }
            probe.track(image)
            return image
        }
        let preview = EpiczLUTRendering.Preview()
        var final: Result<CGImage, Error>?
        var latency = 0.0, longest = 0.0
        for step in 1...60 {
            let start = CFAbsoluteTimeGetCurrent()
            let task = preview.request(source: source, selection: fixture.selection(intensity: Double(step) / 80), load: load) { result in
                if step == 60 { final = result }
            }
            longest = max(longest, CFAbsoluteTimeGetCurrent() - start)
            if step < 60 { try await Task.sleep(nanoseconds: 8_000_000) }
            else { await task.value; latency = CFAbsoluteTimeGetCurrent() - start }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("LUTBURST opens=\(probe.openCount) lastMs=\(latency * 1000) submitMaxMs=\(longest * 1000) peakMiB=\(usage.ru_maxrss / 1048576)")
        let output = try unwrap(final).get()
        var baseline: Result<CGImage, Error>?
        let fresh = EpiczLUTRendering.Preview()
        await fresh.request(source: source, selection: fixture.selection(intensity: 0.75)) { baseline = $0 }.value
        try expect(rasterBytes(output) == rasterBytes(unwrap(baseline).get()), "last slider frame lost precision")
        try expect(probe.openCount == 1, "repeatedly decoded the same version")
        let changed = EpiczLUTRendering.ViewerSource(url: photo, revision: source.revision, turns: 0, degrees: 0, crop: nil, displayLongEdge: 800)
        await preview.request(source: changed, selection: fixture.selection(intensity: 0.75), load: load) { final = $0 }.value
        try expect(probe.openCount == 2 && (try unwrap(final).get()).width == 800, "rotation did not invalidate the cached raster")
        try Data(contentsOf: photo).write(to: photo, options: .atomic)
        await preview.request(source: changed, selection: fixture.selection(intensity: 0.75), load: load) { final = $0 }.value
        try expect(probe.openCount == 3, "replacing the file did not invalidate its cached raster")
        preview.cancel()
        try expect(!probe.holdsImage, "cancel retained a prepared image")

        let photos = EpiczLUTRendering.Preview()
        longest = 0
        final = nil
        for step in 1...60 {
            let start = CFAbsoluteTimeGetCurrent()
            let task = photos.request(image: original, selection: fixture.selection(intensity: Double(step) / 80)) { result in
                if step == 60 { final = result }
            }
            longest = max(longest, CFAbsoluteTimeGetCurrent() - start)
            if step < 60 { try await Task.sleep(nanoseconds: 8_000_000) }
            else { await task.value; latency = CFAbsoluteTimeGetCurrent() - start }
        }
        getrusage(RUSAGE_SELF, &usage)
        print("LUTBURST Photos opens=0 lastMs=\(latency * 1000) submitMaxMs=\(longest * 1000) peakMiB=\(usage.ru_maxrss / 1048576)")
        try expect(pixelBytes(unwrap(final).get()) == pixelBytes(fixture.lut.render(original, intensity: 0.75)), "Photos lost the final strength")
    }

    @MainActor
    private static func releaseViewerSource(in directory: URL) async throws {
        let file = try viewerPhotos(in: directory)[0]
        let selection = try fixture(in: directory).selection(intensity: 0.8)
        let source = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: 0, degrees: 0,
                                                    crop: nil, displayLongEdge: 32)
        let probe = DecodeProbe()
        let preview = EpiczLUTRendering.Preview()
        var result: Result<CGImage, Error>?
        await preview.request(source: source, selection: selection, load: { url in
            guard let image = ImageLoader.decodedFull(url: url) else { return nil }
            probe.track(image)
            return image
        }, completion: { result = $0 }).value
        try expect(try unwrap(result).get().width == 32 && probe.hasStarted, "viewer did not render the decoded source")
        preview.cancel()
        try expect(!probe.holdsImage, "clearing the viewer retained the original decoded source")
    }

    @MainActor
    private static func tiledViewerParity(in directory: URL) async throws {
        let width = 1903
        let height = 1105
        let profile = try unwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let bitmap = try unwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: profile,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for row in stride(from: 0, to: height, by: 11) {
            for column in stride(from: 0, to: width, by: 9) {
                let red = CGFloat((column * 13 + row * 7) % 257) / 256
                let green = CGFloat((column * 17 + row * 3) % 257) / 256
                let blue = CGFloat((column * 7 + row * 11) % 257) / 256
                bitmap.setFillColor(try unwrap(CGColor(colorSpace: profile, components: [red, green, blue, 1])))
                bitmap.fill(CGRect(x: column, y: row, width: 9, height: 11))
            }
        }
        let file = directory.appendingPathComponent("\(UUID().uuidString).tiff")
        let destination = try unwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try unwrap(bitmap.makeImage()),
                                   [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary)
        try expect(CGImageDestinationFinalize(destination), "failed to write test TIFF")
        let original = try unwrap(ImageLoader.decodedFull(url: file))
        try expect(original.width == height && original.height == width, "test TIFF did not preserve EXIF rotation")

        let steps = (0...16).map { level in
            let value = Double(level) / 16
            return "\(value * value) \(0.1 + value * 0.7) \(0.2 + value * value * 0.6)\n"
        }.joined()
        let lut = try EpiczLUT.parse(Data(("LUT_3D_SIZE 17\n" + String(repeating: steps, count: 17 * 17)).utf8))
        let selection = EpiczLUTPanel.Selection(asset: .init(id: UUID(), name: "Tiled"), lut: lut, intensity: 0.8)
        let crop = Straighten.CropSpec(crop: .init(center: CGPoint(x: 49, y: -41), size: CGSize(width: 1740, height: 850)),
                                      space: CGSize(width: width, height: height))
        let variants = [(0, 0.0, nil, 1903), (0, 0, nil, 1125), (1, 0, nil, 1125), (1, 3.0, crop, 1125)]
        let preview = EpiczLUTRendering.Preview()
        for (turns, degrees, crop, edge) in variants {
            let prepared = try unwrap(Straighten.applied(to: original, turns: turns, degrees: degrees, crop: crop))
            let expected = try unwrap(ImageExporter.scaled(lut.render(prepared, intensity: selection.intensity),
                                                            longEdge: edge))
            let source = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: turns, degrees: degrees,
                                                        crop: crop, displayLongEdge: edge)
            var result: Result<CGImage, Error>?
            await preview.request(source: source, selection: selection) { result = $0 }.value
            let actual = try unwrap(result).get()
            try expect(actual.width == expected.width && actual.height == expected.height,
                       "tiled viewer changed output dimensions")
            let expectedBytes = try rasterBytes(expected)
            let actualBytes = try rasterBytes(actual)
            let delta = zip(actualBytes, expectedBytes).lazy.map { abs(Int($0) - Int($1)) }.max() ?? 0
            let tolerance = degrees == 0 ? 2 : 4
            try expect(delta <= tolerance,
                       "tiled viewer differs by \(delta)/255 with rotation \(turns), straighten \(degrees), edge \(edge)")
        }
    }

    @MainActor
    private static func deepViewerParity(in directory: URL) async throws {
        let space = try unwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let width = 1600
        let height = 16
        let context = try unwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                           bytesPerRow: 0, space: space,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                               | CGBitmapInfo.byteOrder16Little.rawValue))
        for row in stride(from: 0, to: height, by: height / 2) {
            for column in stride(from: 0, to: width, by: 13) {
                let red = 0.271 + CGFloat(column % 5) / 2048
                let green = 0.35 + CGFloat(column % 7) / 16
                let blue: CGFloat = row == 0 ? 0.25 : 0.875
                let alpha: CGFloat = row == 0 ? 0.875 : 0.625
                context.setFillColor(try unwrap(CGColor(colorSpace: space, components: [red, green, blue, alpha])))
                context.fill(CGRect(x: column, y: row, width: 13, height: height / 2))
            }
        }
        let image = try unwrap(context.makeImage())
        let readback = CIContext(options: [.cacheIntermediates: false])
        func rgbaFloats(_ image: CGImage) -> [Float] {
            let input = CIImage(cgImage: image)
            var pixels = [Float](repeating: 0, count: image.width * image.height * 4)
            pixels.withUnsafeMutableBytes { buffer in
                readback.render(input, toBitmap: buffer.baseAddress!, rowBytes: image.width * 4 * MemoryLayout<Float>.stride,
                                bounds: input.extent, format: .RGBAf, colorSpace: space)
            }
            return pixels
        }
        let file = directory.appendingPathComponent("\(UUID().uuidString).png")
        let selection = try fixture(in: directory).selection(intensity: 0.6)
        let preview = EpiczLUTRendering.Preview()
        for (turns, edge) in [(0, width), (0, 800), (1, width), (1, 800)] {
            let prepared = try unwrap(Straighten.applied(to: image, turns: turns, degrees: 0, crop: nil))
            let expected = try unwrap(ImageExporter.scaled(selection.lut.render(prepared, intensity: selection.intensity),
                                                            longEdge: edge))
            let source = EpiczLUTRendering.ViewerSource(url: file, revision: UUID(), turns: turns, degrees: 0,
                                                        crop: nil, displayLongEdge: edge)
            var result: Result<CGImage, Error>?
            await preview.request(source: source, selection: selection, load: { _ in image }) { result = $0 }.value
            let actual = try unwrap(result).get()
            try expect(actual.width == expected.width && actual.height == expected.height,
                       "the 16-bit preview changed the rotated dimensions")
            try expect(actual.bitsPerComponent > 8 && actual.bitsPerComponent == expected.bitsPerComponent
                           && actual.colorSpace == space,
                       "the viewer lost the export's deep Display P3 format at rotation \(turns), edge \(edge)")
            let delta = zip(rgbaFloats(actual), rgbaFloats(expected)).lazy.map { abs($0 - $1) }.max() ?? 0
            try expect(delta <= 1.0 / 1024,
                       "deep preview differs by \(delta) at rotation \(turns), edge \(edge)")
        }
    }

    private static func rasterBytes(_ image: CGImage) throws -> [UInt8] {
        let space = try unwrap(image.colorSpace)
        let rowBytes = image.width * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * image.height)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try unwrap(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                               bitsPerComponent: 8, bytesPerRow: rowBytes, space: space,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    private static func missingExport(in directory: URL) throws {
        let image = try makePixel()
        let destination = directory.appendingPathComponent("\(UUID().uuidString).png")
        let id = UUID()
        let options = ExportOptions(keepMetadata: false, effect: missingToken(id: id))
        var failures: [EpiczLUTError] = []
        let output = ImageExporter.export(image, source: nil, to: destination, uti: "public.png", quality: 100,
                                          options: options, onLUTError: { error in
                                              if let lutError = error as? EpiczLUTError { failures.append(lutError) }
                                          })
        try expect(output == nil && !FileManager.default.fileExists(atPath: destination.path),
                   "a missing LUT exported an unfiltered file")
        try expect(failures == [.missingLUT(id)], "single export lost the original LUT error")
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        let plain = try unwrap(ImageExporter.export(image, source: nil, to: source, uti: "public.png", quality: 100,
                                                    options: ExportOptions(keepMetadata: false)))
        let outDir = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let settings = BatchConvert.Settings(uti: "public.png", ext: "png", quality: 100, options: options,
                                             outDir: outDir, alwaysWrite: true)
        let batch = BatchConvert.run([source], settings: settings)
        try expect(batch.failedNames == [source.lastPathComponent] && batch.converted == 0 && batch.outputs.isEmpty,
                   "the batch did not report the failed LUT")
        try expect(FileManager.default.contentsOfDirectory(atPath: outDir.path).isEmpty,
                   "a failed batch job left an output file")
        try expect(Data(contentsOf: source) == plain.data, "the failed export changed the source")
    }

    private static func batchLUTError(in directory: URL) throws {
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        let image = try makePixel()
        _ = try unwrap(ImageExporter.export(image, source: nil, to: source, uti: "public.png", quality: 100,
                                            options: ExportOptions(keepMetadata: false)))
        let id = UUID()
        let options = ExportOptions(keepMetadata: false, effect: missingToken(id: id))
        let settings = BatchConvert.Settings(uti: "public.png", ext: "png", quality: 100, options: options,
                                             outDir: directory.appendingPathComponent(UUID().uuidString))
        let summary = BatchConvert.run([source], settings: settings)
        let message = BatchConvert.message(summary, limit: nil, exported: true)
        try expect(message.contains(EpiczLUTError.missingLUT(id).localizedDescription), "batch summary lost the LUT failure reason: \(message)")
    }

    private static func exportPixels(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        let destination = directory.appendingPathComponent("\(UUID().uuidString).png")
        let options = ExportOptions(keepMetadata: false, effect: fixture.token(0.5))
        let output = try unwrap(ImageExporter.export(image, source: nil, to: destination, uti: "public.png", quality: 100,
                                                     options: options, lutStore: fixture.store))
        try expect(output.data == Data(contentsOf: destination), "the exporter wrote different bytes")
        let expected: [UInt8] = [153, 51, 77, 255]
        try expectPixel(decode(output.data), expected)
        try expectPixel(ExportPreviewRender.render(base: image, options: options, fileName: nil, source: nil,
                                                   lutStore: fixture.store), expected)
        try expectPixel(image, [51, 102, 153, 255])
    }

    private static func failedEncoding(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let source = try makePixel()
        let provider = try unwrap(CGDataProvider(data: Data([128]) as CFData))
        let mask = try unwrap(CGImage(maskWidth: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 8,
                                      bytesPerRow: 1, provider: provider, decode: nil, shouldInterpolate: false))
        let valid = fixture.token(1)
        let malformed = ExportOptions(keepMetadata: false, effect: valid + ":")
        let options = ExportOptions(keepMetadata: false, effect: valid)
        try expect(ImageExporter.encode(source, source: nil, uti: "public.png", quality: 100,
                                        options: malformed, lutStore: fixture.store) == nil, "a malformed LUT token encoded")
        try expect(ImageExporter.encode(mask, source: nil, uti: "public.png", quality: 100,
                                        options: options, lutStore: fixture.store) == nil, "an unrenderable LUT encoded")
        try rejects(EpiczLUTError.unsupportedColorSpace) {
            _ = try ExportPreviewRender.render(base: mask, options: options, fileName: nil, source: nil,
                                               lutStore: fixture.store)
        }
        try FileManager.default.removeItem(at: fixture.managed)
        try FileManager.default.createDirectory(at: fixture.managed, withIntermediateDirectories: false)
        try expect(ImageExporter.encode(source, source: nil, uti: "public.png", quality: 100,
                                        options: options, lutStore: fixture.store) == nil, "an unreadable managed LUT encoded")
    }

    private static func failedResize(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let profile = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try unwrap(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8,
                                           bytesPerRow: 0, space: profile,
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let source = try unwrap(context.makeImage())
        let options = ExportOptions(keepMetadata: false, maxBytes: 1, effect: fixture.token(1))
        var lutError: EpiczLUTError?
        var checks = 0
        let firstCheckAfterRendering = 5
        let output = ImageExporter.encode(source, source: nil, uti: "public.jpeg", quality: 85,
                                          options: options, lutStore: fixture.store,
                                          onLUTError: { lutError = $0 as? EpiczLUTError }, cancelled: {
            checks += 1
            if checks == firstCheckAfterRendering {
                try? FileManager.default.removeItem(at: fixture.managed)
            }
            return false
        })
        try expect(!FileManager.default.fileExists(atPath: fixture.managed.path), "the size-limit attempt was never entered")
        try expect(output == nil, "a failed retry returned an earlier encoding")
        try expect(lutError == .missingLUT(fixture.asset.id), "resize retry lost the original LUT error")
    }

    private static func legacyEffect(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        let green = try makePixel([0, 255, 0, 255])
        let previous = ExportEffect.apply
        defer { ExportEffect.apply = previous }
        var received: [String] = []
        ExportEffect.apply = { _, token, _ in
            received.append(token)
            return token == "pro-film:test" ? green : nil
        }
        let token = fixture.token(1)
        let options = ExportOptions(keepMetadata: false, effect: token)
        let graded = try unwrap(ImageExporter.encode(image, source: nil, uti: "public.png", quality: 100,
                                                      options: options, lutStore: fixture.store))
        try expectPixel(decode(graded.data), [255, 0, 0, 255])
        let cases: [(String, [UInt8])] = [("pro-film:test", [0, 255, 0, 255]), ("pro-film:unknown", [51, 102, 153, 255])]
        for (token, expected) in cases {
            let options = ExportOptions(keepMetadata: false, effect: token)
            let output = try unwrap(ImageExporter.encode(image, source: nil, uti: "public.png", quality: 100, options: options))
            try expectPixel(decode(output.data), expected)
        }
        try expect(received == ["pro-film:test", "pro-film:unknown"], "an epicz LUT token reached the Pro effect hook")
    }

    private static func decode(_ data: Data) throws -> CGImage {
        let source = try unwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try unwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    @MainActor
    private static func missingExportPreview(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let pane = ExportPreviewPane(width: 360, lutStore: fixture.store)
        let options = ExportOptions(effect: fixture.token(1))
        pane.optionsProvider = { options }
        pane.render()
        try await waitForPreview { pane.lastImage != nil }
        let good = try unwrap(pane.lastImage)
        let caption = pane.debugCaption
        try FileManager.default.removeItem(at: fixture.managed)
        pane.render(force: true)
        try await waitForPreview { pane.lastImage !== good || pane.debugCaption != caption }
        try expect(pane.lastImage == nil && pane.debugOutputSize == nil, "a failed LUT left stale pixels or dimensions")
        try expect(pane.debugCaption.contains(L10n.t("exp.preset.lutUnavailable", "LUT 无法使用")),
                   "the preview did not report the failed LUT")
        try cube("0 1 0").write(to: fixture.managed)
        pane.render()
        try await waitForPreview { pane.lastImage != nil && pane.lastImage !== good }
        try expect(pane.debugCaption == caption, "the failure caption survived a successful render")
    }

    @MainActor
    private static func sizedPreview(in directory: URL) async throws {
        let width = ExportPreviewRender.maxBase * 2
        let height = 64
        let row = Data([0, 0, 0, 255, 255, 255, 255, 255])
        var pixels = Data(capacity: width * height * 4)
        for _ in 0..<(width * height / 2) { pixels.append(row) }
        let space = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try unwrap(CGDataProvider(data: pixels as CFData))
        let stripes = try unwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: width * 4, space: space,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        _ = try unwrap(ImageExporter.write(stripes, to: source, uti: "public.png", quality: 1))

        let fixture = try fixture(in: directory)
        let contrastRow = String(repeating: "0 0 0\n", count: 14) + String(repeating: "1 1 1\n", count: 3)
        let contrast = "LUT_3D_SIZE 17\n" + String(repeating: contrastRow, count: 17 * 17)
        try Data(contrast.utf8).write(to: fixture.managed, options: .atomic)
        let full = try unwrap(ImageLoader.decodedFull(url: source))
        let pane = ExportPreviewPane(width: 360, lutStore: fixture.store)
        var options = ExportOptions(keepMetadata: false, effect: fixture.token(1))
        pane.optionsProvider = { options }
        pane.setSource(url: source)

        for edge in [nil, ExportPreviewRender.maxBase] {
            options.maxLongEdge = edge
            let before = pane.deliveredCount
            pane.render()
            try await waitForPreview { pane.deliveredCount > before }
            let preview = try unwrap(pane.lastImage)
            let encoded = try unwrap(ImageExporter.encode(full, source: source, uti: "public.png", quality: 100,
                                                          options: options, lutStore: fixture.store))
            let scaled = try unwrap(ImageExporter.scaled(decode(encoded.data), longEdge: ExportPreviewRender.maxBase))
            try expect(preview.width == scaled.width && preview.height == scaled.height, "preview has the wrong display size")
            let center = CGRect(x: scaled.width / 2, y: scaled.height / 2, width: 1, height: 1)
            try expectPixel(unwrap(preview.cropping(to: center)), pixelBytes(unwrap(scaled.cropping(to: center))))
        }
    }

    @MainActor
    private static func byteLimitedPreview(in directory: URL) async throws {
        let width = 2048
        let height = 1024
        var seed: UInt32 = 9
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { (samples: UnsafeMutableRawBufferPointer) in
            for offset in stride(from: 0, to: samples.count, by: 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let gray = UInt8(seed >> 24)
                samples[offset] = gray
                samples[offset + 1] = gray
                samples[offset + 2] = gray
                samples[offset + 3] = 255
            }
        }
        let profile = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try unwrap(CGDataProvider(data: pixels as CFData))
        let original = try unwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                          bytesPerRow: width * 4, space: profile,
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        _ = try unwrap(ImageExporter.write(original, to: source, uti: "public.png", quality: 1))
        let full = try unwrap(ImageLoader.decodedFull(url: source))

        let fixture = try fixture(in: directory)
        let contrastRow = String(repeating: "0 0 0\n", count: 13) + String(repeating: "1 1 1\n", count: 4)
        let contrast = "LUT_3D_SIZE 17\n" + String(repeating: contrastRow, count: 17 * 17)
        try Data(contrast.utf8).write(to: fixture.managed, options: .atomic)
        var options = ExportOptions(keepMetadata: false, maxBytes: 52_428, effect: fixture.token(1))
        var quality = 85.0
        let pane = ExportPreviewPane(width: 360, lutStore: fixture.store)
        pane.optionsProvider = { options }
        pane.encodingProvider = { .init(uti: "public.jpeg", quality: quality, batchIndex: 1) }
        pane.setSource(url: source)

        func checkPreview() async throws -> CGImage {
            let encoded = try unwrap(ImageExporter.encode(full, source: source, uti: "public.jpeg", quality: quality,
                                                          options: options, batchIndex: 1, lutStore: fixture.store))
            try expect(encoded.limitMet && max(encoded.width, encoded.height) < ExportPreviewRender.maxBase,
                       "the fixture did not trigger a successful byte-limit resize")
            let expected = try decode(encoded.data)
            let before = pane.deliveredCount
            pane.render()
            try await waitForPreview { pane.deliveredCount > before }
            let preview = try unwrap(pane.lastImage)
            let comparable = try unwrap(ImageExporter.scaled(preview, longEdge: max(expected.width, expected.height)))
            for row in [1, 3, 5] {
                for column in [1, 3, 5] {
                    let probe = CGRect(x: expected.width * column / 6, y: expected.height * row / 6, width: 1, height: 1)
                    try expectPixel(unwrap(comparable.cropping(to: probe)), pixelBytes(unwrap(expected.cropping(to: probe))))
                }
            }
            try expect(preview.width == expected.width && preview.height == expected.height,
                       "the preview did not display the encoded dimensions")
            try expect(pane.debugOutputSize?.w == encoded.width && pane.debugOutputSize?.h == encoded.height,
                       "the preview caption did not show the encoded dimensions")
            return expected
        }

        _ = try await checkPreview()
        options.maxBytes = 75_000
        _ = try await checkPreview()
        quality = 40
        _ = try await checkPreview()
        var watermark = WatermarkStyle()
        watermark.layout = .single
        watermark.anchor = .center
        watermark.size = 0.2
        watermark.opacity = 1
        options.watermark = WatermarkJob(style: watermark, text: "PROOF {index}")
        options.border = BorderSpec(w: 1, h: 1, equalPercent: 10)
        let decorated = try await checkPreview()
        try expect(decorated.width == decorated.height, "the export lost its square border canvas")
        let previewBytes = try rasterBytes(unwrap(pane.lastImage))
        let exportBytes = try rasterBytes(decorated)
        try expect(previewBytes == exportBytes, "the bordered, watermarked raster differs from the encoded output")
    }

    @MainActor
    private static func changingExportOptions(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        _ = try unwrap(ImageExporter.write(makePixel(), to: source, uti: "public.png", quality: 1))
        let pane = ExportPreviewPane(width: 300, lutStore: fixture.store)
        var options = ExportOptions(keepMetadata: false, maxBytes: 10_000, effect: fixture.token(1))
        pane.optionsProvider = { options }
        pane.encodingProvider = { .init(uti: "public.jpeg", quality: 85, batchIndex: nil) }
        pane.setSource(url: source)
        try await waitForPreview { pane.deliveredCount == 1 }
        let gate = PreviewGate()
        defer { gate.resume.signal() }
        pane.renderHook = gate.pause
        options.effect = fixture.token(0.5)
        pane.render()
        try await waitForPreview("the old preview did not reach the gate") { gate.started.isSet }
        options.effect = fixture.token(0)
        pane.delay = 30
        pane.scheduleUpdate()
        gate.resume.signal()
        try await waitForPreview { pane.deliveredCount > 1 || pane.droppedCount > 0 }
        try expect(pane.deliveredCount == 1, "the old preview was delivered during the debounce")

        pane.renderHook = nil
        options.effect = fixture.token(0.5)
        pane.render()
        try await waitForPreview { pane.deliveredCount == 2 }
    }

    private static func cancelledBeforeRendering(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        try FileManager.default.removeItem(at: fixture.managed)
        let options = ExportOptions(keepMetadata: false, maxBytes: 10_000, effect: fixture.token(1))
        var lutFailure: Error?
        let outcome = ImageExporter.encode(try makePixel(), source: nil, uti: "public.jpeg", quality: 85,
                                           options: options, lutStore: fixture.store,
                                           onLUTError: { lutFailure = $0 }, cancelled: { true })
        try expect(outcome == nil && lutFailure == nil, "cancelled work attempted to load its missing LUT")
    }

    private static func cancelledDuringEffect() throws {
        let saved = ExportEffect.apply
        defer { ExportEffect.apply = saved }
        let cancelled = AtomicFlag()
        ExportEffect.apply = { image, _, _ in
            cancelled.set()
            return image
        }
        let options = ExportOptions(keepMetadata: false, effect: "pro-film:cancel-test")
        let outcome = ImageExporter.encode(try makePixel(), source: nil, uti: "public.jpeg", quality: 85,
                                           options: options, cancelled: { cancelled.isSet })
        try expect(cancelled.isSet && outcome == nil, "the uncapped encoder returned bytes after cancellation")
    }

    @MainActor
    private static func independentExportRendering(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        let gate = PreviewGate()
        let exported = AtomicFlag()
        let wasCancelled = AtomicFlag()
        defer { gate.resume.signal() }
        DispatchQueue.global(qos: .userInitiated).async {
            var checks = 0
            _ = try? ExportPreviewRender.render(base: image, options: ExportOptions(effect: fixture.token(1)),
                                                fileName: nil, source: nil, lutStore: fixture.store, cancelled: {
                checks += 1
                if checks == 3 { gate.pause() }
                return wasCancelled.isSet
            })
        }
        try await waitForPreview("preview did not enter LUT renderer") { gate.started.isSet }
        wasCancelled.set()
        DispatchQueue.global(qos: .userInitiated).async {
            if (try? EpiczLUTRendering.renderExport(image: image, token: fixture.token(1), store: fixture.store)) != nil {
                exported.set()
            }
        }
        try await waitForPreview("export remained blocked by the cancelled preview") { exported.isSet }
    }

    private static func cancellationDuringFinalProbe(in directory: URL) throws {
        let width = 256
        var seed: UInt32 = 9
        var pixels = Data(count: width * width * 4)
        pixels.withUnsafeMutableBytes { (samples: UnsafeMutableRawBufferPointer) in
            for offset in stride(from: 0, to: samples.count, by: 4) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let gray = UInt8(seed >> 24)
                samples[offset] = gray
                samples[offset + 1] = gray
                samples[offset + 2] = gray
                samples[offset + 3] = 255
            }
        }
        let profile = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try unwrap(CGDataProvider(data: pixels as CFData))
        let image = try unwrap(CGImage(width: width, height: width, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: width * 4, space: profile,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let source = directory.appendingPathComponent("\(UUID().uuidString).png")
        _ = try unwrap(ImageExporter.write(image, to: source, uti: "public.png", quality: 1))
        let decoded = try unwrap(ImageLoader.decodedFull(url: source))
        let unlimited = ExportOptions(keepMetadata: false)
        let low = try unwrap(ImageExporter.encode(decoded, source: source, uti: "public.jpeg", quality: 40, options: unlimited))
        let high = try unwrap(ImageExporter.encode(decoded, source: source, uti: "public.jpeg", quality: 85, options: unlimited))
        let options = ExportOptions(keepMetadata: false, maxBytes: Int64((low.data.count + high.data.count) / 2))
        var checks = 0
        let baseline = try unwrap(ImageExporter.encode(decoded, source: source, uti: "public.jpeg", quality: 85,
                                                        options: options, cancelled: { checks += 1; return false }))
        try expect(baseline.quality > 40 && baseline.quality < 85, "fixture did not trigger binary quality search")
        let lastCheck = checks
        checks = 0
        let cancelledResult = ImageExporter.encode(decoded, source: source, uti: "public.jpeg", quality: 85,
                                                    options: options, cancelled: { checks += 1; return checks >= lastCheck })
        checks = 0
        let output = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 85, options: options, outDir: output)
        let summary = BatchConvert.run([source], settings: settings, isCancelled: {
            checks += 1
            return checks >= lastCheck + 1
        })
        try expect(cancelledResult == nil && summary.cancelled && summary.outputs.isEmpty,
                   "last probe cancellation returned bytes: \(cancelledResult != nil); final batch outputs: \(summary.outputs.count)")

        checks = 0
        let sentinel = Data("preserve existing destination".utf8)
        let destination = directory.appendingPathComponent("\(UUID().uuidString).jpg")
        try sentinel.write(to: destination)
        let cancelledWrite = ImageExporter.export(decoded, source: source, to: destination, uti: "public.jpeg",
                                                   quality: 85, options: options, cancelled: {
            checks += 1
            return checks >= lastCheck + 1
        })
        try expect(cancelledWrite == nil && Data(contentsOf: destination) == sentinel,
                   "cancellation immediately before export replaced the destination")

        checks = 0
        let cancelledBatch = BatchConvert.run([source], settings: settings, isCancelled: {
            checks += 1
            return checks >= lastCheck + 2
        })
        try expect(cancelledBatch.cancelled && cancelledBatch.converted == 0 && cancelledBatch.outputs.isEmpty,
                   "the final batch image was written after cancellation at the commit boundary")
        let leftovers = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        try expect(leftovers.isEmpty, "a cancelled batch left an output or reservation file")
    }

    @MainActor
    private static func waitForPreview(_ message: String = "the export pane did not deliver a preview update",
                                       _ isReady: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if isReady() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Failure(description: message)
    }

    private static func missingToken(id: UUID) -> String {
        EpiczExportLUTToken.encode(.init(assetID: id, assetName: "Missing", intensity: 1))
    }

    @MainActor
    private static func parity(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let original = try makePixel(space: CGColorSpace.displayP3)
        let preview = EpiczLUTRendering.Preview()
        var output: Result<CGImage, Error>?
        let pending = preview.request(image: original, selection: fixture.selection(intensity: 0.5)) { output = $0 }
        await pending.value
        let renderedPreview = try unwrap(output).get()
        let exported = try EpiczLUTRendering.renderExport(image: original, token: fixture.token(0.5), store: fixture.store)
        let reference = try pixelBytes(fixture.lut.render(original, intensity: 0.5))
        try expect(reference != pixelBytes(original), "the LUT did not change the fixture")
        try expectPixel(renderedPreview, reference)
        try expectPixel(exported, reference)
        try expect(renderedPreview.colorSpace == original.colorSpace && exported.colorSpace == original.colorSpace,
                   "the source color profile was lost")
        try expectPixel(original, [51, 102, 153, 255])
        try expect(EpiczLUTRendering.renderExport(image: original, token: fixture.token(0), store: fixture.store) === original,
                   "zero intensity did not return the original")
    }

    private static func exportErrors(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        let valid = fixture.token(1)
        try expect(EpiczLUTRendering.handlesExportToken(valid), "did not recognize the export token")
        try expect(!EpiczLUTRendering.handlesExportToken("pro-film"), "captured a different effect namespace")
        for malformed in ["epicz-lut:v2:\(fixture.asset.id):1", "epicz-lut:v1:invalid:1",
                          "epicz-lut:v1:\(fixture.asset.id):nan", "epicz-lut:v1:\(fixture.asset.id):1.1", valid + ":"] {
            try expect(EpiczLUTRendering.handlesExportToken(malformed), "malformed LUT could fall through to another effect")
            try rejects(EpiczLUTRendering.ExportError.invalidToken) {
                _ = try EpiczLUTRendering.renderExport(image: image, token: malformed, store: fixture.store)
            }
        }
        _ = try EpiczLUTRendering.renderExport(image: image, token: valid, store: fixture.store)
        try FileManager.default.removeItem(at: fixture.managed)
        for strength in [0.0, 1.0] {
            try rejects(EpiczLUTError.missingLUT(fixture.asset.id)) {
                _ = try EpiczLUTRendering.renderExport(image: image, token: fixture.token(strength), store: fixture.store)
            }
        }
        try Data("# invalid".utf8).write(to: fixture.managed)
        try rejects(EpiczLUTError.missingDimension) {
            _ = try EpiczLUTRendering.renderExport(image: image, token: valid, store: fixture.store)
        }
    }

    private static func cacheInvalidation(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        let export = { (store: EpiczLUTStore) in
            try EpiczLUTRendering.renderExport(image: image, token: fixture.token(1), store: store)
        }
        try expectPixel(export(fixture.store), [255, 0, 0, 255])
        try cube("0 1 0").write(to: fixture.managed)
        let modificationDate = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: fixture.managed.path)
        try expectPixel(export(fixture.store), [0, 255, 0, 255])

        try cube("0 0 1").write(to: fixture.managed, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: fixture.managed.path)
        try expectPixel(export(fixture.store), [0, 0, 255, 255])

        let otherStore = EpiczLUTStore(rootDirectory: fixture.store.rootDirectory.appendingPathExtension("other"))
        let otherCubes = otherStore.rootDirectory.appendingPathComponent("Cubes", isDirectory: true)
        try FileManager.default.createDirectory(at: otherCubes, withIntermediateDirectories: true)
        try cube("0 1 0").write(to: otherCubes.appendingPathComponent(fixture.managed.lastPathComponent))
        try expectPixel(export(otherStore), [0, 255, 0, 255])
        try expectPixel(export(fixture.store), [0, 0, 255, 255])
    }

    private static func cachedPathValidation(in directory: URL) throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        _ = try EpiczLUTRendering.renderExport(image: image, token: fixture.token(1), store: fixture.store)
        let cubes = fixture.managed.deletingLastPathComponent()
        let moved = cubes.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: cubes, to: moved)
        try FileManager.default.createSymbolicLink(at: cubes, withDestinationURL: moved)
        do {
            _ = try EpiczLUTRendering.renderExport(image: image, token: fixture.token(1), store: fixture.store)
        } catch EpiczLUTError.fileAccess(let path, let error) where path == cubes && (error == ENOTDIR || error == ELOOP) {
            return
        }
        throw Failure(description: "a cache hit accepted a symlinked managed folder")
    }

    private static func concurrentExports(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let image = try makePixel()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let intensity = index.isMultiple(of: 2) ? 1.0 : 0.5
                    let output = try EpiczLUTRendering.renderExport(image: image, token: fixture.token(intensity),
                                                                    store: fixture.store)
                    try expectPixel(output, intensity == 1 ? [255, 0, 0, 255] : [153, 51, 77, 255])
                }
            }
            try await group.waitForAll()
        }
    }

    @MainActor
    private static func previewRequests(in directory: URL) async throws {
        let fixture = try fixture(in: directory)
        let original = try makePixel()
        let preview = EpiczLUTRendering.Preview()
        var deliveries: [Result<CGImage, Error>] = []
        let old = preview.request(image: original, selection: fixture.selection(intensity: 1)) { deliveries.append($0) }
        let latest = preview.request(image: original, selection: nil) { deliveries.append($0) }
        await old.value
        await latest.value
        try expect(deliveries.count == 1 && (try deliveries[0].get()) === original,
                   "a superseded preview was delivered")

        let cancelled = preview.request(image: original, selection: fixture.selection(intensity: 1)) { deliveries.append($0) }
        preview.cancel()
        await cancelled.value
        try expect(deliveries.count == 1, "an explicitly cancelled preview was delivered")

        let bad = preview.request(image: original, selection: fixture.selection(intensity: .nan)) { deliveries.append($0) }
        await bad.value
        try expect(deliveries.count == 2, "the active preview failure was dropped")
        try rejects(EpiczLUTError.invalidIntensity) { _ = try deliveries[1].get() }
    }

    private struct Fixture: Sendable {
        let store: EpiczLUTStore
        let asset: EpiczLUTAsset
        let lut: EpiczLUT

        var managed: URL { store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube") }

        func token(_ intensity: Double) -> String {
            EpiczExportLUTToken.encode(.init(assetID: asset.id, assetName: asset.name, intensity: intensity))
        }

        func selection(intensity: Double) -> EpiczLUTPanel.Selection {
            .init(asset: asset, lut: lut, intensity: intensity)
        }
    }

    private static func fixture(in directory: URL) throws -> Fixture {
        let root = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Red.cube")
        try cube("1 0 0").write(to: source)
        let store = EpiczLUTStore(rootDirectory: root.appendingPathComponent("Managed", isDirectory: true))
        let imported = try store.importCube(from: source)
        return Fixture(store: store, asset: imported.asset, lut: imported.lut)
    }

    private static func cube(_ sample: String) -> Data {
        Data(("LUT_3D_SIZE 17\n" + String(repeating: "\(sample)\n", count: 17 * 17 * 17)).utf8)
    }

    private static func makePixel(_ bytes: [UInt8] = [51, 102, 153, 255], space: CFString = CGColorSpace.sRGB) throws -> CGImage {
        let profile = try unwrap(CGColorSpace(name: space))
        let provider = try unwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try unwrap(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                                  space: profile, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private static func pixelBytes(_ image: CGImage) throws -> [UInt8] {
        let profile = try unwrap(image.colorSpace)
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try unwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                               bytesPerRow: 4, space: profile,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }

    private static func expectPixel(_ image: CGImage, _ expected: [UInt8]) throws {
        let bytes = try pixelBytes(image)
        try expect(zip(bytes, expected).allSatisfy { abs(Int($0) - Int($1)) <= 2 }, "expected \(expected), got \(bytes)")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }

    private static func unwrap<Value>(_ value: Value?, _ message: String = "missing fixture or preview result") throws -> Value {
        guard let value else { throw Failure(description: message) }
        return value
    }

    private static func rejects<Expected: Error & Equatable>(_ expected: Expected, _ action: () throws -> Void) throws {
        do {
            try action()
        } catch let error as Expected where error == expected {
            return
        }
        throw Failure(description: "expected \(expected)")
    }
}
#endif
