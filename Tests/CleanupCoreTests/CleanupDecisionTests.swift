import XCTest
import SQLite3
@testable import CleanupCore

final class CleanupDecisionTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let a = CleanupKey(id: "library/A", version: "1")
    private let b = CleanupKey(id: "library/B", version: "1")

    @MainActor func testOverridingKeepStagesOnlyTheChosenPhotoAndCanBeUndone() throws {
        let model = try CleanupDecisions(directory: directory)
        let c = CleanupKey(id: "library/C", version: "1")
        try model.setDecision(.keepBoth, between: a, and: b)
        let items = [a, b, c].map { CleanupDeletionItem(key: $0, bytes: 1) }
        let plan = CleanupDeletionPlan(items: items, groups: [[b, c]], requested: [b], decisions: model, allowKeepOverride: true)
        XCTAssertEqual(plan.keys, [b])
        XCTAssertEqual(plan.overriddenKeeps, [b])
        XCTAssertThrowsError(try plan.stage(in: model))
        XCTAssertTrue(model.staged.isEmpty)
        try plan.stage(in: model, confirmedKeepOverride: true)
        XCTAssertTrue(model.isKept(a))
        XCTAssertFalse(model.isKept(b))
        XCTAssertTrue(model.isStaged(b))
        try model.undo()
        XCTAssertTrue(model.isKept(b))
        XCTAssertFalse(model.isStaged(b))
    }

    @MainActor func testRetainAndOverrideSurviveReopeningDecisions() throws {
        let c = CleanupKey(id: "library/C", version: "1")
        do {
            let model = try CleanupDecisions(directory: directory)
            try model.retain([a])
            try model.setLocked(true, for: b)
            let items = [b, c].map { CleanupDeletionItem(key: $0, bytes: 1) }
            let suggested = CleanupDeletionPlan(items: items, groups: [[b, c]], requested: [b], decisions: model, mode: .exactSuggestion)
            XCTAssertTrue(suggested.keys.isEmpty)
            let manual = CleanupDeletionPlan(items: items, groups: [[b, c]], requested: [b], decisions: model, allowKeepOverride: true)
            try manual.stage(in: model, confirmedKeepOverride: true)
        }
        let reopened = try CleanupDecisions(directory: directory)
        XCTAssertTrue(reopened.isKept(a))
        XCTAssertFalse(reopened.isProtected(b))
        XCTAssertTrue(reopened.isStaged(b))
        try reopened.retain([b, c])
        XCTAssertTrue(reopened.isKept(b))
        XCTAssertFalse(reopened.isStaged(b))
        XCTAssertFalse(reopened.isPending(b, c, honorLegacyReviews: false))
    }

    @MainActor func testReviewOperationSurvivesReopenWithoutGuessingLegacyBatches() throws {
        let photos = (0..<16).map { CleanupKey(id: "library/\($0)", version: "1") }
        do {
            let model = try CleanupDecisions(directory: directory)
            try model.setDecision(.completed, among: photos)
            try model.setDecision(.completed, between: a, and: b)
        }
        let reopened = try CleanupDecisions(directory: directory)
        let pairs = reopened.history.filter { !$0.keys.contains(a) }
        XCTAssertEqual(Set(pairs.compactMap(\.batchID)).count, 1)
        XCTAssertNotEqual(pairs.first?.batchID, reopened.history.first { $0.keys.contains(a) }?.batchID)
        let encoded = try JSONEncoder().encode(reopened.history)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let batches = Dictionary(grouping: json, by: { $0["batchID"] as? String })
        XCTAssertEqual(batches.values.map(\.count).sorted(), [1, 120])
        var legacy = try XCTUnwrap(json.first)
        legacy.removeValue(forKey: "batchID")
        let record = try JSONDecoder().decode(CleanupReviewRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(record.kind, .completed)
        XCTAssertNil(record.batchID)
        try reopened.remove(pairs)
        XCTAssertEqual(reopened.history.count, 1)
        try reopened.undo()
        XCTAssertEqual(reopened.history.count, 121)
        try reopened.makeSession().remove(try XCTUnwrap(pairs.first))
        XCTAssertThrowsError(try reopened.remove(pairs))
        XCTAssertEqual(reopened.history.count, 120)
    }

    @MainActor func testWindowUndoSharesProtectionsButNeverRevertsAnotherWindow() throws {
        let first = try CleanupDecisions(directory: directory)
        try first.setLocked(true, for: a)
        let second = first.makeSession()
        XCTAssertTrue(second.isLocked(a))
        XCTAssertFalse(second.canUndo)
        try second.setSeen(true, for: b)
        try first.undo()
        XCTAssertFalse(second.isLocked(a))
        XCTAssertTrue(first.isSeen(b))
        try first.setLocked(true, for: b)
        try second.setLocked(false, for: b)
        try second.setLocked(true, for: b)
        XCTAssertFalse(first.canUndo)
        try first.undo()
        XCTAssertTrue(second.isLocked(b))
        try first.reset()
        XCTAssertFalse(second.canUndo)
        XCTAssertTrue(second.history.isEmpty)
    }

    @MainActor func testBatchDecisionsUndoTogetherAndDeletionCannotRestage() throws {
        let model = try CleanupDecisions(directory: nil)
        let c = CleanupKey(id: "library/C", version: "1")
        try model.setStaged(true, for: [a, b])
        try model.setLocked(true, for: [a, b])
        XCTAssertTrue(model.staged.isEmpty)
        try model.undo()
        XCTAssertEqual(model.staged, [a, b])
        try model.setSeen(true, for: [a, b])
        try model.undo()
        XCTAssertFalse(model.isSeen(a) || model.isSeen(b))
        try model.setDecision(.keepBoth, among: [a, b, c])
        XCTAssertEqual(model.history.count, 3)
        try model.undo()
        XCTAssertEqual(model.staged, [a, b])
        try model.finishDeletion(of: [a])
        XCTAssertEqual(model.staged, [b])
        try model.undo()
        XCTAssertFalse(model.isStaged(a))
    }

    @MainActor func testConflictWithPartOfBatchInvalidatesDependentUndoSteps() throws {
        let first = try CleanupDecisions(directory: nil)
        let second = first.makeSession()
        let c = CleanupKey(id: "library/C", version: "1")
        try first.setSeen(true, for: c)
        try first.setStaged(true, for: [a])
        try first.setLocked(true, for: [a, b])
        try second.setLocked(false, for: b)
        try first.undo()
        XCTAssertFalse(first.isSeen(c))
        XCTAssertTrue(first.isLocked(a))
        XCTAssertFalse(first.isLocked(b))
        XCTAssertTrue(first.staged.isEmpty)
        XCTAssertFalse(first.canUndo)
        XCTAssertTrue(second.canDelete)
    }

    @MainActor func testResetUnopenableStoreRequiresExclusiveOwnership() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("decisions.sqlite")
        try Data(repeating: 42, count: 4096).write(to: path)
        XCTAssertThrowsError(try CleanupDecisions(directory: directory))
        try CleanupDecisions.reset(directory: directory)
        let model = try CleanupDecisions(directory: directory)
        XCTAssertTrue(model.history.isEmpty)
        try model.setLocked(true, for: a)
        XCTAssertThrowsError(try CleanupDecisions.reset(directory: directory))
        XCTAssertTrue(model.isLocked(a))
    }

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
