#if !FLIPIC_PRO
import AppKit
import XCTest
@testable import Flipic

final class DeskPreviewTests: XCTestCase {
    @MainActor func testRebuildDropsPanesAndRejectsAReplacementAtTheSamePath() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.jpg"), b = root.appendingPathComponent("b.jpg")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 25, bitsPerSample: 8,
                                      samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)
        let data = try XCTUnwrap(bitmap?.representation(using: .jpeg, properties: [:]))
        try data.write(to: a)
        try data.write(to: b)
        let browser = DeskBrowser(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        var deliveries: [(CGImage?) -> Void] = []
        browser.requestPreview = { _, _, deliver in deliveries.append(deliver) }
        let image = try XCTUnwrap(bitmap?.cgImage)
        let preview = try XCTUnwrap(browser.subviews.compactMap { $0 as? CompareView }.first)
        let photos = try DeskPhoto.scan(root).sorted { $0.url.path < $1.url.path }
        browser.display(photos, selection: .init(selected: [a], focus: a), message: "")
        browser.show(.single)
        let first = try XCTUnwrap(preview.panes.first)
        browser.navigate(1)
        XCTAssertFalse(preview.panes.contains(first))
        browser.navigate(-1)
        XCTAssertFalse(preview.panes.contains(first))
        XCTAssertEqual(deliveries.count, 3)
        deliveries.removeLast()(image)
        deliveries.removeLast()(image)
        deliveries.removeLast()(nil)
        XCTAssertFalse(first.debugInfo.contains("⚠︎"))
        XCTAssertTrue(preview.panes.first?.imageView.currentImage === image)
        browser.navigate(1)
        let detached = try XCTUnwrap(preview.panes.first)
        browser.show(.grid)
        deliveries.removeLast()(image)
        XCTAssertNil(detached.imageView.currentImage)
        XCTAssertTrue(preview.panes.isEmpty)
        browser.navigate(-1)
        browser.show(.compare)
        let reused = try XCTUnwrap(preview.panes.first)
        XCTAssertEqual(reused.url, a)
        reused.url = b // An A completion must not paint the same pane after reassignment.
        deliveries.removeLast()(image)
        deliveries.removeLast()(image)
        XCTAssertNotNil(preview.panes.last?.imageView.currentImage)
        XCTAssertNil(reused.imageView.currentImage)
        browser.show(.compare)
        try data.write(to: a, options: .atomic)
        deliveries.removeLast()(image)
        deliveries.removeLast()(nil)
        XCTAssertFalse(try XCTUnwrap(preview.panes.first).debugInfo.contains("⚠︎"))
        XCTAssertEqual(preview.panes.first?.url, a)
        XCTAssertNotNil(preview.panes.last?.imageView.currentImage)
        XCTAssertNil(preview.panes.first?.imageView.currentImage)
    }

    @MainActor func testGalleryModeSwitchAndDeskHeaderMatchUnified24ptScale() throws {
        _ = NSApplication.shared
        let switcher = GalleryModeSwitch(target: self, action: #selector(noop), options: [
            ("rectangle.split.2x1", "Parallel"),
            ("rectangle.lefthalf.filled", "Split"),
            ("arrow.left.arrow.right", "Alternate"),
        ])
        XCTAssertEqual(switcher.intrinsicContentSize.height, 24)

        let browser = DeskBrowser(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        browser.layoutSubtreeIfNeeded()
        let seg = try XCTUnwrap(browser.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        let openButton = try XCTUnwrap(browser.subviews.compactMap { $0 as? NSButton }.first)
        let hairline = try XCTUnwrap(browser.subviews.compactMap { $0 as? ThemeHairline }.first)
        XCTAssertEqual(hairline.frame.minY, browser.bounds.height - DeskBrowser.headerHeight)
        XCTAssertEqual(DeskBrowser.headerHeight, 40)
        XCTAssertEqual(seg.frame.height, 24)
        XCTAssertEqual(openButton.frame.height, 24)
        XCTAssertEqual(seg.frame.midY, openButton.frame.midY, accuracy: 0.5)
    }

    @objc private func noop() {}
}
#endif
