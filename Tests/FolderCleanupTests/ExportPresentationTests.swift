import AppKit
import XCTest
@testable import Flipic

@MainActor
final class ExportPresentationTests: XCTestCase {
    private func host() -> NSWindow {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: .init(x: 0, y: 0, width: 780, height: 640), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.orderFront(nil)
        return host
    }

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let old = WatermarkStore.shared
        WatermarkStore.shared = WatermarkStore(directory: dir)
        addTeardownBlock {
            WatermarkStore.shared = old
            try FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testIndependentEditorsPreserveOwnersAndRejectDuplicateSubmission() throws {
        let dir = try fixture()
        let a = host(), b = host()
        defer { a.orderOut(nil); b.orderOut(nil) }
        let first = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 65) {}
        let second = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 82) {}
        defer { first.preview.cancel(); second.preview.cancel() }
        let red = dir.appendingPathComponent("red.png"), blue = dir.appendingPathComponent("blue.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(160, 100, rgb: [1, 0, 0]), red)
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(240, 120, rgb: [0, 0, 1]), blue)
        first.setPhoto(url: red, turns: 0, degrees: 0, crop: nil)
        second.setPhoto(url: blue, turns: 1, degrees: 0, crop: nil)
        a.contentView = first.view
        b.contentView = second.view
        let left = first.options.watermarkRow, right = second.options.watermarkRow
        left.debugSelect(1)
        left.field.debugType("Keep this text")
        a.makeFirstResponder(left.field.textView)
        let previous = a.firstResponder
        left.debugSelect(left.popup.numberOfItems - 1)
        let editor = try XCTUnwrap(left.presentation.editor)
        editor.debugType("Private draft")
        left.debugSelect(left.popup.numberOfItems - 1)
        XCTAssertTrue(left.presentation.editor === editor)
        XCTAssertThrowsError(try first.validateConfirmation()) { XCTAssertEqual($0 as? ExportConfirmationError, .childOpen) }
        XCTAssertNoThrow(try second.validateConfirmation())
        right.debugSelect(right.popup.numberOfItems - 1)
        let other = try XCTUnwrap(right.presentation.editor)
        XCTAssertFalse(editor === other)
        XCTAssertNil(NSApp.modalWindow)
        editor.debugFlushPreview()
        other.debugFlushPreview()
        XCTAssertTrue(editor.debugPreviewCaption.contains(red.lastPathComponent))
        XCTAssertTrue(other.debugPreviewCaption.contains(blue.lastPathComponent))
        XCTAssertEqual(editor.lastPreview?.width, 160)
        XCTAssertEqual(other.lastPreview?.height, 240)
        editor.cancelChanges()
        WatermarkSelfTest.spin(2) { !left.presentation.busy }
        XCTAssertTrue(a.firstResponder === previous)
        XCTAssertEqual(left.field.stringValue, "Keep this text")
        XCTAssertNoThrow(try first.validateConfirmation())
        XCTAssertTrue(other.window?.isVisible == true)
        b.close()
        XCTAssertFalse(right.presentation.busy)
        XCTAssertFalse(other.window?.isVisible == true)
        XCTAssertNil(other.lastPreview)
    }

    func testBatchCancelRestoresFocusAndClosingHostNeverStartsWork() throws {
        let dir = try fixture()
        let url = dir.appendingPathComponent("image.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(160, 100), url)
        for close in [false, true] {
            let owner = host()
            defer { owner.orderOut(nil) }
            let responder = NSTextView(frame: .init(x: 0, y: 0, width: 300, height: 80))
            owner.contentView?.addSubview(responder)
            owner.makeFirstResponder(responder)
            var dismissed = 0
            BatchExportUI.promptAndRun(urls: [url], picked: true, mode: .export, in: owner,
                                       onDismiss: { dismissed += 1 }, setProcessing: { _ in XCTFail("cancelled export started work") })
            XCTAssertEqual(dismissed, 0)
            XCTAssertNil(NSApp.modalWindow)
            let sheet = try XCTUnwrap(owner.attachedSheet)
            if close { owner.close() } else { owner.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            WatermarkSelfTest.spin(3) { owner.sheets.isEmpty && dismissed == 1 }
            WatermarkSelfTest.spin(0.1)
            XCTAssertEqual(dismissed, 1)
            XCTAssertTrue(owner.sheets.isEmpty)
            if !close { XCTAssertTrue(owner.firstResponder === responder) }
        }
    }

    func testDirtyCloseAllowsStayThenDiscard() throws {
        _ = try fixture()
        let editor = WatermarkEditor(store: .shared)
        editor.prepare(selecting: nil)
        editor.showWindow(nil)
        let window = try XCTUnwrap(editor.window)
        defer { window.close() }
        let original = editor.store.styles
        editor.debugType("Unapplied draft")
        window.performClose(nil)
        let first = try XCTUnwrap(window.attachedSheet)
        window.endSheet(first, returnCode: .alertSecondButtonReturn)
        WatermarkSelfTest.spin(0.45)
        XCTAssertTrue(window.isVisible && editor.hasChanges)
        window.performClose(nil)
        let second = try XCTUnwrap(window.attachedSheet)
        window.endSheet(second, returnCode: .alertThirdButtonReturn)
        WatermarkSelfTest.spin(2) { !window.isVisible }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(WatermarkStore.shared.styles, original)
    }

    func testBatchValidationRetryKeepsControlsUntilCancellation() throws {
        let dir = try fixture()
        let url = dir.appendingPathComponent("input.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(160, 100), url)
        let owner = host()
        defer { owner.orderOut(nil) }
        let (alert, accessory) = BatchExportUI.buildAlert(source: url, count: 1, picked: true, mode: .export)
        let destination = dir.appendingPathComponent("chosen")
        accessory.debugChoose(destination)
        accessory.popup.selectItem(at: 0)
        accessory.popup.sendAction(accessory.popup.action, to: accessory)
        accessory.slider.doubleValue = 71
        accessory.options.debugSet(long: 64, megabytes: 8_796_093_022_208, srgb: false, strip: false)
        var dismissals = 0
        BatchExportConfirmation(owner, alert: alert, accessory: accessory) { choice in
            XCTAssertNil(choice)
            dismissals += 1
        }.show(focusPresets: false)
        let original = try XCTUnwrap(owner.attachedSheet)
        owner.endSheet(original, returnCode: .alertFirstButtonReturn)
        WatermarkSelfTest.spin(3) { owner.attachedSheet != nil && owner.attachedSheet !== original }
        let warning = try XCTUnwrap(owner.attachedSheet)
        XCTAssertFalse(warning === original)
        XCTAssertEqual(dismissals, 0)
        owner.endSheet(warning, returnCode: .alertFirstButtonReturn)
        WatermarkSelfTest.spin(3) { owner.attachedSheet === original }
        XCTAssertTrue(owner.attachedSheet === original)
        XCTAssertEqual(owner.sheets.count, 1)
        XCTAssertEqual(accessory.outDir, destination)
        XCTAssertEqual(accessory.slider.doubleValue, 71)
        XCTAssertThrowsError(try accessory.confirmedSettings())
        owner.endSheet(original, returnCode: .alertSecondButtonReturn)
        WatermarkSelfTest.spin(2) { dismissals == 1 }
        XCTAssertEqual(dismissals, 1)
        XCTAssertTrue(owner.sheets.isEmpty)
    }

    func testPresetCollisionAndDeleteCancellationLeaveParentUnchanged() throws {
        let dir = try fixture()
        let owner = host()
        defer { owner.orderOut(nil) }
        let presets = EpiczExportPresetStore(directory: dir.appendingPathComponent("presets"))
        try presets.save(EpiczExportPreset(name: "Proof", format: .jpeg, quality: 55, options: .init()))
        let accessory = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 83, presetStore: presets) {}
        defer { accessory.preview.cancel() }
        owner.contentView = accessory.view
        func find<View: NSView>(_ type: View.Type, in view: NSView, matching: (View) -> Bool) -> View? {
            if let match = view as? View, matching(match) { return match }
            for subview in view.subviews {
                if let match = find(type, in: subview, matching: matching) { return match }
            }
            return nil
        }
        let button = try XCTUnwrap(find(NSPopUpButton.self, in: accessory.view) {
            $0.accessibilityLabel() == L10n.t("exp.preset.menu", "导出预设")
        })
        let menu = try XCTUnwrap(button.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        let save = try XCTUnwrap(menu.item(withTitle: L10n.t("exp.preset.save", "保存当前设置…")))
        menu.performActionForItem(at: menu.index(of: save))
        let dialog = try XCTUnwrap(owner.attachedSheet)
        XCTAssertThrowsError(try accessory.validateConfirmation())
        let field = try XCTUnwrap(find(NSTextField.self, in: try XCTUnwrap(dialog.contentView)) { $0.isEditable })
        field.stringValue = "Proof"
        (field.currentEditor() as? NSTextView)?.string = "Proof"
        dialog.endEditing(for: field)
        owner.endSheet(dialog, returnCode: .alertFirstButtonReturn)
        WatermarkSelfTest.spin(3) { owner.attachedSheet != nil && owner.attachedSheet !== dialog }
        let warning = try XCTUnwrap(owner.attachedSheet)
        XCTAssertFalse(warning === dialog)
        XCTAssertEqual(owner.sheets.count, 1)
        owner.endSheet(warning, returnCode: .alertFirstButtonReturn)
        WatermarkSelfTest.spin(2) { !accessory.options.watermarkRow.presentation.busy }
        let actions = try XCTUnwrap(menu.item(withTitle: "Proof")?.submenu)
        let delete = try XCTUnwrap(actions.item(withTitle: L10n.t("exp.preset.delete", "删除…")))
        actions.performActionForItem(at: actions.index(of: delete))
        let deletion = try XCTUnwrap(owner.attachedSheet)
        owner.endSheet(deletion, returnCode: .alertFirstButtonReturn)
        WatermarkSelfTest.spin(2) { !accessory.options.watermarkRow.presentation.busy }
        XCTAssertEqual(try presets.preset(named: "Proof").quality, 55)
        XCTAssertEqual(accessory.slider.doubleValue, 83)
        XCTAssertNoThrow(try accessory.validateConfirmation())
        XCTAssertTrue(owner.sheets.isEmpty)
    }
}
