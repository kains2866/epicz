import AppKit
import XCTest
@testable import Flipic

final class DeliveryFolderTests: XCTestCase {
    @MainActor func testOnlyCompatibleCommandsAreEnabledAndOldResultsAreIgnored() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try DeliveryFolder(root)
        let menu = NSMenu()
        var replies: [(DeliveryAvailability.Access) -> Void] = []
        let cache = DeliveryAvailability { _, reply in replies.append(reply) }
        DeliveryFolder.populate(menu, folders: [folder], cache: cache)
        let copy = try XCTUnwrap(menu.items.first)
        let remove = try XCTUnwrap(menu.items.last?.submenu?.items.first)
        let compare = try XCTUnwrap(menu.items.compactMap(\.submenu).first?.items.first)
        XCTAssertEqual(replies.count, 1)
        XCTAssertFalse(cache.allows(copy))
        XCTAssertFalse(cache.allows(compare))
        XCTAssertTrue(cache.allows(remove))
        cache.invalidate()
        XCTAssertEqual(replies.count, 2)
        replies[1](.readOnly)
        replies[0](.writable)
        XCTAssertFalse(cache.allows(copy))
        XCTAssertTrue(cache.allows(compare))
        XCTAssertTrue(cache.allows(remove))
        XCTAssertTrue(copy.title.contains(DeliveryAvailability.Access.readOnly.label))
        cache.invalidate()
        replies.last?(.unavailable)
        XCTAssertFalse(cache.allows(copy))
        XCTAssertFalse(cache.allows(compare))
        XCTAssertTrue(cache.allows(remove))
        cache.invalidate()
        replies.last?(.writable)
        XCTAssertTrue(cache.allows(copy))
        XCTAssertTrue(cache.allows(compare))
        DeliveryFolder.populate(menu, folders: [folder], cache: cache)
        XCTAssertEqual(replies.count, 4)
    }

    @MainActor func testBackgroundProbeChecksBookmarkAndDirectoryIdentity() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let target = root.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let folder = try DeliveryFolder(target)
        let cache = DeliveryAvailability()
        let menu = NSMenu()
        DeliveryFolder.populate(menu, folders: [folder], cache: cache)
        let copy = try XCTUnwrap(menu.items.first)
        func waitForProbe() {
            let deadline = Date().addingTimeInterval(3)
            while copy.title.contains(DeliveryAvailability.Access.checking.label), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        waitForProbe()
        XCTAssertTrue(cache.allows(copy))
        let backup = root.appendingPathComponent("old", isDirectory: true)
        try fm.moveItem(at: target, to: backup)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        cache.invalidate()
        waitForProbe()
        XCTAssertFalse(cache.allows(copy))
        XCTAssertFalse(folder.availableForReading)
        try fm.removeItem(at: target)
        try fm.moveItem(at: backup, to: target)
        cache.invalidate()
        waitForProbe()
        XCTAssertTrue(cache.allows(copy))
    }
}
