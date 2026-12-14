import AppKit
import XCTest
@testable import Flipic

@MainActor
final class TrashBrowserRefreshTests: XCTestCase {
    private typealias Browser = TrashBrowserWindowController

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sample.jpg")
        try Data([1]).write(to: url)
        return url
    }

    func testReverseCompletionKeepsLatestRowsAndCount() throws {
        _ = NSApplication.shared
        var scans: [Browser.ScanCompletion] = []
        let browser = Browser(scan: { scans.append($0) })
        let url = try fixture()
        browser.startScan()
        browser.startScan()
        scans[1]([.init(url: url, date: Date(), place: "2", original: nil)])
        scans[0]([])
        XCTAssertEqual(browser.items.map(\.place), ["2"])
        XCTAssertEqual(browser.status.stringValue, L10n.f("trashbrowse.found", "找到 %d 张", 1))
    }

    func testRestoreMessageSurvivesRescanAndIsConsumedOnce() throws {
        _ = NSApplication.shared
        var scans: [Browser.ScanCompletion] = []
        let browser = Browser(scan: { scans.append($0) })
        let old = Browser.Found(url: try fixture(), date: Date(), place: "old", original: nil)
        browser.startScan()
        browser.finish(done: 1, total: 1)
        browser.startScan()
        let scanning = browser.status.stringValue
        scans[1]([old])
        XCTAssertTrue(browser.items.isEmpty)
        XCTAssertEqual(browser.status.stringValue, scanning)
        scans[2]([])
        scans[0]([old])
        XCTAssertTrue(browser.items.isEmpty)
        let restored = L10n.f("trashbrowse.restored", "已放回 %d 张", 1)
        XCTAssertEqual(browser.status.stringValue, restored)
        browser.startScan()
        scans[3]([])
        XCTAssertNotEqual(browser.status.stringValue, restored)
    }

    func testCloseInvalidatesPendingScanAndRestoreMessage() throws {
        _ = NSApplication.shared
        var scans: [Browser.ScanCompletion] = []
        let browser = Browser(scan: { scans.append($0) })
        browser.finish(done: 1, total: 1, blockedReason: "previous session")
        browser.window?.close()
        scans[0]([.init(url: try fixture(), date: Date(), place: "old", original: nil)])
        XCTAssertTrue(browser.items.isEmpty)
        browser.show()
        defer { browser.close() }
        scans[1]([])
        XCTAssertFalse(browser.status.stringValue.contains("previous session"))
    }

    func testThumbnailsRejectEarlierScanAndSamePathReplacement() throws {
        _ = NSApplication.shared
        let url = try fixture()
        var completions: [Browser.ThumbnailCompletion] = []
        let browser = Browser(scan: { complete in
            complete([.init(url: url, date: Date(), place: "test", original: nil)])
        }, thumbnail: { _, complete in completions.append(complete) })
        let image = NSImage(size: NSSize(width: 1, height: 1))
        browser.startScan()
        browser.loadThumb(browser.items[0])
        let old = try XCTUnwrap(completions.last)
        browser.startScan()
        browser.loadThumb(browser.items[0])
        old(image)
        XCTAssertNil(browser.thumbs[url])
        try Data([2]).write(to: url, options: .atomic)
        try XCTUnwrap(completions.last)(image)
        XCTAssertNil(browser.thumbs[url])
        browser.startScan()
        browser.loadThumb(browser.items[0])
        try XCTUnwrap(completions.last)(image)
        XCTAssertTrue(browser.thumbs[url] === image)
    }
}
