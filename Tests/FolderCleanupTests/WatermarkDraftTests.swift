import AppKit
import XCTest
@testable import Flipic

@MainActor
final class WatermarkDraftTests: XCTestCase {
    func testConcurrentModificationNeverOverwritesTheSavedStyle() throws {
        let store = try fixture()
        let other = WatermarkStore(directory: store.directory)
        let draft = WatermarkStore(drafting: store)
        var local = draft.styles[0]
        local.name = ""
        local.text = "My change"
        draft.update(local)
        var external = other.styles[0]
        external.text = "External change"
        other.update(external)
        XCTAssertThrowsError(try store.apply(draft)) { XCTAssertTrue($0 is WatermarkStore.DraftError) }
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(WatermarkStore(directory: store.directory).styles[0], external)
        try store.apply(draft, asCopies: true)
        XCTAssertEqual(store.styles[0], external)
        XCTAssertEqual(store.styles.last?.text, local.text)
        XCTAssertNotEqual(store.styles.last?.id, local.id)
        XCTAssertEqual(store.styles.last?.name, L10n.f("wm.copyName", "%@ 副本", local.displayName))
    }

    func testUpdateResolutionKeepsWatermarkDraftUntilExplicitDiscard() throws {
        let store = try fixture()
        let original = store.styles
        let editor = WatermarkEditor(store: store)
        editor.prepare(selecting: nil)
        editor.showWindow(nil)
        let window = try XCTUnwrap(editor.window)
        defer { window.close() }
        editor.debugType("Pending watermark")
        var resumes = 0
        let resolve = try XCTUnwrap(AppDelegate.updateBlocker(in: NSApp)?.resolve)
        resolve { resumes += 1 }
        let prompt = try XCTUnwrap(window.attachedSheet)
        window.endSheet(prompt, returnCode: .alertSecondButtonReturn)
        WatermarkSelfTest.spin(0.45)
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(resumes, 0)
        resolve { resumes += 1 }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertThirdButtonReturn)
        WatermarkSelfTest.spin(2) { resumes == 1 }
        XCTAssertEqual(resumes, 1)
        XCTAssertNil(AppDelegate.updateBlocker(in: NSApp))
        XCTAssertEqual(store.styles, original)
    }

    func testFailureDoesNotPublishDraftOrChangeSavedStyle() throws {
        let store = try fixture()
        let editor = WatermarkEditor(store: store)
        editor.prepare(selecting: nil)
        let saved = store.styles
        editor.debugType("Unsaved text")
        try FileManager.default.removeItem(at: store.directory.appendingPathComponent("styles.json"))
        XCTAssertThrowsError(try store.apply(editor.store))
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(store.styles, saved)
    }
    private func fixture() throws -> WatermarkStore {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WatermarkStore(directory: directory)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return store
    }

    func testTypingAndSliderStayLocalAndRefreshOnlySelectedStyleOnApply() throws {
        let store = try fixture()
        let original = store.styles
        let changed = WatermarkRowView(job: nil, memoryKey: nil, store: store)
        changed.debugSelect(1)
        let other = WatermarkRowView(job: nil, memoryKey: nil, store: store)
        other.debugSelect(2)
        let frozen = WatermarkRowView(job: WatermarkJob(style: original[0]), memoryKey: nil, store: store)
        var deliveries = [0, 0, 0]
        for (i, row) in [changed, other, frozen].enumerated() {
            row.onChange = { deliveries[i] += 1 }
        }
        let notifications = expectation(forNotification: WatermarkStore.didChange, object: nil)
        notifications.assertForOverFulfill = true
        let editor = WatermarkEditor(store: store)
        editor.prepare(selecting: original[0].id)
        let identity = try XCTUnwrap(RawFileSafety.FileIdentity(at: store.directory.appendingPathComponent("styles.json")))
        for n in 1...20 { editor.debugType("Draft \(n)") }
        for n in 1...10 {
            editor.opacitySlider.doubleValue = Double(n) / 10
            editor.opacitySlider.sendAction(editor.opacitySlider.action, to: editor)
        }
        XCTAssertEqual(editor.store.styles[0].text, "Draft 20")
        XCTAssertEqual(editor.store.styles[0].opacity, 1)
        editor.undo(nil)
        XCTAssertEqual(editor.store.styles[0].opacity, original[0].opacity)
        XCTAssertEqual(editor.store.styles[0].text, "Draft 20")
        editor.undo(nil)
        XCTAssertEqual(editor.store.styles, original)
        editor.redo(nil)
        XCTAssertTrue(identity.stillMatches(store.directory.appendingPathComponent("styles.json")))
        XCTAssertEqual(deliveries, [0, 0, 0])
        XCTAssertEqual(store.styles, original)
        editor.applyChanges()
        wait(for: [notifications], timeout: 1)
        XCTAssertEqual(deliveries, [1, 0, 0])
        XCTAssertEqual(WatermarkStore(directory: store.directory).styles[0].text, "Draft 20")
        XCTAssertEqual(changed.field.stringValue, "Draft 20")
        XCTAssertEqual(frozen.job, WatermarkJob(style: original[0]))
    }

    func testCancelDiscardsStructuralChangesAndUnpublishedLogos() throws {
        let store = try fixture()
        let editor = WatermarkEditor(store: store)
        editor.prepare(selecting: nil)
        let original = store.styles
        editor.skipDeleteConfirm = true
        editor.deleteStyle()
        editor.duplicateStyle()
        editor.resetBuiltIns()
        editor.addStyle()
        let image = store.directory.appendingPathComponent("source.png")
        WatermarkSelfTest.makeLogoPNG(image)
        editor.kindSeg.selectedSegment = 1
        editor.debugCommit()
        editor.debugSetImage(image)
        let id = try XCTUnwrap(editor.selectedID)
        let file = try XCTUnwrap(editor.store.style(id: id)?.imageFile)
        XCTAssertNotNil(editor.store.logoImage(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.logoURL(file).path))
        editor.cancelChanges()
        XCTAssertEqual(store.styles, original)
        XCTAssertEqual(WatermarkStore(directory: store.directory).styles, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.logoURL(file).path))
        editor.prepare(selecting: nil)
        XCTAssertFalse(editor.hasChanges)
        editor.addStyle()
        editor.kindSeg.selectedSegment = 1
        editor.debugCommit()
        editor.debugSetImage(image)
        let saved = try XCTUnwrap(editor.selectedID)
        editor.applyChanges()
        XCTAssertEqual(store.style(id: saved)?.imageFile, file)
        store.remove(id: saved)
        XCTAssertNotNil(WatermarkStore(directory: store.directory).logoImage(file))
    }
}
