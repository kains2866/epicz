import Darwin
import Foundation
import SQLite3

/// A separate database and lifetime lock keep another process from editing a
/// stale in-memory snapshot. In-memory sessions never create a directory.
final class CleanupDecisionStore {
    private var db: OpaquePointer?
    private var descriptor: Int32 = -1
    private let directory: URL?

    init(directory: URL?, resetting: Bool = false) throws {
        self.directory = directory
        if let directory {
            guard directory.isFileURL else { throw CleanupReviewError.unavailable }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            descriptor = open(directory.appendingPathComponent("decisions.lock").path,
                              O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw CleanupReviewError.unavailable
            }
        }
        if resetting { try reset() } else { try openDatabase() }
    }

    private func openDatabase() throws {
        let path = directory?.appendingPathComponent("decisions.sqlite").path ?? ":memory:"
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw CleanupReviewError.unavailable
        }
        try execute("CREATE TABLE IF NOT EXISTS decisions(id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL)")
    }

    /// The settings confirmation covers this database only. Keep the process lock
    /// throughout replacement, even if SQLite cannot read the old header.
    func reset() throws {
        guard let directory else { return try execute("DELETE FROM decisions") }
        let fm = FileManager.default
        let backup = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: false)
        sqlite3_close(db)
        db = nil
        var moved = [URL]()
        do {
            for suffix in ["", "-journal", "-wal", "-shm"] {
                let url = directory.appendingPathComponent("decisions.sqlite" + suffix)
                guard fm.fileExists(atPath: url.path) else { continue }
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CleanupReviewError.unavailable
                }
                try fm.moveItem(at: url, to: backup.appendingPathComponent(url.lastPathComponent))
                moved.append(url)
            }
            try openDatabase()
        } catch {
            sqlite3_close(db)
            db = nil
            for url in moved.reversed() {
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                try fm.moveItem(at: backup.appendingPathComponent(url.lastPathComponent), to: url)
            }
            try? fm.removeItem(at: backup)
            try? openDatabase()
            throw error
        }
        try? fm.removeItem(at: backup)
    }

    deinit {
        sqlite3_close(db)
        if descriptor >= 0 { close(descriptor) }
    }

    private func execute(_ sql: String) throws {
        guard let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CleanupReviewError.unavailable }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CleanupReviewError.unavailable
        }
        return statement
    }

    func load() throws -> [CleanupReviewRecord] {
        let statement = try prepare("SELECT id, payload FROM decisions")
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var records = [CleanupReviewRecord]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return records
            case SQLITE_ROW:
                guard let id = sqlite3_column_text(statement, 0), let bytes = sqlite3_column_blob(statement, 1) else {
                    throw CleanupReviewError.invalidDecision
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                let record = try decoder.decode(CleanupReviewRecord.self, from: data)
                guard String(cString: id) == record.id.uuidString else { throw CleanupReviewError.invalidDecision }
                records.append(record)
            default: throw CleanupReviewError.unavailable
            }
        }
    }

    func write(removing: [CleanupReviewRecord], adding: [CleanupReviewRecord]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try update(removing, insert: false)
            try update(adding, insert: true)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func update(_ records: [CleanupReviewRecord], insert: Bool) throws {
        guard !records.isEmpty else { return }
        let statement = try prepare(insert ? "INSERT INTO decisions(id,payload) VALUES(?,?)" : "DELETE FROM decisions WHERE id=?")
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let encoder = JSONEncoder()
        for record in records {
            guard sqlite3_bind_text(statement, 1, record.id.uuidString, -1, transient) == SQLITE_OK else {
                throw CleanupReviewError.unavailable
            }
            if insert {
                let data = try encoder.encode(record)
                let status = data.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, 2, $0.baseAddress, UInt64($0.count), transient)
                }
                guard status == SQLITE_OK else { throw CleanupReviewError.unavailable }
            }
            guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1,
                  sqlite3_reset(statement) == SQLITE_OK else { throw CleanupReviewError.unavailable }
        }
    }
}
