import XCTest
@testable import Flipic

final class UpdateRecoveryTests: XCTestCase {
    func testRetryCleansAbandonedDownloadsAndKeepsRecoveryCopies() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let active = try Updater.newAttempt(in: root)
        let abandoned = root.appendingPathComponent("\(Int32.max)_\(UUID().uuidString)")
        let recovery = root.appendingPathComponent("\(Int32.max)_\(UUID().uuidString)/Previous.app")
        try fm.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
        _ = try Updater.newAttempt(in: root)
        XCTAssertTrue(fm.fileExists(atPath: active.path))
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        XCTAssertTrue(fm.fileExists(atPath: recovery.path))
    }

    func testInstallAndRecovery() throws {
        let fm = FileManager.default
        for failures: Set<Int> in [[], [1], [2], [2, 3]] {
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let dir = root.appendingPathComponent("attempt")
            let current = root.appendingPathComponent("Current.app")
            let staged = dir.appendingPathComponent("Update.app")
            let backup = dir.appendingPathComponent("Previous.app")
            try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            try fm.createDirectory(at: current, withIntermediateDirectories: false)
            try Data([1]).write(to: current.appendingPathComponent("marker"))
            try Data([2]).write(to: staged.appendingPathComponent("marker"))
            var step = 0
            let result = Updater.replace(current: current, staged: staged, in: dir) { from, to in
                step += 1
                if failures.contains(step) { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            switch result {
            case .success(let installed):
                XCTAssertTrue(failures.isEmpty)
                XCTAssertEqual(try Data(contentsOf: installed.appendingPathComponent("marker")), Data([2]))
            case .failure(let error):
                XCTAssertFalse(failures.isEmpty)
                Updater.cleanFailedAttempt(dir)
                let retained = failures.contains(3) ? backup : current
                XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent("marker")), Data([1]))
                if failures.contains(3) {
                    XCTAssertTrue(error.message.contains(backup.path))
                    let retry = try Updater.newAttempt(in: root)
                    XCTAssertNotEqual(retry, dir)
                    Updater.cleanFailedAttempt(retry)
                    XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("marker")), Data([1]))
                } else {
                    XCTAssertFalse(fm.fileExists(atPath: dir.path))
                }
            }
        }
    }
}
