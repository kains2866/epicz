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
        do { try await index.applyRetention(.forever); XCTFail("Failed trash must block reuse") } catch {}
        let retry = await makeIndex().begin(namespace: "folder")
        XCTAssertTrue(retry.persistent, "failed retention must release the process lock")
        try FileManager.default.removeItem(at: marker)
        try await index.applyRetention(.disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(try Data(contentsOf: decisions), Data([9]))
    }
}

extension CleanupIndexTests {
    private func makeIndex(at day: Int = 0) -> CleanupIndex {
        CleanupIndex(root: root, retention: .sevenDays,
                     now: { Date(timeIntervalSince1970: Double(day) * 86400) },
                     trash: { try FileManager.default.removeItem(at: $0) })
    }

    private func scan(_ index: CleanupIndex, source: String = "library", scope: String = "all",
                      versions: [String: String]) async throws -> [String] {
        let ticket = await index.begin(namespace: source)
        XCTAssertTrue(ticket.persistent)
        var analyzed = [String]()
        var entries = [CleanupIndex.Entry]()
        for (id, version) in versions.sorted(by: { $0.key < $1.key }) {
            let hit = try await index.load(id: id, version: version, ticket: ticket)
            if hit == nil { analyzed.append(id) }
            let data = hit ?? Data((id + version).utf8)
            XCTAssertEqual(data, Data((id + version).utf8))
            entries.append(.init(id: id, version: version, data: data))
        }
        try await index.commit(entries, scope: scope, checkpoint: entries.count, ticket: ticket)
        await index.end(ticket)
        return analyzed
    }

    func testRestartIncrementalReuseAndSourceExpiry() async throws {
        var versions = ["A": "1", "B": "1"]
        let cold = try await scan(makeIndex(), versions: versions)
        XCTAssertEqual(cold, ["A", "B"])
        let other = try await scan(makeIndex(), source: "other", versions: versions)
        XCTAssertEqual(other, cold)
        let warm = try await scan(makeIndex(at: 4), versions: versions)
        XCTAssertEqual(warm, [])
        versions["D"] = "1"
        let added = try await scan(makeIndex(at: 8), scope: "album", versions: versions)
        XCTAssertEqual(added, ["D"])
        versions["B"] = "2"
        let changed = try await scan(makeIndex(at: 8), versions: versions)
        XCTAssertEqual(changed, ["B"])
        let upgraded = try await scan(makeIndex(at: 8), versions: versions.mapValues { "v2-" + $0 })
        XCTAssertEqual(upgraded, ["A", "B", "D"])
        let expired = try await scan(makeIndex(at: 8), source: "other", versions: versions)
        XCTAssertEqual(expired, ["A", "B", "D"])
    }

    func testInterruptedBatchRollsBackBothDataAndCheckpoint() async throws {
        let index = makeIndex()
        _ = try await scan(index, versions: ["A": "1"])
        let ticket = await index.begin(namespace: "library")
        do {
            try await index.commit([.init(id: "B", version: "1", data: Data([1])),
                                    .init(id: "", version: "1", data: Data([2]))],
                                   scope: "all", checkpoint: 3, ticket: ticket)
            XCTFail("Invalid member must roll back the batch")
        } catch CleanupIndex.Failure.invalidBatch {}
        let missing = try await index.load(id: "B", version: "1", ticket: ticket)
        let progress = try await index.checkpoint(scope: "all", ticket: ticket)
        let album = try await index.checkpoint(scope: "album", ticket: ticket)
        XCTAssertNil(missing)
        XCTAssertEqual(progress, 1)
        XCTAssertNil(album)
    }

    func testLimitedAndRevokedAccessDoNotPrune() async throws {
        let index = makeIndex()
        _ = try await scan(index, versions: ["A": "1", "B": "1"])
        let limited = await index.begin(namespace: "library", persistent: false)
        let hidden = try await index.load(id: "B", version: "1", ticket: limited)
        XCTAssertNil(hidden)
        try await index.commit([.init(id: "A", version: "2", data: Data())], scope: "all", checkpoint: 1, ticket: limited)
        await index.end(limited)
        let full = await index.begin(namespace: "library")
        await index.end(full)
        do { try await index.commit([], scope: "all", checkpoint: 0, ticket: full); XCTFail() }
        catch CleanupIndex.Failure.invalidated {}
        _ = try await scan(index, scope: "album", versions: ["A": "1"])
        let reused = try await scan(index, versions: ["A": "1", "B": "1"])
        XCTAssertEqual(reused, [])
    }

    func testCorruptDatabaseCanBeRebuilt() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 4096).write(to: root.appendingPathComponent("index.sqlite"))
        let initial = try await scan(makeIndex(), versions: ["A": "1"])
        XCTAssertEqual(initial, ["A"])
        let reused = try await scan(makeIndex(), versions: ["A": "1"])
        XCTAssertEqual(reused, [])
    }

    func testCheckpointAndBinaryPayloadSurviveReopenAndClear() async throws {
        let data = Data([0, 255, 0, 23])
        do {
            let index = makeIndex()
            let ticket = await index.begin(namespace: "photos")
            try await index.commit([.init(id: "A", version: "v1", data: data)], scope: "all", checkpoint: 2000, ticket: ticket)
            await index.end(ticket)
        }
        let index = makeIndex()
        let ticket = await index.begin(namespace: "photos")
        let stored = try await index.load(id: "A", version: "v1", ticket: ticket)
        let progress = try await index.checkpoint(scope: "all", ticket: ticket)
        XCTAssertEqual(stored, data)
        XCTAssertEqual(progress, 2000)
        try await index.clear()
        do { _ = try await index.load(id: "A", version: "v1", ticket: ticket); XCTFail() }
        catch CleanupIndex.Failure.invalidated {}
        let fresh = await index.begin(namespace: "photos")
        XCTAssertTrue(fresh.persistent)
        let missing = try await index.checkpoint(scope: "all", ticket: fresh)
        XCTAssertNil(missing)
    }
}
