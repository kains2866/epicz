#if DEBUG
import AppKit
import XCTest
@testable import Flipic

final class LibraryOriginalPanelTests: XCTestCase {
    @MainActor func testCancelledDelayCannotDisplaceTheNextProgressOrItsError() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .titled, backing: .buffered, defer: true)
        host.isReleasedWhenClosed = false
        host.alphaValue = 0
        host.orderFront(nil)
        let panel = LibraryOriginalPanel()
        defer { panel.cancel(); host.close() }
        let item = FakeAssets(count: 1).item(at: 0)
        let destination = try LibraryOriginalDestination(directory)
        var delays = [CheckedContinuation<Void, Never>]()
        panel.waitForProgress = { await withCheckedContinuation { delays.append($0) } }
        func start(_ fixture: OriginalFixtureAccess) {
            panel.access = fixture
            panel.start(item, destination: destination, companions: false, window: host) { host.isVisible }
        }
        func waitUntil(_ ready: () -> Bool) async throws {
            for _ in 0..<200 where !ready() { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(ready())
        }
        let first = OriginalFixtureAccess(item: item, pause: true)
        start(first)
        XCTAssertNotNil(AppDelegate.updateBlocker(in: NSApp), "Queued export must block installation before its first callback")
        try await waitUntil { delays.count == 1 && first.isPending }
        XCTAssertNil(host.attachedSheet)
        panel.cancel()
        let second = OriginalFixtureAccess(item: item, pause: true)
        start(second)
        try await waitUntil { delays.count == 2 && second.isPending }
        delays.removeLast().resume()
        try await waitUntil { host.attachedSheet != nil }
        let progress = try XCTUnwrap(host.attachedSheet)
        delays.removeLast().resume()
        await Task.yield()
        XCTAssertTrue(host.attachedSheet === progress)
        XCTAssertTrue(first.wasCancelled)
        XCTAssertNotNil(AppDelegate.updateBlocker(in: NSApp), "Old cancellation must not release the new transfer")
        let delegate = AppDelegate()
        var replies = [Bool]()
        XCTAssertEqual(delegate.checkTermination(NSApp) { replies.append($0) }, .terminateLater)
        XCTAssertTrue(replies.isEmpty)
        second.fail()
        try await waitUntil { !panel.isBusy && host.attachedSheet != nil && host.attachedSheet !== progress }
        XCTAssertEqual(host.sheets.count, 1)
        if let error = host.attachedSheet { host.endSheet(error) }
        try await waitUntil { host.attachedSheet == nil && !replies.isEmpty }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertEqual(replies, [true])
        XCTAssertNil(AppDelegate.updateBlocker(in: NSApp))
    }
}
#endif
