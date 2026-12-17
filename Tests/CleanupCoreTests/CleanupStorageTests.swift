import SQLite3
import XCTest
@testable import CleanupCore

final class CleanupStorageTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default
    private var indexRoot: URL { base.appendingPathComponent("CleanupIndex", isDirectory: true) }
    private var decisions: URL { base.appendingPathComponent("CleanupDecisions", isDirectory: true) }

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: base.path) { try fm.removeItem(at: base) }
    }

    private func mode(_ file: URL) throws -> Int {
        try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
    }

    func testNewAndExistingStorageIsPrivate() async throws {
        let indexFiles = [base.appendingPathComponent("CleanupIndex.lock")] +
            ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"].map { indexRoot.appendingPathComponent($0) }
        let decisionFiles = ["decisions.lock", "decisions.sqlite"].map { decisions.appendingPathComponent($0) }
        for upgrade in [false, true] {
            if upgrade {
                for directory in [indexRoot, decisions] {
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
                }
                for file in indexFiles + decisionFiles {
                    if !fm.fileExists(atPath: file.path) { try Data().write(to: file) }
                    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                }
            }
            let index = CleanupIndex(root: indexRoot, retention: .forever)
            let ticket = await index.begin(namespace: "fixture")
            XCTAssertTrue(ticket.persistent)
            let store = try CleanupDecisionStore(directory: decisions)
            for directory in [indexRoot, decisions] { XCTAssertEqual(try mode(directory), 0o700) }
            for file in indexFiles + decisionFiles { XCTAssertEqual(try mode(file), 0o600, file.lastPathComponent) }
            try store.reset()
            XCTAssertEqual(try mode(decisionFiles[1]), 0o600)
            await index.end(ticket)
        }
    }

    func testStoresRejectLinksIncludingLocksSidecarsAndReset() async throws {
        let target = base.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for directory in [indexRoot, decisions] {
            try fm.createSymbolicLink(at: directory, withDestinationURL: target)
            try await assertUnavailable(directory)
            try fm.removeItem(at: directory)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let name = directory == indexRoot ? "index.sqlite" : "decisions.sqlite"
            let lock = directory == indexRoot ? base.appendingPathComponent("CleanupIndex.lock")
                                              : decisions.appendingPathComponent("decisions.lock")
            let files = [lock] + ["", "-journal", "-wal", "-shm"].map { directory.appendingPathComponent(name + $0) }
            let destination = target.appendingPathComponent("missing")
            for file in files {
                if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                try fm.createSymbolicLink(at: file, withDestinationURL: destination)
                try await assertUnavailable(directory)
                XCTAssertFalse(fm.fileExists(atPath: destination.path), file.lastPathComponent)
                try fm.removeItem(at: file)
            }
        }
    }

    func testLinkedParentAndAliasedDatabaseDoNotModifyTargets() async throws {
        let target = base.appendingPathComponent("target", isDirectory: true)
        let parent = base.appendingPathComponent("alias", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: parent, withDestinationURL: target)
        let index = CleanupIndex(root: parent.appendingPathComponent("index"), retention: .forever)
        let ticket = await index.begin(namespace: "fixture")
        XCTAssertTrue(ticket.unavailable)
        XCTAssertThrowsError(try CleanupDecisionStore(directory: parent.appendingPathComponent("decisions")))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: target.path).isEmpty)

        let original = target.appendingPathComponent("original")
        let data = Data("untouched".utf8)
        try data.write(to: original)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: original.path)
        try fm.createDirectory(at: indexRoot, withIntermediateDirectories: false)
        try fm.createDirectory(at: decisions, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: indexRoot.appendingPathComponent("index.sqlite"), withDestinationURL: original)
        try fm.linkItem(at: original, to: decisions.appendingPathComponent("decisions.sqlite"))
        try await assertUnavailable(indexRoot)
        try await assertUnavailable(decisions)
        XCTAssertEqual(try mode(original), 0o644)
        XCTAssertEqual(try Data(contentsOf: original), data)
    }

    private func assertUnavailable(_ directory: URL) async throws {
        if directory == indexRoot {
            let index = CleanupIndex(root: directory, retention: .forever, trash: { _ in
                XCTFail("Unsafe files must not trigger corrupt-index recovery")
                throw CleanupIndex.Failure.unavailable
            })
            let ticket = await index.begin(namespace: "fixture")
            XCTAssertTrue(ticket.unavailable)
        } else {
            XCTAssertThrowsError(try CleanupDecisionStore(directory: directory))
            XCTAssertThrowsError(try CleanupDecisionStore(directory: directory, resetting: true))
        }
    }

    func testTransientSQLiteWriterDoesNotLoseAnUpdate() async throws {
        let index = CleanupIndex(root: indexRoot, retention: .forever)
        let ticket = await index.begin(namespace: "fixture")
        let store = try CleanupDecisionStore(directory: decisions)
        for file in [indexRoot.appendingPathComponent("index.sqlite"), decisions.appendingPathComponent("decisions.sqlite")] {
            let locked = DispatchSemaphore(value: 0)
            let released = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                var db: OpaquePointer?
                XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
                XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
                locked.signal()
                Thread.sleep(forTimeInterval: 0.1)
                sqlite3_close(db)
                released.signal()
            }
            XCTAssertEqual(locked.wait(timeout: .now() + 5), .success)
            defer { XCTAssertEqual(released.wait(timeout: .now() + 5), .success) }
            if file.lastPathComponent == "index.sqlite" {
                try await index.commit([], scope: "all", checkpoint: 1, ticket: ticket)
            } else {
                try store.write(removing: [], adding: [])
            }
        }
    }
}
