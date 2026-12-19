import AppKit
import XCTest
@testable import Flipic

final class ExportPanelTests: XCTestCase {
    @MainActor func testInvalidEdgesNeverReachDestinationOrBatchSettings() throws {
        _ = NSApplication.shared
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85) {}
        let batch = BatchAccessory(source: nil, formatIndex: 0, quality: 85)
        let export = BatchAccessory(source: nil, formatIndex: 0, quality: 85, mode: .export)
        for view in [single.options, batch.options, export.options] {
            view.debugSet(long: 63, megabytes: 1, srgb: false, strip: false)
        }
        XCTAssertThrowsError(try single.validateConfirmation())
        XCTAssertThrowsError(try batch.confirmedSettings())
        XCTAssertThrowsError(try export.confirmedSettings())
        single.popup.select(nil)
        single.options.apply(ExportOptions())
        XCTAssertThrowsError(try single.validateConfirmation())
    }

    @MainActor func testEdgeParsingAndLegacyPreset() throws {
        _ = NSApplication.shared
        let single = ExportAccessory(formats: ["JPEG", "PNG"], formatIndex: 0, quality: 85) {}
        let view = single.options
        view.apply(ExportOptions(maxLongEdge: 32))
        try single.validateConfirmation()
        XCTAssertEqual(view.options.maxLongEdge, 32)
        let row = try XCTUnwrap(view.arrangedSubviews[3] as? NSStackView)
        let field = try XCTUnwrap(row.arrangedSubviews[1] as? NSTextField)
        for value in ["", " ", "abc", "−1", "-1", "0", "32", "63", "64.5", String(Int.max) + "0"] {
            field.stringValue = value
            view.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: field))
            XCTAssertThrowsError(try single.validateConfirmation(), value)
        }
        for value in ["64", " 2048 "] {
            field.stringValue = value
            try single.validateConfirmation()
            XCTAssertEqual(view.options.maxLongEdge, Int(value.trimmingCharacters(in: .whitespaces)))
        }
        field.stringValue = "bad"
        (row.arrangedSubviews.first as? NSButton)?.performClick(nil)
        try single.validateConfirmation()
        XCTAssertNil(view.options.maxLongEdge)
        single.popup.addItem(withTitle: "Unexpected")
        single.popup.selectItem(at: 2)
        XCTAssertThrowsError(try single.validateConfirmation())
    }

    @MainActor func testInvalidSelectionClearsPreviewAndLeavesPreferencesAndFilesAlone() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EpiczExportPresetStore(directory: root.appendingPathComponent("presets"))
        let source = root.appendingPathComponent("photo.jpg")
        let bytes = Data("source".utf8)
        try bytes.write(to: source)
        let before = ExportOptions.saved
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, presetStore: store) {}
        single.preview.debugFlush()
        XCTAssertNotNil(single.preview.lastImage)
        single.popup.select(nil)
        single.popup.sendAction(single.popup.action, to: single.popup.target)
        XCTAssertNil(single.preview.lastImage)
        XCTAssertThrowsError(try single.panel(single, validate: root.appendingPathComponent("out.jpg")))
        for index in [-1, BatchConvert.formats.count] {
            let batch = BatchAccessory(source: source, formatIndex: index, quality: 85, presetStore: store)
            XCTAssertThrowsError(try batch.confirmedSettings())
            batch.popup.addItem(withTitle: "Unexpected")
            batch.popup.selectItem(at: BatchConvert.formats.count)
            batch.popup.sendAction(batch.popup.action, to: batch.popup.target)
            XCTAssertThrowsError(try batch.confirmedSettings())
            for valid in [0, BatchConvert.formats.count - 1] {
                batch.popup.selectItem(at: valid)
                batch.popup.sendAction(batch.popup.action, to: batch.popup.target)
                let settings = try batch.confirmedSettings()
                XCTAssertEqual(settings.uti, BatchConvert.formats[valid].uti)
                XCTAssertEqual(settings.ext, BatchConvert.formats[valid].ext)
            }
        }
        XCTAssertEqual(before, ExportOptions.saved)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["photo.jpg"])
    }

    @MainActor func testRenameRejectsInvalidStart() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let items = ["A.jpg", "B.jpg"].map { ImageItem(url: folder.appendingPathComponent($0)) }
        try Data().write(to: folder.appendingPathComponent("Trip.jpg"))
        let metas = Array(repeating: BatchRenameEngine.Meta(date: "", time: "", camera: "Trip", focal: ""), count: 2)
        let view = BatchRenameAccessory(items: items, folderName: "Trip", sampleMetas: metas)
        for value in ["", " ", "1.5", "-1", "abc", String(Int.max)] {
            view.startField.stringValue = value
            XCTAssertNil(view.startNumber)
        }
        view.startField.stringValue = " 0 "
        XCTAssertEqual(view.startNumber, 0)
        view.templateField.stringValue = "{camera}"
        view.controlTextDidChange(.init(name: NSControl.textDidChangeNotification))
        let preview = try XCTUnwrap((view.subviews.first as? NSStackView)?.arrangedSubviews.last as? NSTextField)
        XCTAssertEqual(preview.stringValue, "A.jpg  →  Trip-2.jpg\nB.jpg  →  Trip-3.jpg")
        // A partial token while typing can contain the sequence spelling without expanding it.
        var probes = 0
        let plan = BatchRenameEngine.plan(items: [items[0]], template: "{{seq}", startSeq: 1, sampleMetas: metas) { url in
            probes += 1
            return probes < 4 && url.lastPathComponent == "{{seq}.jpg"
        }
        XCTAssertEqual(plan.first?.destination.lastPathComponent, "{{seq}-2.jpg")
        XCTAssertEqual(probes, 2)
        if try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            let lower = BatchRenameAccessory(items: items, folderName: "Trip", sampleMetas: metas.map { meta in
                var adjusted = meta
                adjusted.camera = "trip"
                return adjusted
            })
            lower.templateField.stringValue = "{camera}"
            lower.controlTextDidChange(.init(name: NSControl.textDidChangeNotification))
            let text = try XCTUnwrap((lower.subviews.first as? NSStackView)?.arrangedSubviews.last as? NSTextField)
            XCTAssertTrue(text.stringValue.contains("trip-2.jpg"))
        }
    }
}
