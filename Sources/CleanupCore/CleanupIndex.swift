import Darwin
import Foundation
import SQLite3

public enum CleanupIndexRetention: Int, CaseIterable, Sendable {
    case disabled = 0, sevenDays = 7, thirtyDays = 30, oneYear = 365, forever = -1
}

/// Only derived data lives here. Review decisions have a separate lifetime and directory.
public actor CleanupIndex {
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

        public init(id: String, version: String, data: Data) {
            self.id = id
            self.version = version
            self.data = data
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
    private var sessions: [UUID: Session] = [:]
    private var database: CleanupIndexDatabase?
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

    private func open() throws -> CleanupIndexDatabase {
        if let database { return database }
        guard let root else { throw Failure.unavailable }
        try lock(root)
        do {
            let db = try CleanupIndexDatabase(root)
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
        if let cutoff {
            try db.run("DELETE FROM sources WHERE accessed < ?", [.time(cutoff)])
        }
    }

    public func applyRetention(_ policy: CleanupIndexRetention) throws {
        if let root { try lock(root) }
        if policy == .disabled {
            retention = policy
            changed(policy)
            try clear()
        } else {
            if retention == .disabled, let root, FileManager.default.fileExists(atPath: root.path) {
                try trash(root)
            }
            try expire(open(), for: policy, at: now())
            sessions.removeAll()
            retention = policy
            changed(policy)
        }
    }

    public func clear() throws {
        sessions.removeAll()
        database = nil
        defer { processLock = nil }
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return }
        try lock(root)
        try trash(root)
    }

    public func begin(namespace: String, persistent: Bool = true) -> Ticket {
        let requested = persistent && !namespace.isEmpty && (current?() ?? retention) != .disabled
        var enabled = false
        if requested {
            do {
                if let root { try lock(root) }
                guard retention != .disabled else { throw Failure.unavailable }
                let db = try open()
                let date = now()
                try expire(db, for: retention, at: date)
                try db.run("INSERT INTO sources VALUES (?,?) ON CONFLICT(source) DO UPDATE SET accessed=excluded.accessed",
                           [.text(namespace), .time(date)])
                enabled = true
            } catch { enabled = false }
        }
        let ticket = Ticket(namespace: namespace, persistent: enabled, unavailable: requested && !enabled)
        sessions[ticket.id] = Session()
        return ticket
    }

    public func end(_ ticket: Ticket) { sessions.removeValue(forKey: ticket.id) }

    public func load(id: String, version: String, ticket: Ticket) throws -> Data? {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
        guard let cached = session.cache.object(forKey: id as NSString), cached.entry.version == version else { return nil }
        return cached.entry.data
    }

    public func checkpoint(scope: String, ticket: Ticket) throws -> Int? {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
        return session.checkpoints[scope]
    }

    public func commit(_ entries: [Entry], scope: String, checkpoint: Int, ticket: Ticket) throws {
        guard let session = sessions[ticket.id] else { throw Failure.invalidated }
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
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(root.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CleanupIndex.Failure.unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw CleanupIndex.Failure.unavailable
        }
        self.fd = fd
    }
    deinit { Darwin.close(fd) }
}

private final class CleanupIndexDatabase {
    enum Value { case text(String), time(Date), bytes(Data), number(Int) }
    private let db: OpaquePointer
    private let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("index.sqlite").path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw CleanupIndex.Failure.unavailable
        }
        db = handle
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA foreign_keys=ON")
        try run("CREATE TABLE IF NOT EXISTS sources(source TEXT PRIMARY KEY, accessed REAL NOT NULL)")
    }

    deinit { sqlite3_close(db) }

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
                try data.withUnsafeBytes { buffer in
                    try check(sqlite3_bind_blob64(statement, i, buffer.baseAddress, UInt64(buffer.count), copy))
                }
            }
        }
        let result = sqlite3_step(statement)
        try check(result)
        if result == SQLITE_ROW { row(statement) }
    }
}
