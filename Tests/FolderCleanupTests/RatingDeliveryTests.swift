import AppKit
import XCTest
@testable import Flipic

final class RatingDeliveryTests: XCTestCase {
    @MainActor func testCancelAndHostCloseEndOnlyTheOwnedProgressSheet() throws {
        _ = NSApplication.shared
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        host.animationBehavior = .none
        defer { host.orderOut(nil) }
        let first = RatingDelivery.ProgressPanel(in: host, total: 3)
        let sheet = try XCTUnwrap(host.attachedSheet)
        host.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(first.cancelled.isSet)
        let second = RatingDelivery.ProgressPanel(in: host, total: 2)
        let current = try XCTUnwrap(host.attachedSheet)
        first.finish()
        XCTAssertTrue(host.attachedSheet === current)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: host)
        XCTAssertTrue(second.cancelled.isSet)
        second.finish()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(host.attachedSheet)
    }

    private func fixture(_ test: (URL, [URL], [RatingDelivery.Batch]) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let files = ["A.dng", "A.jpg", "A.xmp", "A.MOV", "B.jpg", "C.jpg"].map { root.appendingPathComponent($0) }
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        let folder = try DeliveryFolder(root)
        let first = root.appendingPathComponent(L10n.f("pro.splitFolder", "%d 星", 5), isDirectory: true)
        try fm.createDirectory(at: first, withIntermediateDirectories: false)
        try Data([42]).write(to: first.appendingPathComponent("A.jpg"))
        let batches = try [RatingDelivery.Batch(root: folder, stars: 5, urls: [files[0], files[1], files[4]]),
                           RatingDelivery.Batch(root: folder, stars: 3, urls: [files[5]])]
        try test(root, files, batches)
        for file in files { XCTAssertEqual(try Data(contentsOf: file), Data(file.lastPathComponent.utf8)) }
    }

    func testProgressMatchesTransferGroupsForCaseVariants() throws {
        try fixture { root, _, _ in
            let urls = ["Frame.dng", "frame.jpg"].map { root.appendingPathComponent($0) }
            for file in urls { try Data(file.lastPathComponent.utf8).write(to: file) }
            XCTAssertNil(RawFileSafety.uniquePair(in: urls))
            let batch = try RatingDelivery.Batch(root: DeliveryFolder(root), stars: 4, urls: urls)
            var updates = [Int]()
            let result = RatingDelivery.run([batch], progress: { updates.append($0.remaining) })
            XCTAssertEqual(result.failed, 0)
            XCTAssertEqual(result.completed, batch.count)
            XCTAssertEqual(updates, [1, 0])
        }
    }

    func testCancelBetweenGroupsKeepsTheWholeRenumberedPairAndOnlyRevealsSuccessfulFolders() throws {
        try fixture { root, files, batches in
            let stop = AtomicFlag()
            var updates = [Int]()
            let summary = RatingDelivery.run(batches, cancelled: { stop.isSet }, progress: { state in
                updates.append(state.completed)
                stop.set()
            })
            XCTAssertEqual(updates, [1])
            XCTAssertEqual(summary.completed, 1)
            XCTAssertEqual(summary.failed, 0)
            XCTAssertEqual(summary.remaining, 2)
            let target = batches[0].target
            XCTAssertEqual(summary.revealable, [target])
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("A.jpg")), Data([42]))
            for file in files.prefix(4) {
                let copy = target.appendingPathComponent("A 2." + file.pathExtension)
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: file))
            }
            XCTAssertFalse(RawFileSafety.pathExists(target.appendingPathComponent("B.jpg")))
            XCTAssertFalse(RawFileSafety.pathExists(batches[1].target))
            try FileManager.default.moveItem(at: target, to: root.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            XCTAssertTrue(summary.revealable.isEmpty)
        }
    }

    func testDiskFullInTheMiddleOfAGroupLeavesNoPartialCopy() throws {
        try fixture { _, _, batches in
            var writes = 0
            let summary = RatingDelivery.run(batches, copyFile: { source, destination in
                writes += 1
                if writes >= 2 {
                    try Data([1]).write(to: destination)
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try FileManager.default.copyItem(at: source, to: destination)
            })
            XCTAssertEqual(summary.completed, 0)
            XCTAssertEqual(summary.failed, 3)
            XCTAssertEqual(summary.remaining, 0)
            XCTAssertTrue(summary.revealable.isEmpty)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: batches[0].target.path), ["A.jpg"])
            XCTAssertNotNil(summary.failure)
        }
    }

    func testOfflineFolderIsNotRecreatedAndCancellationBeforeStartWritesNothing() throws {
        try fixture { _, _, batches in
            let before = RatingDelivery.run(batches, cancelled: { true })
            XCTAssertEqual(before.remaining, 3)
            XCTAssertFalse(RawFileSafety.pathExists(batches[1].target))
            try FileManager.default.removeItem(at: batches[0].target)
            let summary = RatingDelivery.run(batches)
            XCTAssertEqual(summary.failed, 2)
            XCTAssertEqual(summary.completed, 1)
            XCTAssertEqual(summary.revealable, [batches[1].target])
            XCTAssertFalse(RawFileSafety.pathExists(batches[0].target))
        }
    }
}
