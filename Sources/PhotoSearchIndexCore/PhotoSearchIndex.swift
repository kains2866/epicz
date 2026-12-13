import CryptoKit
import Darwin
import Foundation
import SQLite3

package enum PhotoSearchIndexRetention: Int, CaseIterable, Sendable {
    case disabled = 0, sevenDays = 7, thirtyDays = 30, oneYear = 365, forever = -1

    fileprivate static let preferenceKey = "photoSearchIndexRetention"

    package static var selected: Self {
        let value = UserDefaults.standard.object(forKey: preferenceKey) as? Int
        return value.flatMap(Self.init(rawValue:)) ?? .thirtyDays
    }

    fileprivate func cutoff(at date: Date) -> Date? {
        let calendar = Calendar(identifier: .gregorian)
        switch self {
        case .sevenDays, .thirtyDays: return calendar.date(byAdding: .day, value: -rawValue, to: date)
        case .oneYear: return calendar.date(byAdding: .year, value: -1, to: date)
        case .disabled, .forever: return nil
        }
    }
}

/// Actor-owned database. Window registration and scan tickets are synchronous so an
/// open or a disable cannot be missed while a search task waits to be scheduled.
package actor PhotoSearchIndex {
    package struct Analysis: Sendable {
        package let categories: [String]?
        package let text: String?
        let isTextLimited: Bool

        package init(categories: [String]? = nil, text: String? = nil, isTextLimited: Bool = false) {
            self.categories = categories
            self.text = text
            self.isTextLimited = isTextLimited
        }
    }

    package struct PhotosChanges: Sendable {
        package let token: Data
        let deleted: Set<String>
        let reset: Bool

        package init(token: Data, deleted: Set<String>, reset: Bool = false) {
            self.token = token
            self.deleted = deleted
            self.reset = reset
        }
    }

    package struct Source: Hashable, Sendable {
        fileprivate let key: String
        let folderDevice: dev_t?

        package static func photos(_ identifier: String) -> Self {
            Self(key: "photos-library:" + identifier, folderDevice: nil)
        }

        package static func folder(_ url: URL) -> Self? {
            guard url.isFileURL else { return nil }
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            var info = stat()
            guard resolved.withUnsafeFileSystemRepresentation({ path in
                path.map { fstatat(AT_FDCWD, $0, &info, 0) } == 0
            }), info.st_mode & S_IFMT == S_IFDIR else { return nil }
            let volume = try? resolved.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            let filesystem = volume ?? "\(info.st_dev):\(resolved.path)"
            let inode = info.st_ino != 0 ? String(info.st_ino) : resolved.path
            let identity = "\(filesystem):\(inode):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
            let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            return Self(key: "folder:" + hash, folderDevice: info.st_dev)
        }
    }

    package final class OpenSource: Sendable {
        package let source: Source
        fileprivate let id: UUID
        private let index: PhotoSearchIndex

        fileprivate init(source: Source, id: UUID, index: PhotoSearchIndex) {
            self.source = source
            self.id = id
            self.index = index
        }

        package func beginScan() -> Scan? {
            index.activity.ticket(for: id).map { Scan(index: index, source: source, window: id, generation: $0) }
        }

        package func synchronizePhotos(using read: @Sendable (Data?) throws -> PhotosChanges?) async throws {
            try await index.synchronizePhotos(in: self, using: read)
        }

        package func close() { index.activity.close(id) }
        deinit { close() }
    }

    package struct Scan: Sendable {
        fileprivate let index: PhotoSearchIndex
        fileprivate let source: Source
        fileprivate let window: UUID
        fileprivate let generation: UInt

        package var folderDevice: dev_t? { source.folderDevice }

        package func prepared() async -> Self? {
            await index.prepare(self) ? self : nil
        }

        package func analysis(asset: String, version: String) async -> Analysis? {
            await index.analysis(in: self, asset: asset, version: version)
        }

        package func remember(_ result: Analysis, asset: String, version: String) async {
            await index.remember(result, in: self, asset: asset, version: version)
        }
    }

    /// Bump this revision when recognition inputs or stored normalization change.
    private static let recognitionVersion = (
        ["2", ProcessInfo.processInfo.operatingSystemVersionString] + Locale.preferredLanguages
    ).joined(separator: "|")

    private nonisolated let activity: Activity
    private let root: URL?
    private let databaseByteLimit: Int
    private let now: @Sendable () -> Date
    private let trash: @Sendable (URL) throws -> Void
    private let persistRetention: Bool
    private let requireProcessLock: Bool
    private var processLock: PhotoSearchIndexProcessLock?
    private var retention: PhotoSearchIndexRetention
    private var database: PhotoSearchIndexDatabase?

    private var canUseDisk: Bool { root != nil && (!requireProcessLock || processLock != nil) }

    package init(
        root: URL?, retention: PhotoSearchIndexRetention = .thirtyDays,
        now: @escaping @Sendable () -> Date = { Date() },
        persistRetention: Bool = false,
        requireProcessLock: Bool = false,
        databaseByteLimit: Int = 256 * 1024 * 1024,
        trash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.root = root
        self.databaseByteLimit = databaseByteLimit
        self.retention = retention
        self.now = now
        self.persistRetention = persistRetention
        self.requireProcessLock = requireProcessLock
        self.trash = trash
        let initialRetention: PhotoSearchIndexRetention? = requireProcessLock ? nil : retention
        activity = Activity(retention: root != nil ? initialRetention : .disabled)
    }

    package nonisolated func open(_ source: Source) -> OpenSource {
        let id = activity.open(source, at: now())
        if root != nil {
            Task(priority: .utility) { try? await self.recordOpen(source) }
        }
        return OpenSource(source: source, id: id, index: self)
    }

    package nonisolated func openFolder(_ url: URL) -> OpenSource? {
        guard root != nil, let source = Source.folder(url) else { return nil }
        return open(source)
    }

    package func applyRetention(_ retention: PhotoSearchIndexRetention) throws {
        try acquireOwnership()
        if retention == .disabled {
            select(.disabled)
            database = nil
            try trashRoot()
        } else {
            // A previous failed trash must never become a readable index again.
            if self.retention == .disabled { try trashRoot() }
            select(retention)
            try maintain()
        }
    }

    package func maintain() throws {
        try acquireOwnership()
        guard retention != .disabled else {
            try trashRoot()
            return
        }
        if let database = try connect(create: false), let cutoff = retention.cutoff(at: now()) {
            // Opens registered before this snapshot are protected even if their usage
            // update has yet to reach the actor. Later opens follow this purge.
            let protected = activity.protectedSources()
            let exclusion = protected.isEmpty ? "" : " AND key NOT IN (\(protected.map { _ in "?" }.joined(separator: ",")))"
            if try database.run("DELETE FROM sources WHERE last_open < ?" + exclusion,
                                [.number(cutoff.timeIntervalSince1970)] + protected.map { .text($0.key) }) > 0 {
                try database.reclaimExpiredSpace()
            }
        }
        for source in activity.pendingSources() {
            do { try flushOpenTimes(for: source) }
            catch let error as NSError where error.domain == "PhotoSearchIndex" && error.code == Int(SQLITE_FULL) {
                // This source can retry if a later expiry frees space.
                continue
            }
        }
    }

    private func acquireOwnership() throws {
        guard requireProcessLock, processLock == nil, let root else { return }
        processLock = try PhotoSearchIndexProcessLock(root: root)
        if persistRetention {
            // Read the last owner's setting only after taking the interprocess lock.
            UserDefaults.standard.synchronize()
            retention = .selected
        }
        activity.select(retention)
    }

    private func recordOpen(_ source: Source) throws {
        try acquireOwnership()
        try flushOpenTimes(for: source)
    }

    private func prepare(_ scan: Scan) -> Bool {
        guard !Task.isCancelled, activity.ticket(for: scan.window) == scan.generation else { return false }
        do {
            try acquireOwnership()
            try flushOpenTimes(for: scan.source)
        } catch { return false }
        return canUseDisk && activity.ticket(for: scan.window) == scan.generation
    }

    private func synchronizePhotos(in source: OpenSource, using read: @Sendable (Data?) throws -> PhotosChanges?) throws {
        guard source.source.folderDevice == nil, let scan = source.beginScan(), prepare(scan) else { return }
        guard let database, let changes = try read(database.photosToken(source: scan.source.key)),
              !Task.isCancelled, activity.ticket(for: scan.window) == scan.generation else { return }
        let removed = try database.apply(changes, source: scan.source.key)
        if changes.reset || !changes.deleted.isEmpty { activity.invalidate(scan.source) }
        if removed { try database.reclaimExpiredSpace() }
    }

    private func select(_ retention: PhotoSearchIndexRetention) {
        activity.select(root != nil ? retention : .disabled)
        self.retention = retention
        if persistRetention {
            UserDefaults.standard.set(retention.rawValue, forKey: PhotoSearchIndexRetention.preferenceKey)
            UserDefaults.standard.synchronize()
        }
    }

    private func trashRoot() throws {
        guard let root else { return }
        do {
            _ = try FileManager.default.attributesOfItem(atPath: root.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        try trash(root)
    }

    private func flushOpenTimes(for source: Source) throws {
        guard retention != .disabled else { return }
        let pending = activity.pendingOpens(for: source)
        guard !pending.isEmpty, let database = try connect(create: true) else { return }
        var removedExpiredSource = false
        try database.execute("BEGIN IMMEDIATE")
        do {
            for open in pending {
                if open.checkExpiry, let cutoff = (open.retention ?? retention).cutoff(at: open.date) {
                    let removed = try database.run("DELETE FROM sources WHERE key = ? AND last_open < ?",
                                                   [.text(open.source.key), .number(cutoff.timeIntervalSince1970)])
                    removedExpiredSource = removedExpiredSource || removed > 0
                }
                try database.run("""
                    INSERT INTO sources (key, last_open) VALUES (?, ?)
                    ON CONFLICT(key) DO UPDATE SET last_open = max(last_open, excluded.last_open)
                    """, [.text(open.source.key), .number(open.date.timeIntervalSince1970)])
            }
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error
        }
        activity.saved(pending.count, for: source)
        if removedExpiredSource { try database.reclaimExpiredSpace() }
    }

    private func connect(create: Bool) throws -> PhotoSearchIndexDatabase? {
        if let database { return database }
        guard let root else { return nil }
        let file = root.appendingPathComponent("recognition.sqlite3")
        guard create || FileManager.default.fileExists(atPath: file.path) else { return nil }
        if create {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let database = try PhotoSearchIndexDatabase(file: file, byteLimit: databaseByteLimit)
        self.database = database
        return database
    }

    private func analysis(in scan: Scan, asset: String, version: String) -> Analysis? {
        guard canUseDisk, !Task.isCancelled, activity.ticket(for: scan.window) == scan.generation else { return nil }
        do {
            try flushOpenTimes(for: scan.source)
            guard !Task.isCancelled, activity.ticket(for: scan.window) == scan.generation else { return nil }
            return try database?.analysis(source: scan.source.key, asset: asset,
                                          version: Self.recognitionVersion + "|" + version)
        } catch {
            return nil
        }
    }

    private func remember(_ result: Analysis, in scan: Scan, asset: String, version: String) {
        // Fast OCR under Rosetta covers fewer languages. Preserve the native OCR entry.
        let durable = Analysis(categories: result.categories, text: result.isTextLimited ? nil : result.text)
        guard canUseDisk, (durable.categories != nil || durable.text != nil), !Task.isCancelled,
              activity.ticket(for: scan.window) == scan.generation else { return }
        // Each successful result is committed immediately. Cancellation and close
        // prevent pending workers from adding rows, with no write buffer at quit.
        do {
            try flushOpenTimes(for: scan.source)
            guard !Task.isCancelled, activity.ticket(for: scan.window) == scan.generation else { return }
            try database?.remember(durable, source: scan.source.key, asset: asset,
                                   version: Self.recognitionVersion + "|" + version)
        } catch {
            // Recognition remains usable in memory when the optional index is unavailable.
        }
    }

    private final class Activity: @unchecked Sendable {
        struct Opening {
            let source: Source
            let date: Date
            let retention: PhotoSearchIndexRetention?
            let checkExpiry: Bool
        }

        private let lock = NSLock()
        // nil until a process that requires the lock loads the persisted setting.
        private var retention: PhotoSearchIndexRetention?
        private var generation: UInt = 0
        private var retentionGeneration: UInt = 0
        private var sourceGenerations: [Source: UInt] = [:]
        private var windows: [UUID: Opening] = [:]
        private var pending: [Opening] = []

        init(retention: PhotoSearchIndexRetention?) { self.retention = retention }

        func open(_ source: Source, at date: Date) -> UUID {
            lock.withLock {
                let id = UUID()
                let alreadyOpen = windows.values.contains { $0.source == source }
                let opening = Opening(source: source, date: date, retention: retention, checkExpiry: !alreadyOpen)
                windows[id] = opening
                if retention != .disabled { pending.append(opening) }
                return id
            }
        }

        func close(_ id: UUID) {
            lock.withLock {
                if let source = windows.removeValue(forKey: id)?.source,
                   sourceGenerations[source] != nil, !windows.values.contains(where: { $0.source == source }) {
                    sourceGenerations.removeValue(forKey: source)
                }
            }
        }

        func ticket(for id: UUID) -> UInt? {
            lock.withLock {
                guard retention != .disabled, let source = windows[id]?.source else { return nil }
                return sourceGenerations[source] ?? retentionGeneration
            }
        }

        func invalidate(_ source: Source) {
            lock.withLock {
                generation &+= 1
                if windows.values.contains(where: { $0.source == source }) { sourceGenerations[source] = generation }
            }
        }

        func select(_ retention: PhotoSearchIndexRetention) {
            lock.withLock {
                if retention == .disabled {
                    generation &+= 1
                    retentionGeneration = generation
                    sourceGenerations.removeAll()
                    pending.removeAll()
                } else if self.retention == .disabled {
                    // The empty database still needs timestamps for existing windows.
                    pending = windows.values.map { Opening(source: $0.source, date: $0.date, retention: retention, checkExpiry: false) }
                }
                self.retention = retention
            }
        }

        func pendingSources() -> Set<Source> { lock.withLock { Set(pending.map(\.source)) } }

        func pendingOpens(for source: Source) -> [Opening] { lock.withLock { pending.filter { $0.source == source } } }

        func saved(_ count: Int, for source: Source) {
            lock.withLock {
                var remaining = count
                pending.removeAll { open in
                    guard remaining > 0, open.source == source else { return false }
                    remaining -= 1
                    return true
                }
            }
        }

        func protectedSources() -> Set<Source> {
            lock.withLock { Set(windows.values.map(\.source)).union(pending.map(\.source)) }
        }
    }
}

/// The lock file outlives the database directory, including moves to Trash.
/// Keeping the descriptor open gives one process exclusive policy and storage access.
private final class PhotoSearchIndexProcessLock {
    private let descriptor: Int32

    init(root: URL) throws {
        let parent = root.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let file = parent.appendingPathComponent(root.lastPathComponent + ".lock")
        let descriptor = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var result: Int32
        repeat { result = flock(descriptor, LOCK_EX | LOCK_NB) } while result == -1 && errno == EINTR
        guard result == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw failure
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

private final class PhotoSearchIndexDatabase {
    enum Value {
        case text(String), number(Double), blob(Data), null

        init(_ text: String?) { self = text.map(Self.text) ?? .null }
    }

    private let handle: OpaquePointer
    private let byteLimit: Int
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(file: URL, byteLimit: Int) throws {
        var pointer: OpaquePointer?
        let status = sqlite3_open_v2(file.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let pointer else {
            let error = Self.error(status, pointer)
            sqlite3_close(pointer)
            throw error
        }
        handle = pointer
        self.byteLimit = byteLimit
        sqlite3_busy_timeout(handle, 2000)
        // The journal size limit applies at WAL reset. Transactions can temporarily use more space.
        try execute("""
            PRAGMA auto_vacuum = INCREMENTAL;
            PRAGMA journal_mode = WAL;
            PRAGMA journal_size_limit = 4194304;
            PRAGMA synchronous = FULL;
            PRAGMA foreign_keys = ON;
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS sources (key TEXT PRIMARY KEY, last_open REAL NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS photos_checkpoints (
                source TEXT PRIMARY KEY REFERENCES sources(key) ON DELETE CASCADE,
                token BLOB NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS recognition (
                source TEXT NOT NULL REFERENCES sources(key) ON DELETE CASCADE,
                asset TEXT NOT NULL,
                version TEXT NOT NULL,
                categories TEXT,
                recognized_text TEXT,
                PRIMARY KEY (source, asset)
            ) WITHOUT ROWID;
            """)
        // Entries from the old shared Photos namespace have no library provenance.
        if try run("DELETE FROM sources WHERE key = 'photos:system'", []) > 0 {
            try reclaimExpiredSpace()
        }
        try limitPageCount()
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw Self.error(status, handle) }
    }

    func reclaimExpiredSpace() throws {
        let freePages = try pragmaInteger("freelist_count")
        if freePages > 0 {
            if try pragmaInteger("auto_vacuum") == 0 {
                // Older databases need one rebuild to enable incremental vacuum.
                try execute("PRAGMA auto_vacuum = INCREMENTAL; VACUUM")
            } else {
                try execute("PRAGMA incremental_vacuum(\(freePages))")
            }
            try limitPageCount()
        }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    private func limitPageCount() throws {
        let pageSize = try pragmaInteger("page_size")
        let limit = max(1, byteLimit / pageSize)
        // SQLite rejects growth at this bound while retaining prior entries.
        // For older, oversized indexes it clamps to their current page count.
        try execute("PRAGMA max_page_count = \(limit)")
    }

    private func pragmaInteger(_ name: String) throws -> Int {
        try statement("PRAGMA \(name)", []) { statement in
            let status = sqlite3_step(statement)
            guard status == SQLITE_ROW else { throw Self.error(status, handle) }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    @discardableResult
    func run(_ sql: String, _ values: [Value]) throws -> Int32 {
        try statement(sql, values) { statement in
            let status = sqlite3_step(statement)
            guard status == SQLITE_DONE else { throw Self.error(status, handle) }
            return sqlite3_changes(handle)
        }
    }

    func analysis(source: String, asset: String, version: String) throws -> PhotoSearchIndex.Analysis? {
        try statement("""
            SELECT categories, recognized_text FROM recognition WHERE source = ? AND asset = ? AND version = ?
            """, [.text(source), .text(asset), .text(version)]) { statement in
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw Self.error(status, handle) }
            let categories = Self.text(at: 0, in: statement).flatMap {
                try? JSONDecoder().decode([String].self, from: Data($0.utf8))
            }
            return .init(categories: categories, text: Self.text(at: 1, in: statement))
        }
    }

    func photosToken(source: String) throws -> Data? {
        try statement("SELECT token FROM photos_checkpoints WHERE source = ?", [.text(source)]) { statement in
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw Self.error(status, handle) }
            guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }

    func apply(_ changes: PhotoSearchIndex.PhotosChanges, source: String) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            var removed = false
            if changes.reset {
                removed = try run("DELETE FROM recognition WHERE source = ?", [.text(source)]) > 0
            } else {
                for asset in changes.deleted {
                    let count = try run("DELETE FROM recognition WHERE source = ? AND asset = ?", [.text(source), .text(asset)])
                    removed = removed || count > 0
                }
            }
            try run("""
                INSERT INTO photos_checkpoints (source, token) VALUES (?, ?)
                ON CONFLICT(source) DO UPDATE SET token = excluded.token
                """, [.text(source), .blob(changes.token)])
            try execute("COMMIT")
            return removed
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func remember(_ result: PhotoSearchIndex.Analysis, source: String, asset: String, version: String) throws {
        let categories = try result.categories.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try run("""
            INSERT INTO recognition (source, asset, version, categories, recognized_text) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(source, asset) DO UPDATE SET
                categories = CASE WHEN version = excluded.version THEN coalesce(excluded.categories, categories) ELSE excluded.categories END,
                recognized_text = CASE WHEN version = excluded.version THEN coalesce(excluded.recognized_text, recognized_text) ELSE excluded.recognized_text END,
                version = excluded.version
            """, [.text(source), .text(asset), .text(version), Value(categories), Value(result.text)])
    }

    private func statement<T>(_ sql: String, _ values: [Value], _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &pointer, nil)
        guard prepared == SQLITE_OK, let pointer else { throw Self.error(prepared, handle) }
        defer { sqlite3_finalize(pointer) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32
            switch value {
            case .text(let text):
                status = text.withCString { sqlite3_bind_text(pointer, index, $0, Int32(text.utf8.count), Self.transient) }
            case .number(let number): status = sqlite3_bind_double(pointer, index, number)
            case .blob(let data):
                status = data.withUnsafeBytes { sqlite3_bind_blob(pointer, index, $0.baseAddress, Int32($0.count), Self.transient) }
            case .null: status = sqlite3_bind_null(pointer, index)
            }
            guard status == SQLITE_OK else { throw Self.error(status, handle) }
        }
        return try body(pointer)
    }

    private static func text(at column: Int32, in statement: OpaquePointer) -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }

    private static func error(_ status: Int32, _ handle: OpaquePointer?) -> NSError {
        let description = handle.flatMap(sqlite3_errmsg) ?? sqlite3_errstr(status)
        let message = description.map { String(cString: $0) } ?? "SQLite error \(status)"
        return NSError(domain: "PhotoSearchIndex", code: Int(status), userInfo: [NSLocalizedDescriptionKey: message])
    }
}
