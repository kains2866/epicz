import Darwin
import Foundation
import SQLite3
#if DEBUG
import os
#endif

public enum CleanupIndexRetention: Int, CaseIterable, Sendable {
    case disabled = 0, sevenDays = 7, thirtyDays = 30, oneYear = 365, forever = -1
}

/// A single complete Photos result per library. A new sort replaces the old
/// order, while versioned per-asset data is shared by all scopes.
public struct CleanupSnapshot: Equatable, Sendable {
    public let scope: String
    public let token: Data
    public let contents: Data

    public init(scope: String, token: Data, contents: Data) {
        self.scope = scope
        self.token = token
        self.contents = contents
    }
}

/// Only derived data lives here. Review decisions have a separate lifetime and directory.
public actor CleanupIndex {
#if DEBUG
    public struct Diagnostics: Sendable {
        public fileprivate(set) var tickets = 0, peakTickets = 0, publications = 0
        public fileprivate(set) var databaseOpen = false
    }
    private nonisolated let diagnostics = OSAllocatedUnfairLock(initialState: Diagnostics())
    public nonisolated func debugDiagnostics() -> Diagnostics { diagnostics.withLock { $0 } }
#endif
    public enum Failure: Error { case invalidated, unavailable, corrupt, invalidBatch }

    public struct Ticket: Sendable {
        fileprivate let id = UUID()
        fileprivate let namespace: String
        public let persistent: Bool
        public let unavailable: Bool
    }

    public struct Entry: Sendable {
        let id: String
        let version: String
        let data: Data
        let invalidatesSnapshot: Bool

        public init(id: String, version: String, data: Data, invalidatesSnapshot: Bool = false) {
            self.id = id
            self.version = version
            self.data = data
            self.invalidatesSnapshot = invalidatesSnapshot
        }
    }

    private final class Session {
        var checkpoints: [String: Int] = [:]
        let cache = NSCache<NSString, Cached>()
        init() {
            cache.totalCostLimit = 64 * 1024 * 1024
            cache.countLimit = 8192
        }
    }

    private final class Cached {
        let entry: Entry
        init(_ entry: Entry) { self.entry = entry }
    }

    private let root: URL?
    private var retention: CleanupIndexRetention
    private let changed: @Sendable (CleanupIndexRetention) -> Void
    private let current: (@Sendable () -> CleanupIndexRetention)?
    private let trash: @Sendable (URL) throws -> Void
    private let now: @Sendable () -> Date
#if DEBUG
    private var sessions: [UUID: Session] = [:] {
        didSet {
            let count = sessions.count
            diagnostics.withLock { $0.tickets = count; $0.peakTickets = max($0.peakTickets, count) }
        }
    }
    private var database: CleanupIndexDatabase? {
        didSet {
            let open = database != nil
            diagnostics.withLock { $0.databaseOpen = open }
        }
    }
#else
    private var sessions: [UUID: Session] = [:]
    private var database: CleanupIndexDatabase?
#endif
    private var needsRebuild = false
    private var processLock: CleanupIndexLock?

    public init(root: URL?, retention: CleanupIndexRetention = .disabled,
                current: (@Sendable () -> CleanupIndexRetention)? = nil,
                changed: @escaping @Sendable (CleanupIndexRetention) -> Void = { _ in },
                now: @escaping @Sendable () -> Date = { Date() },
                trash: @escaping @Sendable (URL) throws -> Void = {
                    try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                }) {
        self.root = root
        self.retention = retention
        self.changed = changed
        self.current = current
        self.now = now
        self.trash = trash
    }

    private func lock(_ root: URL) throws {
        if processLock == nil {
            processLock = try CleanupIndexLock(root)
            if let current { retention = current() }
        }
    }

    private func discard(_ root: URL) throws {
        guard try CleanupStorageFiles.index.prepare(root, create: false) != nil else { return }
        try trash(root)
    }

    private func open() throws -> CleanupIndexDatabase {
        if let database { return database }
        guard let root else { throw Failure.unavailable }
        try lock(root)
        do {
            if needsRebuild {
                try discard(root)
                needsRebuild = false
            }
            let db: CleanupIndexDatabase
            do {
                db = try CleanupIndexDatabase(root)
            } catch Failure.corrupt {
                // Only replace a known-corrupt index, never a busy or read-only database.
                try discard(root)
                db = try CleanupIndexDatabase(root)
            }
            database = db
            return db
        } catch {
            processLock = nil
            throw error
        }
    }

    private func expire(_ db: CleanupIndexDatabase, for policy: CleanupIndexRetention, at date: Date) throws {
        guard policy.rawValue > 0 else { return }
        let calendar = Calendar(identifier: .gregorian)
        let cutoff = policy == .oneYear ? calendar.date(byAdding: .year, value: -1, to: date)
            : calendar.date(byAdding: .day, value: -policy.rawValue, to: date)
        if let cutoff { try db.expire(before: cutoff) }
    }

    public func applyRetention(_ policy: CleanupIndexRetention) throws {
        if let root { try lock(root) }
        if policy == .disabled {
            retention = policy
            changed(policy)
            try clear()
            return
        }
        do {
            if retention == .disabled, let root { try discard(root) }
            _ = try open()
            do { try access { try expire($0, for: policy, at: now()) } }
            catch Failure.corrupt { _ = try open() } // A rebuilt index has nothing to expire.
            sessions.removeAll()
            retention = policy
            changed(policy)
        } catch {
            releaseDatabase()
            throw error
        }
    }

    private func releaseDatabase() {
        sessions.removeAll()
        database = nil
        processLock = nil
    }

    public func clear() throws {
        sessions.removeAll()
        database = nil
        defer { processLock = nil }
        guard let root else { return }
        var info = stat()
        if lstat(root.path, &info) != 0 && errno == ENOENT { return }
        try lock(root)
        try discard(root)
        needsRebuild = false
    }

    public func begin(namespace: String, persistent: Bool = true) -> Ticket {
        let requested = persistent && !namespace.isEmpty && (current?() ?? retention) != .disabled
        var enabled = false
        if requested {
            do {
                if let root { try lock(root) }
                guard retention != .disabled else { throw Failure.unavailable }
                _ = try open()
                let date = now()
                try access { db in
                    try expire(db, for: retention, at: date)
                    try db.recordAccess(namespace, at: date)
                }
                enabled = true
            } catch { releaseDatabase() }
        }
        let ticket = Ticket(namespace: namespace, persistent: enabled, unavailable: requested && !enabled)
        sessions[ticket.id] = Session()
        return ticket
    }

    public func end(_ ticket: Ticket) {
        guard sessions.removeValue(forKey: ticket.id) != nil else { return }
        if ticket.persistent && sessions.isEmpty { database?.checkpoint() }
    }

    public func load(id: String, version: String, ticket: Ticket) throws -> Data? {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
        if ticket.persistent {
            return try access { db in
                var data: Data?
                try db.run("SELECT payload FROM assets WHERE source=? AND id=? AND version=?",
                           [.text(ticket.namespace), .text(id), .text(version)]) { row in
                    if let bytes = sqlite3_column_blob(row, 0) {
                        data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
                    } else { data = Data() }
                }
                return data
            }
        }
        guard let cached = session.cache.object(forKey: id as NSString), cached.entry.version == version else { return nil }
        return cached.entry.data
    }

    public func snapshot(ticket: Ticket) throws -> CleanupSnapshot? {
        guard sessions[ticket.id] != nil else { throw Failure.invalidated }
        guard ticket.persistent else { return nil }
        return try access { db in
            var result: CleanupSnapshot?
            try db.run("SELECT scope, token, contents FROM snapshots WHERE source=?", [.text(ticket.namespace)]) { row in
                guard let scope = sqlite3_column_text(row, 0), let token = sqlite3_column_blob(row, 1),
                      let contents = sqlite3_column_blob(row, 2) else { return }
                result = CleanupSnapshot(scope: String(cString: scope),
                    token: Data(bytes: token, count: Int(sqlite3_column_bytes(row, 1))),
                    contents: Data(bytes: contents, count: Int(sqlite3_column_bytes(row, 2))))
            }
            return result
        }
    }

    /// Compare and swap under the same transaction. A late window must never
    /// move history backwards or publish a token independently of the result.
    public func publish(_ snapshot: CleanupSnapshot, replacing previous: CleanupSnapshot?, ticket: Ticket) throws -> Bool {
        guard sessions[ticket.id] != nil else { throw Failure.invalidated }
        guard ticket.persistent else { return false }
        guard !snapshot.scope.isEmpty, !snapshot.contents.isEmpty, !snapshot.token.isEmpty else { throw Failure.invalidBatch }
        try Task.checkCancellation()
        return try access { db in
            var published = false
            try db.transaction {
                guard try self.snapshot(ticket: ticket) == previous else { return }
                try db.recordAccess(ticket.namespace, at: now())
                if let previous, snapshot.scope == previous.scope, snapshot.contents == previous.contents {
                    try db.run("UPDATE snapshots SET token=? WHERE source=?",
                               [.bytes(snapshot.token), .text(ticket.namespace)])
                } else {
                    try db.run("INSERT OR REPLACE INTO snapshots(source, scope, token, contents) VALUES (?,?,?,?)",
                               [.text(ticket.namespace), .text(snapshot.scope), .bytes(snapshot.token), .bytes(snapshot.contents)])
                }
                try Task.checkCancellation()
                published = true
            }
#if DEBUG
            if published { diagnostics.withLock { $0.publications += 1 } }
#endif
            return published
        }
    }

    public func checkpoint(scope: String, ticket: Ticket) throws -> Int? {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
        if ticket.persistent {
            return try access { db in
                var result: Int?
                try db.run("SELECT progress FROM checkpoints WHERE source=? AND scope=?",
                           [.text(ticket.namespace), .text(scope)]) { result = Int(sqlite3_column_int64($0, 0)) }
                return result
            }
        }
        return session.checkpoints[scope]
    }

    private func access<T>(_ operation: (CleanupIndexDatabase) throws -> T) throws -> T {
        guard let database else { throw Failure.invalidated }
        do { return try operation(database) }
        catch Failure.corrupt {
            // Subsequent begin() will rebuild the index under the process lock.
            self.database = nil
            needsRebuild = true
            sessions.removeAll()
            throw Failure.corrupt
        }
    }

    public func commit(_ entries: [Entry], scope: String, checkpoint: Int, ticket: Ticket) throws {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
        guard checkpoint >= 0 else { throw Failure.invalidBatch }
        try Task.checkCancellation()
        if ticket.persistent {
            try access { db in
                try db.transaction {
                    let source = CleanupIndexDatabase.Value.text(ticket.namespace)
                    let scopeKey = CleanupIndexDatabase.Value.text(scope)
                    try db.recordAccess(ticket.namespace, at: now())
                    // Explicit verification disproved a cached resource identity.
                    // Its dependent groups must disappear in the same transaction.
                    if entries.contains(where: \.invalidatesSnapshot) {
                        try db.run("DELETE FROM snapshots WHERE source=?", [source])
                    }
                    for entry in entries {
                        try Task.checkCancellation()
                        guard !entry.id.isEmpty else { throw Failure.invalidBatch }
                        let id = CleanupIndexDatabase.Value.text(entry.id)
                        let version = CleanupIndexDatabase.Value.text(entry.version)
                        try db.run("""
                            INSERT INTO assets VALUES (?,?,?,?) ON CONFLICT(source,id)
                            DO UPDATE SET version=excluded.version, payload=excluded.payload
                            WHERE version<>excluded.version OR payload<>excluded.payload
                            """, [source, id, version, .bytes(entry.data)])
                    }
                    try db.run("""
                        INSERT INTO checkpoints VALUES (?,?,?) ON CONFLICT(source,scope)
                        DO UPDATE SET progress=excluded.progress WHERE progress<>excluded.progress
                        """, [source, scopeKey, .number(checkpoint)])
                    try Task.checkCancellation()
                }
            }
            return
        }
        guard entries.allSatisfy({ !$0.id.isEmpty }) else { throw Failure.invalidBatch }
        for entry in entries {
            session.cache.setObject(Cached(entry), forKey: entry.id as NSString, cost: entry.data.count)
        }
        session.checkpoints[scope] = checkpoint
    }
}

// The lock lives outside the directory moved to Trash so a second process cannot
// recreate that directory between closing SQLite and moving its sidecars.
private final class CleanupIndexLock {
    private let fd: Int32
    init(_ root: URL) throws {
        fd = try CleanupStorageFiles.index.lock(in: root.deletingLastPathComponent(),
                                                name: root.lastPathComponent + ".lock", privateDirectory: false)
    }
    deinit { Darwin.close(fd) }
}

private final class CleanupIndexDatabase {
    enum Value { case text(String), time(Date), bytes(Data), number(Int) }
    private let db: OpaquePointer
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ root: URL) throws {
        db = try CleanupStorageFiles.index.openDatabase(in: root)
        sqlite3_busy_timeout(db, 5_000)
        var mode: Int32 = 0
        try run("PRAGMA auto_vacuum") { mode = sqlite3_column_int($0, 0) }
        if mode != 2 {
            try run("PRAGMA auto_vacuum=INCREMENTAL")
            try run("PRAGMA auto_vacuum") { mode = sqlite3_column_int($0, 0) }
        }
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA journal_size_limit=4194304")
        try run("PRAGMA foreign_keys=ON")
        try run("DROP TABLE IF EXISTS members")
        if mode == 0 {
            // Older databases need a one-time rebuild outside any transaction.
            // A busy or full volume can defer this optimization until the next open.
            do { try run("VACUUM") } catch CleanupIndex.Failure.unavailable {}
        }
        try run("CREATE TABLE IF NOT EXISTS sources(source TEXT PRIMARY KEY, accessed REAL NOT NULL)")
        let source = "source TEXT NOT NULL REFERENCES sources(source) ON DELETE CASCADE"
        try run("""
            CREATE TABLE IF NOT EXISTS assets(\(source), id TEXT NOT NULL, version TEXT NOT NULL,
                payload BLOB NOT NULL, PRIMARY KEY(source,id)) WITHOUT ROWID
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS checkpoints(\(source), scope TEXT NOT NULL,
                progress INTEGER NOT NULL, PRIMARY KEY(source,scope)) WITHOUT ROWID
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS snapshots(\(source), scope TEXT NOT NULL, token BLOB NOT NULL,
                contents BLOB NOT NULL, PRIMARY KEY(source)) WITHOUT ROWID
            """)
    }

    deinit {
        checkpoint()
        sqlite3_close(db)
    }

    func checkpoint() {
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
    }

    func expire(before date: Date) throws {
        // Keep a cache hit read-only even when another SQLite connection holds a write lock.
        var expired = false
        try run("SELECT 1 FROM sources WHERE accessed < ? LIMIT 1", [.time(date)]) { _ in expired = true }
        guard expired else { return }
        try run("DELETE FROM sources WHERE accessed < ?", [.time(date)])
        // Reclaim pages in bounded transactions. SQLite returns one row per freed
        // page, so a single sqlite3_step would only shrink the file by one page.
        var reclaimed: Int
        repeat {
            reclaimed = 0
            try run("PRAGMA incremental_vacuum(1024)") { _ in reclaimed += 1 }
            checkpoint()
        } while reclaimed == 1024
    }

    func recordAccess(_ namespace: String, at date: Date) throws {
        var recent = false
        try run("SELECT accessed FROM sources WHERE source=?", [.text(namespace)]) { row in
            let age = date.timeIntervalSince1970 - sqlite3_column_double(row, 0)
            // Persist access at most once per five minutes, even across launches.
            recent = (0..<300).contains(age)
        }
        guard !recent else { return }
        try run("INSERT INTO sources VALUES (?,?) ON CONFLICT(source) DO UPDATE SET accessed=excluded.accessed",
                [.text(namespace), .time(date)])
    }

    func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func check(_ result: Int32) throws {
        switch result {
        case SQLITE_OK, SQLITE_DONE, SQLITE_ROW: return
        case SQLITE_CORRUPT, SQLITE_NOTADB: throw CleanupIndex.Failure.corrupt
        default: throw CleanupIndex.Failure.unavailable
        }
    }

    func run(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw CleanupIndex.Failure.unavailable }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case .text(let text): try check(sqlite3_bind_text(statement, i, text, Int32(text.utf8.count), copy))
            case .time(let date): try check(sqlite3_bind_double(statement, i, date.timeIntervalSince1970))
            case .number(let n): try check(sqlite3_bind_int64(statement, i, Int64(n)))
            case .bytes(let data):
                if data.isEmpty {
                    try check(sqlite3_bind_zeroblob(statement, i, 0))
                    continue
                }
                try data.withUnsafeBytes { buffer in
                    try check(sqlite3_bind_blob64(statement, i, buffer.baseAddress, UInt64(buffer.count), copy))
                }
            }
        }
        while true {
            let result = sqlite3_step(statement)
            try check(result)
            guard result == SQLITE_ROW else { return }
            row(statement)
        }
    }
}
