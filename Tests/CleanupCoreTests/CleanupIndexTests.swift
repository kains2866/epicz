import SQLite3
import XCTest
@testable import CleanupCore

final class CleanupIndexTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("CleanupIndex") }

    func testSnapshotsSurviveReopenAndRejectLateWriters() async throws {
        let first = CleanupIndex(root: root, retention: .forever, trash: { try FileManager.default.removeItem(at: $0) })
        let old = await first.begin(namespace: "photos:A")
        let ticket = await first.begin(namespace: "photos:A")
        let snapshot = CleanupSnapshot(scope: "all", token: Data([1]), contents: Data([42]))
        let saved = try await first.publish(snapshot, replacing: nil, ticket: ticket)
        XCTAssertTrue(saved)
        let late = try await first.publish(.init(scope: "all", token: Data([2]), contents: Data([9])), replacing: nil, ticket: old)
        XCTAssertFalse(late)
        let other = await first.begin(namespace: "photos:B")
        let foreign = try await first.snapshot(ticket: other)
        XCTAssertNil(foreign)
        await first.end(ticket)
        await first.end(old)
        await first.end(other)
        try await first.applyRetention(.sevenDays)
        let expired = await first.begin(namespace: "photos:A")
        let current = try await first.snapshot(ticket: expired)
        XCTAssertEqual(current, snapshot)
        try await first.clear()
        do { _ = try await first.publish(snapshot, replacing: nil, ticket: expired); XCTFail("revoked writer") }
        catch CleanupIndex.Failure.invalidated {}
        let empty = await first.begin(namespace: "photos:A")
        let missing = try await first.snapshot(ticket: empty)
        XCTAssertNil(missing)
    }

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

    func testImmediateRescanDoesNotWriteWALAndLaterReadsExtendRetention() async throws {
        let versions = Dictionary(uniqueKeysWithValues: (0..<64).map { (String($0), "1") })
        _ = try await scan(makeIndex(), versions: versions)
        do {
            let start = Date()
            let index = CleanupIndex(root: root, retention: .sevenDays,
                                     now: { Date(timeIntervalSince1970: 4 * 86400 + Date().timeIntervalSince(start)) },
                                     trash: { try FileManager.default.removeItem(at: $0) })
            let first = await index.begin(namespace: "library")
            await index.end(first)
            let wal = root.appendingPathComponent("index.sqlite-wal")
            let before = try Data(contentsOf: wal)
            let ticket = await index.begin(namespace: "library")
            for id in versions.keys {
                let data = try await index.load(id: id, version: "1", ticket: ticket)
                XCTAssertEqual(data, Data((id + "1").utf8))
            }
            await index.end(ticket)
            XCTAssertEqual(try Data(contentsOf: wal), before)
            let reused = try await scan(index, versions: versions)
            XCTAssertTrue(reused.isEmpty)
            XCTAssertEqual(try Data(contentsOf: wal), before, "Replaying an identical batch should also be a no-op")
        }
        let reused = try await scan(makeIndex(at: 8), versions: versions)
        XCTAssertTrue(reused.isEmpty)
    }

    func testUpgradePreservesPayloadAndCheckpointAndReclaimsExpiredPages() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("index.sqlite")
        let bytes = 5 * 1024 * 1024
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA page_size=4096;
            PRAGMA auto_vacuum=NONE;
            PRAGMA journal_mode=WAL;
            CREATE TABLE sources(source TEXT PRIMARY KEY, accessed REAL NOT NULL);
            CREATE TABLE assets(source TEXT REFERENCES sources(source) ON DELETE CASCADE, id TEXT,
                version TEXT, payload BLOB, PRIMARY KEY(source,id)) WITHOUT ROWID;
            CREATE TABLE members(source TEXT, scope TEXT, id TEXT, version TEXT, PRIMARY KEY(source,scope,id)) WITHOUT ROWID;
            CREATE TABLE checkpoints(source TEXT REFERENCES sources(source) ON DELETE CASCADE, scope TEXT,
                progress INTEGER, PRIMARY KEY(source,scope)) WITHOUT ROWID;
            INSERT INTO sources VALUES('library',0);
            INSERT INTO assets VALUES('library','A','1',zeroblob(\(bytes)));
            INSERT INTO checkpoints VALUES('library','all',23);
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        do {
            let index = makeIndex()
            let ticket = await index.begin(namespace: "library")
            let data = try await index.load(id: "A", version: "1", ticket: ticket)
            let progress = try await index.checkpoint(scope: "all", ticket: ticket)
            XCTAssertEqual(data, Data(count: bytes))
            XCTAssertEqual(progress, 23)
        }
        func fileSize() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        }
        let size = try fileSize()
        _ = try await scan(makeIndex(at: 8), source: "other", versions: ["B": "1"])
        XCTAssertLessThan(try fileSize(), size / 10)
        XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT auto_vacuum, (SELECT count(*) FROM sqlite_master WHERE name='members') FROM pragma_auto_vacuum"
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 2)
        XCTAssertEqual(sqlite3_column_int(statement, 1), 0)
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
