import Foundation
import XCTest
@testable import EpiczWorkflowCore

final class WorkflowPresetTests: XCTestCase {
    func testFilterMatchingAllScopes() {
        let items = [
            WorkflowPhotoCandidate(id: "1", marked: true, favorite: false, stars: 2, isSelected: true),
            WorkflowPhotoCandidate(id: "2", marked: false, favorite: true, stars: 4, isSelected: false),
            WorkflowPhotoCandidate(id: "3", marked: true, favorite: true, stars: 5, isSelected: false),
            WorkflowPhotoCandidate(id: "4", marked: false, favorite: false, stars: 0, isSelected: true),
        ]

        XCTAssertEqual(WorkflowFilter.matching(items, scope: .selected).map(\.id), ["1", "4"])
        XCTAssertEqual(WorkflowFilter.matching(items, scope: .marked).map(\.id), ["1", "3"])
        XCTAssertEqual(WorkflowFilter.matching(items, scope: .favorites).map(\.id), ["2", "3"])
        XCTAssertEqual(WorkflowFilter.matching(items, scope: .minStars(4)).map(\.id), ["2", "3"])
        XCTAssertEqual(WorkflowFilter.matching(items, scope: .all).map(\.id), ["1", "2", "3", "4"])
    }

    func testStoreDefaultsAndPersistenceRoundTrip() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("epicz-wf-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }

        let store = WorkflowPresetStore(fileURL: dir.appendingPathComponent("workflow-presets.json"))
        let defaults = try store.list()
        XCTAssertEqual(defaults.count, 3)

        let custom = WorkflowPreset(
            name: "Client Delivery",
            scope: .minStars(4),
            syncXMP: true,
            exportMode: .exportPreset(name: "Web 2048"),
            lutIdentifier: "portra.cube",
            destination: .customFolder("/tmp/delivery"),
            markDelivered: true
        )
        try store.save(custom)

        let reloaded = try store.list()
        XCTAssertEqual(reloaded.count, 4)
        XCTAssertEqual(try store.preset(id: custom.id), custom)

        try store.delete(id: custom.id)
        XCTAssertNil(try store.preset(id: custom.id))
        XCTAssertEqual(try store.list().count, 3)
    }

    func testSanitizedSubfolderPreventsTraversal() {
        XCTAssertEqual(WorkflowPreset.sanitizedSubfolderName(".."), "Exports")
        XCTAssertEqual(WorkflowPreset.sanitizedSubfolderName("   "), "Exports")
        XCTAssertEqual(WorkflowPreset.sanitizedSubfolderName("Client/Final:2026"), "Client-Final-2026")
    }
}
