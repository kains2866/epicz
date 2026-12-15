import AppKit
import XCTest
@testable import Flipic

@MainActor
final class CleanupGridViewTests: XCTestCase {
    private func group(_ id: String) -> CleanupGridGroup {
        CleanupGridGroup(id: id, title: id, items: ["shared", id].map {
            CleanupGridItem(id: $0, title: $0, detail: "", locked: false, staged: false, suggested: false)
        })
    }

    func testVisibleThumbnailLimitAndCancellation() async {
        _ = NSApplication.shared
        let view = CleanupGridGroup.CleanupGridView(frame: NSRect(x: 0, y: 0, width: 800, height: 800))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.layoutIfNeeded()
        let started = expectation(description: "Four providers started")
        let cancelled = expectation(description: "Clearing cancelled the in-flight providers")
        started.expectedFulfillmentCount = 4
        cancelled.expectedFulfillmentCount = 4
        var count = 0
        view.show((1...100).map { group(String($0)) }, selected: []) { _, size in
            count += 1
            XCTAssertEqual(size, 360)
            started.fulfill()
            do { try await Task.sleep(nanoseconds: 5_000_000_000) }
            catch { cancelled.fulfill() }
            return nil
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(count, 4)
        view.clear()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(count, 4)
        withExtendedLifetime(window) {}
    }

    func testFocusedOccurrenceSurvivesInsertionAndResize() throws {
        _ = NSApplication.shared
        let view = CleanupGridGroup.CleanupGridView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.layoutIfNeeded()
        let groups = (1...20).map { group(String($0)) }
        view.onSelection = { _, _ in XCTFail("Programmatic changes must not notify the owner") }
        view.show(groups, selected: ["shared"]) { _, _ in nil }
        view.focus(group: "12")
        let path = IndexPath(item: 0, section: 11)
        XCTAssertEqual(view.grid.selectionIndexPaths, [path])
        let before = try XCTUnwrap(view.grid.collectionViewLayout?.layoutAttributesForItem(at: path)).frame
        XCTAssertTrue(view.grid.visibleRect.intersects(before))
        let offset = before.minY - view.grid.visibleRect.minY
        view.show([group("new")] + groups, selected: ["shared"]) { _, _ in nil }
        let moved = IndexPath(item: 0, section: 12)
        let after = try XCTUnwrap(view.grid.collectionViewLayout?.layoutAttributesForItem(at: moved)).frame
        XCTAssertEqual(after.minY - view.grid.visibleRect.minY, offset, accuracy: 1)
        window.setContentSize(NSSize(width: 340, height: 420))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.grid.visibleRect.intersects(try XCTUnwrap(view.grid.layoutAttributesForItem(at: moved)).frame))
        view.updateSelection(["shared", "12"])
        XCTAssertEqual(view.grid.selectionIndexPaths, [moved, IndexPath(item: 1, section: 12)])
        view.grid.selectionIndexPaths = [moved, IndexPath(item: 0, section: 1)]
        view.show(groups, selected: ["shared"]) { _, _ in nil }
        XCTAssertEqual(view.grid.selectionIndexPaths, [path, IndexPath(item: 0, section: 0)])
        view.clear()
        XCTAssertTrue(view.grid.selectionIndexPaths.isEmpty)
        XCTAssertEqual(view.grid.numberOfSections, 0)
    }
}
