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
        let seg = try XCTUnwrap(browser.subviews.compactMap { $0 as? GalleryModeSwitch }.first)
        let openButton = try XCTUnwrap(browser.subviews.compactMap { $0 as? NSButton }.first)
        let hairlines = browser.subviews.compactMap { $0 as? ThemeHairline }
        XCTAssertTrue(hairlines.contains { $0.frame.minY == browser.bounds.height - DeskBrowser.headerHeight })
        XCTAssertTrue(hairlines.contains { $0.frame.minY == DeskBrowser.footerHeight })
        XCTAssertEqual(DeskBrowser.headerHeight, 40)
        XCTAssertEqual(DeskBrowser.footerHeight, 36)
        XCTAssertEqual(seg.frame.height, 24)
        XCTAssertEqual(openButton.frame.height, 24)
        XCTAssertEqual(seg.frame.midY, openButton.frame.midY, accuracy: 0.5)
    }

    @MainActor func testDeskSidebarCellsAndGridTilesKeepReadableGeometry() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("memes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 60, bitsPerSample: 8,
                                      samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)
        let data = try XCTUnwrap(bitmap?.representation(using: .jpeg, properties: [:]))
        try data.write(to: folder.appendingPathComponent("sample-photo.jpg"))

        let browser = DeskBrowser(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        let photos = try DeskPhoto.scan(folder)
        browser.display(photos, selection: .init(selected: [photos[0].url], focus: photos[0].url), message: "")
        browser.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(browser.subviews.compactMap { $0 as? NSScrollView }.first)
        let grid = try XCTUnwrap(scroll.documentView as? NSCollectionView)
        grid.layoutSubtreeIfNeeded()
        let tile = try XCTUnwrap(grid.item(at: IndexPath(item: 0, section: 0)))
        tile.view.layoutSubtreeIfNeeded()
        let nameField = try XCTUnwrap(tile.textField)
        XCTAssertEqual(nameField.stringValue, "sample-photo.jpg")
        XCTAssertGreaterThanOrEqual(nameField.frame.height, 14, "tile filename must never be crushed by image view")
        XCTAssertGreaterThan(nameField.frame.width, 40)
    }

    @MainActor func testSecondaryWindowsKeepUnified40ptHeadersAndSafeInsets() throws {
        _ = NSApplication.shared
        func allSubviews(of root: NSView) -> [NSView] {
            root.subviews + root.subviews.flatMap(allSubviews(of:))
        }

        // 1. TrashBrowser: 40pt header & row thumbnail inset cleanly inside 10pt selection pill.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sampleURL = tmpDir.appendingPathComponent("trash-sample.jpg")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0, 0, 0, 0, 0]).write(to: sampleURL)
        let found = TrashBrowserWindowController.Found(url: sampleURL, date: Date(), place: "Desktop", original: nil)
        let trash = TrashBrowserWindowController(
            detailedScan: { reply in reply([found], nil) },
            thumbnail: { _, _ in }
        )
        let trashWindow = try XCTUnwrap(trash.window)
        let trashContent = try XCTUnwrap(trashWindow.contentView)
        trashWindow.setContentSize(NSSize(width: 780, height: 540))
        trashContent.layoutSubtreeIfNeeded()
        let trashHeader = try XCTUnwrap(trashContent.subviews.first { v in
            v.subviews.contains { $0 is ThemeHairline } && v.frame.maxY == trashContent.bounds.maxY
        })
        XCTAssertEqual(trashHeader.frame.height, 40, accuracy: 0.5)

        let trashTable = try XCTUnwrap(allSubviews(of: trashContent).compactMap { $0 as? NSTableView }.first)
        trash.startScan()
        trashContent.layoutSubtreeIfNeeded()
        trashTable.layoutSubtreeIfNeeded()
        if let rowView = trashTable.rowView(atRow: 0, makeIfNecessary: true),
           let cell = trashTable.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView,
           let thumb = cell.imageView {
            rowView.layoutSubtreeIfNeeded()
            cell.layoutSubtreeIfNeeded()
            let rect = thumb.convert(thumb.bounds, to: rowView)
            XCTAssertGreaterThanOrEqual(rect.minX, 14, "TrashBrowser thumbnail must sit inside the 10pt selection pill")
        }
        trash.close()

        // 2. FormatMismatch sheet: 40pt header and sheet title aligned at 20pt (no 72pt traffic-light gap).
        let mismatch = try XCTUnwrap(FormatMismatch.detect(sampleURL))
        let repair = FormatMismatchWindowController(items: [mismatch], folderName: "TestFolder") { _, _ in }
        let repairWindow = try XCTUnwrap(repair.window)
        let repairContent = try XCTUnwrap(repairWindow.contentView)
        repairContent.layoutSubtreeIfNeeded()
        let repairHeader = try XCTUnwrap(repairContent.subviews.first { v in
            v.subviews.contains { $0 is ThemeHairline } && v.frame.maxY == repairContent.bounds.maxY
        })
        XCTAssertEqual(repairHeader.frame.height, 40, accuracy: 0.5)
        let repairTitle = try XCTUnwrap(repairHeader.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(repairTitle.alignmentRect(forFrame: repairTitle.frame).minX, 20, accuracy: 1.0,
                       "Sheet header must not reserve traffic-light space")

        // 3. LUT panel: unified 40pt header height and non-clipping min height.
        let lut = EpiczLUTPanel()
        let lutWindow = try XCTUnwrap(lut.window)
        let lutContent = try XCTUnwrap(lutWindow.contentView)
        lutContent.layoutSubtreeIfNeeded()
        let lutHeader = try XCTUnwrap(lutContent.subviews.first { v in
            v.subviews.contains { $0 is ThemeHairline } && v.frame.maxY == lutContent.bounds.maxY
        })
        XCTAssertEqual(lutHeader.frame.height, 40, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(lutWindow.contentMinSize.height, 372)
    }

    @objc private func noop() {}
}
#endif
