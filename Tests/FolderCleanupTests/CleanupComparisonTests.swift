import AppKit
import XCTest
@testable import Flipic

final class CleanupComparisonTests: XCTestCase {
    @MainActor private func photo(_ width: Int = 800) throws -> CGImage {
        try XCTUnwrap(CGContext(data: nil, width: width, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
    }

    @MainActor private func group(_ count: Int) -> [CleanupComparisonItem] {
        (0..<count).map {
            CleanupComparisonItem(id: String($0), title: "Bildschirmaufnahme eines Sonnenuntergangs.jpg",
                                  detail: "800 × 600 · RAW + MOV + XMP · 3 MB\nمصدر الصورة\n2025-11-23 · 09:20",
                                  crop: $0 == 1 ? CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.6) : nil)
        }
    }

    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<100 where !ready() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(ready())
    }

    @MainActor func testZoomCropPreviewAndLargeGroupSelection() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let photo = try photo()
        var requests: [String] = []
        var selections: [Set<String>] = []
        view.onSelection = { selections.append($0) }
        view.show(group(200), selected: ["1"]) { id, pixels in
            XCTAssertGreaterThanOrEqual(pixels, 2048)
            requests.append(id)
            return photo
        }
        let panels = view.subviews.filter { $0.subviews.contains { $0 is ComparePane } }
        let images = panels.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        let checks = panels.flatMap(\.subviews).compactMap { $0 as? NSButton }
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(checks.count, 2)
        try await waitUntil { images.allSatisfy { $0.currentImage != nil } }
        XCTAssertEqual(requests.sorted(), ["0", "1"])
        for (width, height, appearance) in [(640, 420, NSAppearance.Name.aqua), (1280, 860, .darkAqua), (390, 340, .aqua)] {
            view.appearance = NSAppearance(named: appearance)
            view.setFrameSize(NSSize(width: width, height: height))
            view.layoutSubtreeIfNeeded()
            XCTAssertFalse(panels[0].frame.intersects(panels[1].frame))
            XCTAssertTrue(view.subviews.allSatisfy { view.bounds.contains($0.frame) })
            XCTAssertTrue(images.allSatisfy { $0.bounds.height > 100 && $0.accessibilityLabel()?.isEmpty == false })
            images[1].zoomIn()
            XCTAssertGreaterThan(images[0].viewState.zoom, 1)
            XCTAssertEqual(images[0].viewState.zoom, images[1].viewState.zoom, accuracy: 0.001)
            let box = try XCTUnwrap(images[0].debugOverlayLayer?.sublayers?.first)
            XCTAssertEqual(box.frame.minY, images[0].imageFrame.height * 0.1, accuracy: 0.01)
            XCTAssertEqual(box.frame.width, images[0].imageFrame.width * 0.5, accuracy: 0.01)
            XCTAssertNil(images[1].debugOverlayLayer)
            view.togglePreview()
            XCTAssertTrue(panels[0].isHidden)
            XCTAssertEqual(panels[1].frame.width, view.bounds.width)
            view.togglePreview()
            XCTAssertFalse(panels[0].isHidden)
        }
        let picker = try XCTUnwrap(view.subviews.compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertEqual(picker.numberOfItems, 199)
        picker.selectItem(at: 198)
        picker.sendAction(picker.action, to: picker.target)
        try await waitUntil { requests.count == 3 }
        XCTAssertEqual(requests.last, "199")
        XCTAssertNil(images[0].debugOverlayLayer)
        XCTAssertEqual(checks[1].state, .off)
        checks[1].performClick(nil)
        XCTAssertEqual(selections, [["1", "199"]])
        view.updateSelection(["0"])
        XCTAssertEqual(checks[0].state, .on)
        XCTAssertEqual(checks[1].state, .off)
        XCTAssertEqual(selections.count, 1)
        let modes = try XCTUnwrap(view.subviews.compactMap { $0 as? NSSegmentedControl }.first { $0.label(forSegment: 0) == "A" })
        for segment in [0, 2, 1] {
            modes.selectedSegment = segment
            modes.sendAction(modes.action, to: modes.target)
            XCTAssertEqual(panels.map(\.isHidden), [segment == 2, segment == 0])
        }
    }

    @MainActor func testClearCancelsAndRejectsLateImages() async throws {
        _ = NSApplication.shared
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 640, height: 420))
        let old = try photo(900), new = try photo(720)
        var pending: [CheckedContinuation<Void, Never>] = []
        var cancelled = 0
        view.show(group(2), selected: []) { _, _ in
            await withCheckedContinuation { pending.append($0) }
            if Task.isCancelled { cancelled += 1 }
            return old
        }
        try await waitUntil { pending.count == 2 }
        view.show(self.group(1), selected: []) { _, _ in new }
        let images = view.subviews.flatMap(\.subviews).compactMap { ($0 as? ComparePane)?.imageView }
        try await waitUntil { images.first?.currentImage?.width == 720 }
        pending.forEach { $0.resume() }
        try await waitUntil { cancelled == 2 }
        XCTAssertEqual(images.compactMap { $0.currentImage?.width }, [720])
        view.clear()
        view.togglePreview()
        XCTAssertTrue(images.allSatisfy { $0.currentImage == nil })
        XCTAssertTrue(view.subviews.allSatisfy(\.isHidden))
    }
}
