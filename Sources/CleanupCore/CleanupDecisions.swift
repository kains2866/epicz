import Foundation

public struct CleanupKey: Hashable, Codable, Sendable {
    public let id: String
    public let version: String

    public init(id: String, version: String) {
        self.id = id
        self.version = version
    }
}

public enum CleanupPairDecision: String, Codable, Sendable {
    case keepBoth, notSimilar, later, completed
}

public enum CleanupReviewKind: String, Codable, Sendable {
    case locked, seen, staged, keepBoth, notSimilar, later, completed
    case retained, released
}

public enum CleanupReviewError: LocalizedError {
    case invalidDecision, protectedItem, unavailable, stalePlan, confirmationRequired

    public var errorDescription: String? {
        switch self {
        case .invalidDecision: return CocoaError(.fileReadCorruptFile).localizedDescription
        case .unavailable: return CocoaError(.fileWriteUnknown).localizedDescription
        case .protectedItem: return "The photo is protected by a review decision."
        case .stalePlan: return "The review has changed. Check the selection again."
        case .confirmationRequired: return "Confirm the selection before continuing."
        }
    }
}

public struct CleanupReviewRecord: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let date: Date
    public let kind: CleanupReviewKind
    public let keys: [CleanupKey]
    /// Legacy records have no operation identifier and remain independent.
    public let batchID: UUID?

    fileprivate init(_ kind: CleanupReviewKind, _ keys: [CleanupKey], batchID: UUID? = nil) {
        self.id = UUID()
        self.date = Date()
        self.kind = kind
        self.keys = keys
        self.batchID = batchID
    }

    fileprivate enum Slot: Hashable {
        case lock(String), seen(CleanupKey), stage(String), retention(CleanupKey), pair(CleanupKey, CleanupKey)
    }

    fileprivate var slot: Slot {
        switch kind {
        case .locked: return .lock(keys[0].id)
        case .seen: return .seen(keys[0])
        case .staged: return .stage(keys[0].id)
        case .retained, .released: return .retention(keys[0])
        default: return .pair(keys[0], keys[1])
        }
    }

    fileprivate var valid: Bool {
        guard keys.allSatisfy({ !$0.id.isEmpty && !$0.version.isEmpty }) else { return false }
        switch kind {
        case .locked, .seen, .staged, .retained, .released: return keys.count == 1
        default: return keys.count == 2 && keys[0].id < keys[1].id
        }
    }
}

/// A window owns its undo history. All sessions on the same database observe
/// the same protections, drafts and deletion-plan revision.
@MainActor public final class CleanupDecisions: NSObject {
    public static let didChange = Notification.Name("CleanupDecisions.didChange")
    private typealias Record = CleanupReviewRecord
    private final class State {
        let store: CleanupDecisionStore
        var records: [Record.Slot: Record] = [:]
        var kept: [CleanupKey: Int] = [:]
        var staged = Set<CleanupKey>()
        var fileProtections: CleanupFileProtections?
        var revision = UUID()
        var unsaved = Set<Record.Slot>()
        private struct Session { weak var value: CleanupDecisions? }
        private var windows = [Session]()
        var sessions: [CleanupDecisions] { windows.compactMap(\.value) }

        func register(_ session: CleanupDecisions) {
            windows.removeAll { $0.value == nil }
            windows.append(Session(value: session))
        }

        init(_ store: CleanupDecisionStore) { self.store = store }
    }
    private let state: State
    private var records: [Record.Slot: Record] { state.records }
    private struct Change {
        let time = ProcessInfo.processInfo.systemUptime
        var remove: [Record] = []
        var add: [Record] = []
        var ids: Set<String> { Set((remove + add).flatMap(\.keys).map(\.id)) }
    }
    private var undoStack: [Change] = []
    var revision: UUID { state.revision }
    public var canDelete: Bool { state.unsaved.isEmpty }
    public var staged: Set<CleanupKey> { state.staged }
    public var canUndo: Bool { !undoStack.isEmpty }
    package var keptPairKeys: Dictionary<CleanupKey, Int>.Keys { state.kept.keys }
    package var lastUndoTime: TimeInterval? { undoStack.last?.time }
    public var history: [CleanupReviewRecord] { records.values.sorted { $0.date > $1.date } }

    public init(directory: URL?) throws {
        state = State(try CleanupDecisionStore(directory: directory))
        super.init()
        for record in try state.store.load() {
            guard record.valid, records[record.slot] == nil else { throw CleanupReviewError.invalidDecision }
            apply(record, adding: true)
        }
        guard !staged.contains(where: { key in
            records[.retention(key)]?.kind != .released &&
                (records[.lock(key.id)] != nil || state.kept[key] != nil || records[.retention(key)]?.kind == .retained)
        }) else {
            throw CleanupReviewError.invalidDecision
        }
        state.register(self)
    }

    private init(state: State) {
        self.state = state
        super.init()
        state.register(self)
    }

    public func makeSession() -> CleanupDecisions { CleanupDecisions(state: state) }

    // Resolve legacy inode protections identically across the grid, all
    // windows and final deletion. Rebuild once per change, never per tile.
    private var fileProtections: CleanupFileProtections {
        if let cached = state.fileProtections { return cached }
        let protections = CleanupFileProtections(history: Array(records.values))
        state.fileProtections = protections
        return protections
    }
    public func isLocked(_ key: CleanupKey) -> Bool {
        guard records[.retention(key)]?.kind != .released else { return false }
        return records[.lock(key.id)] != nil || (key.id.hasPrefix("files:") && fileProtections.isLocked(key))
    }
    public func isSeen(_ key: CleanupKey) -> Bool { records[.seen(key)] != nil }
    public func isStaged(_ key: CleanupKey) -> Bool { staged.contains(key) }
    public func isKept(_ key: CleanupKey) -> Bool {
        if let record = records[.retention(key)] { return record.kind == .retained }
        return state.kept[key] != nil || (key.id.hasPrefix("files:") && fileProtections.isKept(key))
    }
    public func isProtected(_ key: CleanupKey) -> Bool { isKept(key) || isLocked(key) }

    public func decision(_ a: CleanupKey, _ b: CleanupKey) -> CleanupPairDecision? {
        let slot: Record.Slot = a.id < b.id ? .pair(a, b) : .pair(b, a)
        return records[slot].flatMap { CleanupPairDecision(rawValue: $0.kind.rawValue) }
    }

    public func isPending(_ a: CleanupKey, _ b: CleanupKey, exact: Bool = false, honorLegacyReviews: Bool = true) -> Bool {
        guard a.id != b.id, !isStaged(a), !isStaged(b) else { return false }
        guard let choice = decision(a, b) else { return true }
        if !honorLegacyReviews {
            return choice != .keepBoth || !isProtected(a) || !isProtected(b)
        }
        return exact && choice == .notSimilar
    }

    public func setLocked(_ locked: Bool, for key: CleanupKey) throws {
        try setLocked(locked, for: [key])
    }

    public func setLocked(_ locked: Bool, for keys: Set<CleanupKey>) throws {
        guard Set(keys.map(\.id)).count == keys.count else { throw CleanupReviewError.invalidDecision }
        var change = Change()
        let targets = locked ? keys : fileProtections.lockKeys(for: keys)
        for key in targets where locked != isLocked(key) {
            if let old = records[.lock(key.id)] { change.remove.append(old) }
            if let draft = records[.stage(key.id)] { change.remove.append(draft) }
            if locked {
                if let release = records[.retention(key)], release.kind == .released { change.remove.append(release) }
                change.add.append(Record(.locked, [key]))
            }
        }
        try commit(change)
    }

    public func setSeen(_ seen: Bool, for key: CleanupKey) throws {
        try setSeen(seen, for: [key])
    }

    public func setSeen(_ seen: Bool, for keys: Set<CleanupKey>) throws {
        var change = Change()
        for key in keys where seen != isSeen(key) {
            if let old = records[.seen(key)] { change.remove.append(old) }
            if seen { change.add.append(Record(.seen, [key])) }
        }
        try commit(change)
    }

    /// Draft storage only. Use CleanupDeletionPlan to validate group and resource constraints.
    public func setStaged(_ selected: Bool, for keys: Set<CleanupKey>) throws {
        try setStaged(selected, for: keys, overriding: [])
    }

    package func setStaged(_ selected: Bool, for keys: Set<CleanupKey>, overriding confirmed: Set<CleanupKey>) throws {
        var change = Change()
        var ids = Set<String>()
        for key in keys {
            guard ids.insert(key.id).inserted else { throw CleanupReviewError.invalidDecision }
            if selected && isProtected(key) {
                guard confirmed.contains(key) else { throw CleanupReviewError.protectedItem }
                if let old = records[.retention(key)] { change.remove.append(old) }
                change.add.append(Record(.released, [key]))
            }
            if selected == isStaged(key) { continue }
            if let old = records[.stage(key.id)] { change.remove.append(old) }
            if selected { change.add.append(Record(.staged, [key])) }
        }
        try commit(change)
    }

    public func retain(_ keys: [CleanupKey]) throws {
        if keys.count > 1 {
            try setDecision(.keepBoth, among: keys)
            return
        }
        guard let key = keys.first else { throw CleanupReviewError.invalidDecision }
        guard !isProtected(key) else { return }
        var change = Change()
        if let old = records[.retention(key)] { change.remove.append(old) }
        if isStaged(key), let old = records[.stage(key.id)] { change.remove.append(old) }
        change.add.append(Record(.retained, [key]))
        try commit(change)
    }

    public func setDecision(_ choice: CleanupPairDecision?, between a: CleanupKey, and b: CleanupKey,
                            exact: Bool = false) throws {
        try setDecision(choice, among: [a, b], exact: exact)
    }

    public func setDecision(_ choice: CleanupPairDecision?, among keys: [CleanupKey], exact: Bool = false) throws {
        guard keys.count >= 2, Set(keys.map(\.id)).count == keys.count, !(exact && choice == .notSimilar)
        else { throw CleanupReviewError.invalidDecision }
        let sorted = keys.sorted { $0.id < $1.id }
        let batch = UUID()
        var change = Change()
        if choice == .keepBoth {
            change.remove = sorted.filter(isStaged).compactMap { records[.stage($0.id)] }
            change.remove += sorted.compactMap { key in
                guard let record = records[.retention(key)], record.kind == .released else { return nil }
                return record
            }
        }
        for (index, b) in sorted.enumerated() {
            for a in sorted.prefix(index) where decision(a, b) != choice {
                if let old = records[.pair(a, b)] { change.remove.append(old) }
                if let choice, let kind = CleanupReviewKind(rawValue: choice.rawValue) {
                    change.add.append(Record(kind, [a, b], batchID: batch))
                }
            }
        }
        try commit(change)
    }

    public func finishDeletion(of keys: Set<CleanupKey>) throws {
        let drafts = keys.filter(isStaged).compactMap { records[.stage($0.id)] }
        try commit(Change(remove: drafts), deleted: Set(keys.map(\.id)))
    }

    public func remove(_ record: CleanupReviewRecord) throws {
        try remove([record])
    }

    /// Only reopen the visible members of an operation, atomically. Other
    /// albums can show a subset of the same batch or already have newer edits.
    public func remove(_ batch: [CleanupReviewRecord]) throws {
        guard batch.allSatisfy({ $0.valid && records[$0.slot] == $0 }), Set(batch.map(\.id)).count == batch.count
        else { throw CleanupReviewError.stalePlan }
        try commit(Change(remove: batch))
    }

    public func undo() throws {
        guard let change = undoStack.last else { return }
        try commit(change, undoing: true)
    }

    public static func reset(directory: URL) throws {
        _ = try CleanupDecisionStore(directory: directory, resetting: true)
    }

    public func reset() throws {
        try state.store.reset()
        state.records.removeAll()
        state.staged.removeAll()
        state.kept.removeAll()
        state.unsaved.removeAll()
        for session in state.sessions { session.undoStack.removeAll() }
        notify()
    }

    private func apply(_ record: Record, adding: Bool) {
        state.records[record.slot] = adding ? record : nil
        if record.kind == .staged {
            if adding { state.staged.insert(record.keys[0]) } else { state.staged.remove(record.keys[0]) }
        } else if record.kind == .keepBoth {
            for key in record.keys {
                state.kept[key, default: 0] += adding ? 1 : -1
                if state.kept[key] == 0 { state.kept[key] = nil }
            }
        }
    }

    private func notify() {
        state.fileProtections = nil
        state.revision = UUID()
        for session in state.sessions {
            NotificationCenter.default.post(name: Self.didChange, object: session)
        }
    }

    private func invalidateUndo(touching ids: Set<String>) {
        // A discarded batch cannot put its other members back either. Older
        // steps that depend on those receipts would replay against missing rows.
        var affected = ids
        var remaining = [Change]()
        for step in undoStack.reversed() {
            let members = step.ids
            if members.isDisjoint(with: affected) { remaining.append(step) }
            else { affected.formUnion(members) }
        }
        undoStack = remaining.reversed()
    }

    private func commit(_ change: Change, undoing: Bool = false, deleted: Set<String> = []) throws {
        guard !deleted.isEmpty || !change.remove.isEmpty || !change.add.isEmpty else { return }
        guard change.add.allSatisfy(\.valid) else { throw CleanupReviewError.invalidDecision }
        defer { notify() }
        let affected = (change.remove + change.add).map(\.slot)
        do {
            try state.store.write(removing: change.remove, adding: change.add)
        } catch {
            state.unsaved.formUnion(affected)
            throw error
        }
        state.unsaved.subtract(affected)
        for record in change.remove { apply(record, adding: false) }
        for record in change.add { apply(record, adding: true) }
        let touched = deleted.isEmpty ? change.ids : deleted
        for session in state.sessions where session !== self || !deleted.isEmpty {
            session.invalidateUndo(touching: touched)
        }
        guard deleted.isEmpty else { return }
        if undoing { undoStack.removeLast() }
        else { undoStack.append(Change(remove: change.add, add: change.remove)) }
    }
}
