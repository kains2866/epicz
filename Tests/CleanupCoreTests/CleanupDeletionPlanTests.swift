import XCTest
import CleanupCore

final class CleanupDeletionPlanTests: XCTestCase {
    private let a = CleanupKey(id: "A", version: "1")
    private let b = CleanupKey(id: "B", version: "1")
    private let c = CleanupKey(id: "C", version: "1")
    private var items: [CleanupDeletionItem] { [a, b, c].map { CleanupDeletionItem(key: $0) } }

    @MainActor func testGroupStagingRejectsAChangedRevisionEvenWhenTheSameMembersAreEligibleAgain() throws {
        let model = try CleanupDecisions(directory: nil)
        let other = model.makeSession()
        let group: Set<CleanupKey> = [a, b, c]
        let original = CleanupDeletionPlan(items: items, groups: [group], requested: group, decisions: model)
        try other.setLocked(true, for: b)
        try other.undo()
        let reviewed = CleanupDeletionPlan(items: items, groups: [group], requested: group, decisions: model)
        XCTAssertEqual(original.keys, reviewed.keys)
        XCTAssertThrowsError(try original.stage(in: model, confirmedLast: true))
        XCTAssertTrue(model.history.isEmpty)
        try reviewed.stage(in: model, confirmedLast: true)
        XCTAssertEqual(model.staged, group)
        try model.undo()
        XCTAssertTrue(model.history.isEmpty)
    }

    @MainActor func testExactSuggestionsRespectDeferredAndCompletedPairs() throws {
        let model = try CleanupDecisions(directory: nil)
        for decision in [CleanupPairDecision.later, .completed] {
            try model.setDecision(decision, between: a, and: b)
            let plan = CleanupDeletionPlan(items: items, groups: [[a, b, c]], requested: [b, c],
                                           decisions: model, mode: .exactSuggestion)
            XCTAssertEqual(plan.keys, [c])
            XCTAssertEqual(CleanupDeletionPlan(items: items, groups: [[a,b,c]], requested: [b], decisions: model).keys, [b])
        }
    }

    @MainActor func testResumedDraftWithoutItsReferenceRequiresNewConfirmation() throws {
        let model = try CleanupDecisions(directory: nil)
        let draft = CleanupDeletionPlan(items: items, groups: [[a, b]], requested: [b], decisions: model)
        try draft.stage(in: model)
        let narrower = CleanupDeletionPlan(items: [.init(key: b)], groups: [], requested: [b], decisions: model, mode: .review)
        XCTAssertThrowsError(try narrower.validate(in: model))
    }

    @MainActor func testOverlappingGroupsAndExistingDraftNeverAutoEmpty() throws {
        let model = try CleanupDecisions(directory: nil)
        let groups: [Set<CleanupKey>] = [[a, b], [b, c]]
        let plan = CleanupDeletionPlan(items: items + items, groups: groups, requested: [a, b, c],
                                       decisions: model, mode: .exactSuggestion)
        XCTAssertFalse(plan.keys.isEmpty)
        XCTAssertEqual(plan.items.count, plan.keys.count)
        XCTAssertTrue(groups.allSatisfy { !$0.isSubset(of: plan.keys) })
        XCTAssertTrue(model.staged.isEmpty)
        try model.setStaged(true, for: [a, c])
        let next = CleanupDeletionPlan(items: items, groups: groups, requested: [b], decisions: model,
                                       mode: .exactSuggestion)
        XCTAssertTrue(next.keys.isEmpty)
        XCTAssertEqual(next.retained, [b])
    }

    @MainActor func testManualQualitySelectionRequiresConfirmationAndReview() throws {
        let model = try CleanupDecisions(directory: nil)
        try model.setStaged(true, for: [a])
        let plan = CleanupDeletionPlan(items: items, groups: [[a, b]], requested: [b], decisions: model)
        XCTAssertTrue(plan.requiresConfirmation)
        XCTAssertThrowsError(try plan.stage(in: model))
        XCTAssertEqual(model.staged, [a])
        try plan.stage(in: model, confirmedLast: true)
        let review = CleanupDeletionPlan(items: items, groups: [[a, b, c]], requested: [a, b, c],
                                         decisions: model, mode: .review)
        XCTAssertEqual(review.keys, [a, b])
        XCTAssertEqual(review.retained, [c])
        XCTAssertFalse(review.requiresConfirmation)
        try model.setLocked(true, for: b)
        XCTAssertThrowsError(try review.validate(in: model))
        XCTAssertThrowsError(try plan.stage(in: model, confirmedLast: true))
        let current = CleanupDeletionPlan(items: items, groups: [[a, b]], requested: [a, b],
                                          decisions: model, mode: .review)
        XCTAssertEqual(current.keys, [a])
        XCTAssertNoThrow(try current.validate(in: model))
        XCTAssertNil(current.albumRemoval(canRemove: false))
        XCTAssertEqual(current.albumRemoval(canRemove: true)?.keys, [a])
    }

    @MainActor func testResourceOverlapEstimatesAndFlags() throws {
        let model = try CleanupDecisions(directory: nil)
        let shared = CleanupResource(id: "shared.xmp", bytes: 10)
        let photos = [CleanupDeletionItem(key: a, bytes: 100, hardLink: true, favorite: true, resources: [shared]),
                      CleanupDeletionItem(key: b, bytes: 200, edited: true, resources: [shared, .init(id: "b.mov", bytes: 50)]),
                      CleanupDeletionItem(key: c, resources: [.init(id: "c.raw", bytes: 100)])]
        let plan = CleanupDeletionPlan(items: photos, groups: [], requested: [a, b, c], decisions: model)
        XCTAssertEqual(plan.bytes, 360)
        XCTAssertEqual(plan.unknownCount, 1)
        XCTAssertEqual(plan.hardLinks, [a])
        XCTAssertEqual(plan.items.filter(\.favorite).map(\.key), [a])
        XCTAssertEqual(plan.items.filter(\.edited).map(\.key), [b])
        try model.setLocked(true, for: a)
        let blocked = CleanupDeletionPlan(items: photos, groups: [], requested: [a, b, c], decisions: model)
        XCTAssertEqual(blocked.keys, [c])
        XCTAssertEqual(blocked.retained, [a, b])
    }

    @MainActor func testKeptUnverifiedAndReplacedAssetsExcluded() throws {
        let model = try CleanupDecisions(directory: nil)
        try model.setDecision(.keepBoth, between: b, and: c)
        let unsafe = CleanupDeletionPlan(items: [.init(key: a, verified: false)] + items.dropFirst(),
                                        groups: [], requested: [a, b, c], decisions: model)
        XCTAssertTrue(unsafe.keys.isEmpty)
        try model.setStaged(true, for: [a])
        let replacement = CleanupKey(id: a.id, version: "2")
        let review = CleanupDeletionPlan(items: [.init(key: replacement)], groups: [], requested: [a, replacement],
                                         decisions: model, mode: .review)
        XCTAssertTrue(review.keys.isEmpty)
        XCTAssertNil(review.albumRemoval(canRemove: true))
    }

    @MainActor func testTransitiveResourcesAndMissingPeer() throws {
        let model = try CleanupDecisions(directory: nil)
        try model.setLocked(true, for: c)
        let photos = [CleanupDeletionItem(key: a, resources: [.init(id: b.id)]),
                      CleanupDeletionItem(key: b, resources: [.init(id: c.id)])]
        let plan = CleanupDeletionPlan(items: photos, groups: [], requested: [a, b], decisions: model)
        XCTAssertTrue(plan.keys.isEmpty)
        let auto = CleanupDeletionPlan(items: [.init(key: a)], groups: [[a, b]], requested: [a],
                                       decisions: model, mode: .exactSuggestion)
        XCTAssertTrue(auto.keys.isEmpty)
        let manual = CleanupDeletionPlan(items: [.init(key: a)], groups: [[a, b]], requested: [a], decisions: model)
        try manual.stage(in: model, confirmedLast: true)
        let final = CleanupDeletionPlan(items: [.init(key: a)], groups: [[a, b]], requested: [a],
                                        decisions: model, mode: .review)
        XCTAssertThrowsError(try final.validate(in: model))
        XCTAssertNoThrow(try final.validate(in: model, confirmedLast: true))
    }
}
