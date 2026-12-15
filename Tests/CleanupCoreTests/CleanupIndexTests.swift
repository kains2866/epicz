import XCTest
@testable import CleanupCore

final class CleanupIndexTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("CleanupIndex") }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: base.path) { try FileManager.default.removeItem(at: base) }
    }

    func testDisabledSessionAndInvalidation() async throws {
        let index = CleanupIndex(root: root)
        let ticket = await index.begin(namespace: "photos")
        XCTAssertFalse(ticket.persistent)
        for first in stride(from: 0, to: 4501, by: 2000) {
            let last = min(first + 2000, 4501)
            let batch = (first..<last).map { CleanupIndex.Entry(id: String($0), version: "v", data: Data([1])) }
            try await index.commit(batch, scope: "all", checkpoint: last, ticket: ticket)
        }
        let progress = try await index.checkpoint(scope: "all", ticket: ticket)
        XCTAssertEqual(progress, 4501)
        await index.end(ticket)
        let next = await index.begin(namespace: "photos")
        let data = try await index.load(id: "4500", version: "v", ticket: next)
        XCTAssertNil(data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
    }

    func testPolicyChangesInvalidateExistingSessionAndPreserveSeparatePreferences() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(30, forKey: "photoSearchIndexRetention")
        let index = CleanupIndex(root: root, changed: { policy in
            UserDefaults(suiteName: suite)?.set(policy.rawValue, forKey: "cleanupIndexRetention")
        })
        let ticket = await index.begin(namespace: "folder")
        try await index.applyRetention(.sevenDays)
        do { try await index.commit([], scope: "all", checkpoint: 1, ticket: ticket); XCTFail() }
        catch CleanupIndex.Failure.invalidated {}
        XCTAssertEqual(defaults.integer(forKey: "photoSearchIndexRetention"), 30)
        defaults.set(365, forKey: "photoSearchIndexRetention")
        XCTAssertEqual(defaults.integer(forKey: "cleanupIndexRetention"), 7)
    }

    func testDisableFailureRetryAndProcessLock() async throws {
        let index = CleanupIndex(root: root, retention: .forever, trash: { url in
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("block").path) {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        })
        let ticket = await index.begin(namespace: "folder")
        XCTAssertTrue(ticket.persistent)
        let other = CleanupIndex(root: root, retention: .forever)
        let blocked = await other.begin(namespace: "folder")
        XCTAssertTrue(blocked.unavailable)
        let marker = root.appendingPathComponent("block")
        let decisions = base.appendingPathComponent("CleanupDecisions")
        try Data().write(to: marker)
        try Data([9]).write(to: decisions)
        do { try await index.applyRetention(.disabled); XCTFail() } catch {}
        do { try await index.commit([], scope: "all", checkpoint: 1, ticket: ticket); XCTFail() }
        catch CleanupIndex.Failure.invalidated {}
        let off = await index.begin(namespace: "folder")
        XCTAssertFalse(off.persistent)
        try FileManager.default.removeItem(at: marker)
        try await index.applyRetention(.disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(try Data(contentsOf: decisions), Data([9]))
    }
}
