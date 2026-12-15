import XCTest
import SQLite3
@testable import CleanupCore

final class CleanupDecisionTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let a = CleanupKey(id: "library/A", version: "1")
    private let b = CleanupKey(id: "library/B", version: "1")

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor func testReopenAndDirectEdgesAcrossAlbums() throws {
        let c = CleanupKey(id: "library/C", version: "1")
        let d = CleanupKey(id: "library/D", version: "1")
        let e = CleanupKey(id: "library/E", version: "1")
        let f = CleanupKey(id: "library/F", version: "1")
        do {
            let model = try CleanupDecisions(directory: directory)
            XCTAssertThrowsError(try CleanupDecisions(directory: directory))
            try model.setLocked(true, for: a)
            try model.setSeen(true, for: a)
            try model.setDecision(.keepBoth, between: a, and: b)
            try model.setDecision(.keepBoth, between: b, and: a)
            try model.setDecision(.notSimilar, between: a, and: e)
            try model.setStaged(true, for: [c])
            XCTAssertEqual(model.history.count, 5)
        }
        let model = try CleanupDecisions(directory: directory)
        let otherAlbum = CleanupKey(id: a.id, version: a.version)
        XCTAssertTrue(model.isLocked(otherAlbum))
        XCTAssertFalse(model.isLocked(.init(id: "other/A", version: "1")))
        XCTAssertFalse(model.isPending(b, otherAlbum))
        XCTAssertFalse(model.isPending(a, c))
        XCTAssertTrue(model.isPending(a, d))
        XCTAssertFalse(model.isPending(e, a))
        XCTAssertTrue(model.isPending(e, f))
        XCTAssertTrue(model.isPending(a, e, exact: true))
        XCTAssertThrowsError(try model.setDecision(.notSimilar, between: b, and: d, exact: true))
        XCTAssertThrowsError(try model.setStaged(true, for: [b, d]))
        XCTAssertEqual(model.staged, [c])
        let replaced = CleanupKey(id: a.id, version: "2")
        XCTAssertTrue(model.isLocked(replaced))
        XCTAssertFalse(model.isSeen(replaced))
        XCTAssertTrue(model.isPending(replaced, e))
        XCTAssertFalse(model.isStaged(.init(id: c.id, version: "2")))
    }

    @MainActor func testEphemeralLimitedScanPreservesPersistentDraft() throws {
        do {
            let model = try CleanupDecisions(directory: directory)
            try model.setStaged(true, for: [a, b])
        }
        let limited = try CleanupDecisions(directory: nil)
        try limited.setSeen(true, for: a)
        XCTAssertTrue(try CleanupDecisions(directory: nil).history.isEmpty)
        let reopened = try CleanupDecisions(directory: directory)
        XCTAssertEqual(reopened.staged, [a, b])
        XCTAssertFalse(reopened.isSeen(a))
    }

    @MainActor func testProtectionCompletionUndoAndReset() throws {
        let model = try CleanupDecisions(directory: nil)
        try model.setStaged(true, for: [a])
        try model.setLocked(true, for: a)
        XCTAssertFalse(model.isStaged(a))
        XCTAssertThrowsError(try model.setStaged(true, for: [a]))
        try model.setLocked(false, for: a)
        XCTAssertTrue(model.staged.isEmpty)
        try model.setDecision(.later, between: a, and: b)
        try model.setDecision(.completed, between: b, and: a)
        XCTAssertFalse(model.isPending(a, b))
        try model.undo()
        XCTAssertEqual(model.decision(b, a), .later)
        try model.remove(XCTUnwrap(model.history.first))
        XCTAssertTrue(model.isPending(a, b))
        try model.undo()
        try model.reset()
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertFalse(model.canUndo)
    }

    @MainActor func testFailedLockRollsBackDraftAndPausesDeletion() throws {
        let model = try CleanupDecisions(directory: directory)
        try model.setStaged(true, for: [a])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("decisions.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail BEFORE INSERT ON decisions BEGIN SELECT RAISE(ABORT,'full'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try model.setLocked(true, for: a))
        XCTAssertFalse(model.canDelete)
        XCTAssertFalse(model.isLocked(a))
        XCTAssertTrue(model.isStaged(a))
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail", nil, nil, nil), SQLITE_OK)
        try model.setSeen(true, for: b)
        XCTAssertFalse(model.canDelete)
        try model.setLocked(true, for: a)
        XCTAssertTrue(model.canDelete)
    }

    @MainActor func testOverlappingKeepsAndResetSurviveReopen() throws {
        let c = CleanupKey(id: "volume/resource", version: "digest")
        do {
            let model = try CleanupDecisions(directory: directory)
            try model.setStaged(true, for: [c])
            try model.setDecision(.keepBoth, between: a, and: c)
            try model.setDecision(.keepBoth, between: b, and: c)
            XCTAssertTrue(model.staged.isEmpty)
            try model.setDecision(nil, between: c, and: a)
            XCTAssertTrue(model.isKept(c))
            XCTAssertFalse(model.isKept(a))
        }
        do {
            let model = try CleanupDecisions(directory: directory)
            XCTAssertTrue(model.isKept(c))
            try model.reset()
        }
        XCTAssertTrue(try CleanupDecisions(directory: directory).history.isEmpty)
    }
}
