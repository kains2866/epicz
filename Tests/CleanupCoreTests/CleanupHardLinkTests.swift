import CleanupCore
import XCTest

final class CleanupHardLinkTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var a: URL { root.appendingPathComponent("a.jpg") }
    private var b: URL { root.appendingPathComponent("b.jpg") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data([1, 2, 3]).write(to: a)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func item(_ url: URL) throws -> CleanupDeletionItem {
        let file = try XCTUnwrap(CleanupResourceIdentity(url: url, role: "still", format: "jpeg"))
        let key = CleanupKey(id: "files:" + file.id, version: file.version)
        return CleanupDeletionItem(key: key, bytes: file.bytes, hardLink: file.hardLink)
    }

    @MainActor func testSelectionAndDraftArePathSpecificAndSharedBytesAreNeverCredited() throws {
        try FileManager.default.linkItem(at: a, to: b)
        let first = try item(a), second = try item(b)
        let decisions = try CleanupDecisions(directory: nil)
        let group: Set<CleanupKey> = [first.key, second.key]
        let both = CleanupDeletionPlan(items: [first, second], groups: [group], requested: group, decisions: decisions)
        XCTAssertEqual(both.items.count, 2)
        XCTAssertTrue(both.requiresConfirmation)
        XCTAssertEqual(both.hardLinks, group)
        XCTAssertEqual(both.bytes, 0)
        XCTAssertEqual(both.unknownCount, 0)
        try decisions.setLocked(true, for: first.key)
        let protections = CleanupFileProtections(history: decisions.history)
        XCTAssertEqual(protections.lockKeys(for: group), [first.key])
        XCTAssertFalse(protections.isLocked(second.key))
        let auto = CleanupDeletionPlan(items: [first, second], groups: [group], requested: group,
                                       decisions: decisions, mode: .exactSuggestion)
        XCTAssertEqual(auto.keys, [second.key])
        XCTAssertEqual(auto.retained, [first.key])
        XCTAssertEqual(auto.bytes, 0)
        try auto.stage(in: decisions)
        XCTAssertEqual(decisions.staged, [second.key])
        try FileManager.default.removeItem(at: a)
        let single = try item(b)
        let review = CleanupDeletionPlan(items: [single], groups: [], requested: [single.key], decisions: decisions, mode: .review)
        XCTAssertTrue(review.keys.isEmpty)
    }

    @MainActor func testLegacyLockProtectsBothEntriesAndOutOfScopeCompanion() throws {
        let original = try item(a)
        try FileManager.default.linkItem(at: a, to: b)
        let first = try item(a), second = try item(b)
        let decisions = try CleanupDecisions(directory: nil)
        let old = CleanupKey(id: original.key.id, version: "older")
        try decisions.setLocked(true, for: old)
        let plan = CleanupDeletionPlan(items: [first, second], groups: [], requested: [first.key, second.key], decisions: decisions)
        XCTAssertTrue(plan.keys.isEmpty)
        let owner = CleanupDeletionItem(key: CleanupKey(id: "owner", version: "v"),
                                        resources: [.init(id: second.key.id, hardLink: true)])
        XCTAssertTrue(CleanupDeletionPlan(items: [owner], groups: [], requested: [owner.key], decisions: decisions).keys.isEmpty)
        let locks = CleanupFileProtections(history: decisions.history).lockKeys(for: [first.key, second.key])
        XCTAssertEqual(locks, [old])
        XCTAssertTrue(decisions.isLocked(first.key) && decisions.isLocked(second.key))
        try decisions.setLocked(false, for: [first.key, second.key])
        XCTAssertFalse(decisions.isLocked(old))
        XCTAssertEqual(CleanupDeletionPlan(items: [owner], groups: [], requested: [owner.key], decisions: decisions).keys, [owner.key])
    }

    @MainActor func testPathLockProtectsLastLinkAfterReopenAndRename() throws {
        try FileManager.default.linkItem(at: a, to: b)
        let link = try item(b), directory = root.appendingPathComponent("decisions")
        do {
            let decisions = try CleanupDecisions(directory: directory)
            try decisions.setLocked(true, for: link.key)
        }
        try FileManager.default.removeItem(at: a)
        try FileManager.default.moveItem(at: b, to: a)
        let last = try item(a), reopened = try CleanupDecisions(directory: directory)
        XCTAssertFalse(last.hardLink)
        let plan = CleanupDeletionPlan(items: [last], groups: [], requested: [last.key], decisions: reopened)
        XCTAssertTrue(plan.keys.isEmpty)
        let locks = CleanupFileProtections(history: reopened.history).lockKeys(for: [last.key])
        XCTAssertEqual(locks, [link.key])
        try reopened.setLocked(false, for: locks)
        XCTAssertEqual(CleanupDeletionPlan(items: [last], groups: [], requested: [last.key], decisions: reopened).bytes, 3)
    }

    @MainActor func testKeepBothFollowsLinkCountOnlyForTheSameContentVersion() throws {
        let original = try item(a), peer = CleanupKey(id: "peer", version: "v")
        let decisions = try CleanupDecisions(directory: nil)
        try decisions.setDecision(.keepBoth, between: original.key, and: peer)
        try FileManager.default.linkItem(at: a, to: b)
        let first = try item(a), second = try item(b)
        let legacy = CleanupFileProtections(history: decisions.history)
        XCTAssertTrue(legacy.isKept(first.key) && legacy.isKept(second.key))
        XCTAssertFalse(legacy.isKept(CleanupKey(id: first.key.id, version: "changed")))
        try decisions.setDecision(nil, between: original.key, and: peer)
        try decisions.setDecision(.keepBoth, between: first.key, and: peer)
        let split = CleanupFileProtections(history: decisions.history)
        XCTAssertFalse(split.isKept(second.key))
        try FileManager.default.removeItem(at: b)
        let last = try item(a)
        XCTAssertTrue(CleanupDeletionPlan(items: [last], groups: [], requested: [last.key], decisions: decisions).keys.isEmpty)
    }
}
