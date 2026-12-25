import AppKit
import XCTest
@testable import Flipic

@MainActor
final class CleanupGridViewTests: XCTestCase {
    private func group(_ id: String) -> CleanupGridGroup {
        CleanupGridGroup(id: id, title: id, items: ["shared", id].map {
            CleanupGridItem(id: $0, title: $0, detail: "", staged: false, suggested: false)
        })
    }

    private func single(_ number: Int) -> CleanupGridGroup {
        let photo = CleanupGridItem(id: "photo-\(number)", title: "\(number).jpg", detail: "512 KB · 1200 × 800",
                                    staged: true, suggested: false)
        return CleanupGridGroup(id: "row-\(number)", title: "Pending", items: [photo])
    }

    private func makeGrid(width: CGFloat = 640, height: CGFloat = 420) -> (NSWindow, CleanupGridView) {
        _ = NSApplication.shared
        let view = CleanupGridView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.layoutIfNeeded()
        return (window, view)
    }

    func testFlatRowsShareOneHeaderlessSectionAndOpenTheirOwnGroup() throws {
        let (window, view) = makeGrid()
        defer { withExtendedLifetime(window) {} }
        let rows = (0..<8).map(single)
        let grid = view.grid
        let unavailable = CleanupGridGroup(id: "missing", title: "Pending", items: [])
        view.show([unavailable] + rows, selected: [], flat: true) { _, _ in nil }
        XCTAssertEqual(grid.numberOfSections, 1)
        XCTAssertEqual(grid.numberOfItems(inSection: 0), rows.count)
        XCTAssertTrue(grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader).isEmpty)
        let first = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let path = IndexPath(item: 1, section: 0)
        let second = try XCTUnwrap(grid.layoutAttributesForItem(at: path)).frame
        XCTAssertEqual(first.minY, second.minY)
        XCTAssertLessThan(first.maxX, second.minX)

        var selection: (String, Set<String>)?
        view.onSelection = { selection = ($0, $1) }
        grid.selectionIndexPaths = [path]
        grid.delegate?.collectionView?(grid, didSelectItemsAt: [path])
        XCTAssertEqual(selection?.0, "row-1")
        XCTAssertEqual(selection?.1, ["photo-1"])

        final class Click: NSClickGestureRecognizer {
            var point = NSPoint.zero
            override func location(in view: NSView?) -> NSPoint { point }
        }
        let click = Click()
        click.point = NSPoint(x: second.midX, y: second.midY)
        let open = try XCTUnwrap(grid.gestureRecognizers.compactMap { $0 as? NSClickGestureRecognizer }
            .first { $0.numberOfClicksRequired == 2 })
        var opened: String?
        view.onOpen = { group, photo in
            opened = group
            XCTAssertEqual(photo, "photo-1")
        }
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(open.action), to: open.target, from: click))
        XCTAssertEqual(opened, "row-1")

        view.show(rows, selected: ["photo-1"]) { _, _ in nil }
        XCTAssertEqual(grid.numberOfSections, rows.count)
        XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 0, section: 1)])
        XCTAssertFalse(grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader).isEmpty)

        view.show([single(0)], selected: [], flat: true) { _, _ in nil }
        view.onSelection = { _, _ in XCTFail("a delayed deselection must not retarget the new section") }
        grid.delegate?.collectionView?(grid, didDeselectItemsAt: [IndexPath(item: 0, section: 6)])
    }

    func testFlatFocusAndScrollFollowRowAcrossInsertionAndResize() throws {
        let (window, view) = makeGrid()
        let rows = (0..<60).map(single)
        let selected: Set<String> = ["photo-0", "photo-38"]
        let grid = view.grid
        view.onSelection = { _, _ in XCTFail("Restoring focus must not notify the owner") }
        view.show(rows, selected: selected, flat: true) { _, _ in nil }
        view.focus(group: "row-38")
        let before = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: 38, section: 0))).frame
        XCTAssertTrue(grid.visibleRect.intersects(before))
        let offset = before.minY - grid.visibleRect.minY
        view.show([single(100)] + rows, selected: selected, flat: true) { _, _ in nil }
        let moved = IndexPath(item: 39, section: 0)
        let after = try XCTUnwrap(grid.layoutAttributesForItem(at: moved)).frame
        XCTAssertEqual(after.minY - grid.visibleRect.minY, offset, accuracy: 1)
        XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 1, section: 0), moved])
        window.setContentSize(NSSize(width: 440, height: 420))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(grid.visibleRect.intersects(try XCTUnwrap(grid.layoutAttributesForItem(at: moved)).frame))
        view.updateSelection(["photo-38"])
        XCTAssertEqual(grid.selectionIndexPaths, [moved])
    }

    func testContextMenuSynchronizesSelectionAndTargetsClickedOccurrence() throws {
        let (window, view) = makeGrid()
        let grid = view.grid
        let menu = NSMenu()
        var calls: [String] = []
        var selection: Set<String> = []
        view.onSelection = { group, ids in
            calls.append("selection-\(group)")
            selection = ids
        }
        view.contextMenu = { group, ids in
            calls.append("menu-\(group)")
            XCTAssertEqual(selection, ids)
            return menu
        }
        func rightClick(_ point: NSPoint) throws -> NSMenu? {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: grid.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            return grid.menu(for: event)
        }
        func clickItem(_ path: IndexPath) throws {
            let frame = try XCTUnwrap(grid.layoutAttributesForItem(at: path)).frame
            XCTAssertTrue(try rightClick(NSPoint(x: frame.midX, y: frame.midY)) === menu)
        }
        let first = IndexPath(item: 0, section: 0)
        let second = IndexPath(item: 1, section: 0)
        view.show((0..<3).map(single), selected: ["photo-0", "photo-1"], flat: true) { _, _ in nil }
        try clickItem(second)
        XCTAssertEqual(calls, ["selection-row-1", "menu-row-1"])
        XCTAssertEqual(selection, ["photo-0", "photo-1"])
        XCTAssertEqual(grid.selectionIndexPaths, [first, second])
        calls.removeAll()
        XCTAssertNil(try rightClick(.zero))
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(grid.selectionIndexPaths, [first, second])

        let third = IndexPath(item: 2, section: 0)
        try clickItem(third)
        XCTAssertEqual(calls, ["selection-row-2", "menu-row-2"])
        XCTAssertEqual(selection, ["photo-2"])
        XCTAssertEqual(grid.selectionIndexPaths, [third])
        calls.removeAll()
        view.show([group("a"), group("b")], selected: ["shared", "a"]) { _, _ in nil }
        let otherOccurrence = IndexPath(item: 0, section: 1)
        try clickItem(otherOccurrence)
        XCTAssertEqual(calls, ["selection-b", "menu-b"])
        XCTAssertEqual(selection, ["shared"])
        XCTAssertEqual(grid.selectionIndexPaths, [otherOccurrence])
    }

    func testBadgesStayOnLandscapeAndPortraitImagesAcrossAppearanceChanges() async throws {
        let (window, view) = makeGrid()
        let loaded = expectation(description: "Landscape and portrait previews")
        loaded.expectedFulfillmentCount = 2
        let kept = CleanupGridItem(id: "photo-0", title: "0.jpg", detail: "512 KB · 1200 × 800",
                                   kept: true, staged: false, suggested: true)
        let rows = [CleanupGridGroup(id: "row-0", title: cleanupText("kept"), items: [kept]), single(1)]
        view.show(rows, selected: ["photo-0"], flat: true) { id, _ in
            let landscape = id == "photo-0"
            let context = CGContext(data: nil, width: landscape ? 300 : 100, height: landscape ? 100 : 300,
                                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            loaded.fulfill()
            return context?.makeImage()
        }
        await fulfillment(of: [loaded], timeout: 2)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: appearance)
            window.layoutIfNeeded()
            for index in 0...1 {
                let cell = try XCTUnwrap(view.grid.item(at: IndexPath(item: index, section: 0))).view
                let preview = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSImageView }.first)
                let badges = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSStackView }.first)
                let status = index == 0 ? cleanupText("kept") : L10n.t("cleanup.ui.pending", "待删除")
                let labels = badges.arrangedSubviews.compactMap { $0 as? NSStackView }
                    .flatMap(\.arrangedSubviews).compactMap { ($0 as? NSTextField)?.stringValue }
                XCTAssertEqual(labels, [status])
                let item = rows[index].items[0]
                let summary = "\(item.title), \(item.detail), \(status)"
                XCTAssertEqual(cell.accessibilityLabel(), summary)
                XCTAssertEqual(cell.toolTip, summary)
                XCTAssertEqual(preview.frame.width / preview.frame.height, index == 0 ? 3 : 1 / 3, accuracy: 0.03)
                XCTAssertFalse(badges.isHidden || badges.frame.isEmpty)
                XCTAssertTrue(preview.frame.contains(badges.frame), "\(badges.frame) outside \(preview.frame)")
                XCTAssertEqual(cell.layer?.borderWidth, index == 0 ? 2 : 0)
                cell.effectiveAppearance.performAsCurrentDrawingAppearance {
                    XCTAssertEqual(cell.layer?.borderColor, NSColor.controlAccentColor.cgColor)
                }
            }
        }
    }

    func testVisibleThumbnailLimitAndCancellation() async {
        let (window, view) = makeGrid(width: 800, height: 800)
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
        let (window, view) = makeGrid()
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

    func testGroupedDeckPacksPairCardsInTwoColumnsAndSpansLargerGroups() throws {
        let (window, view) = makeGrid(width: 1040, height: 720)
        defer { withExtendedLifetime(window) {} }
        let triple = CleanupGridGroup(id: "triple", title: "Burst", items: ["t0", "t1", "t2"].map {
            CleanupGridItem(id: $0, title: $0, detail: "", staged: false, suggested: false)
        })
        view.show([group("p1"), group("p2"), triple], selected: []) { _, _ in nil }
        view.layoutSubtreeIfNeeded()
        let firstPair = try XCTUnwrap(view.grid.layoutAttributesForSupplementaryElement(
            ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0))).frame
        let secondPair = try XCTUnwrap(view.grid.layoutAttributesForSupplementaryElement(
            ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 1))).frame
        let wideBurst = try XCTUnwrap(view.grid.layoutAttributesForSupplementaryElement(
            ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 2))).frame
        XCTAssertEqual(firstPair.minY, secondPair.minY, accuracy: 1)
        XCTAssertLessThan(firstPair.maxX, secondPair.minX)
        XCTAssertGreaterThan(wideBurst.minY, firstPair.maxY)
        XCTAssertGreaterThan(wideBurst.width, firstPair.width * 1.5)

        window.setContentSize(NSSize(width: 640, height: 720))
        view.layoutSubtreeIfNeeded()
        let narrowFirst = try XCTUnwrap(view.grid.layoutAttributesForSupplementaryElement(
            ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0))).frame
        let narrowSecond = try XCTUnwrap(view.grid.layoutAttributesForSupplementaryElement(
            ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 1))).frame
        XCTAssertEqual(narrowFirst.minX, narrowSecond.minX, accuracy: 1)
        XCTAssertGreaterThan(narrowSecond.minY, narrowFirst.maxY)
    }
}
