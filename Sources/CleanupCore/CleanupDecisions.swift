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
}

public enum CleanupReviewError: Error {
    case invalidDecision, protectedItem, unavailable, stalePlan, confirmationRequired
}

public struct CleanupReviewRecord: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let date: Date
    public let kind: CleanupReviewKind
    public let keys: [CleanupKey]

    fileprivate init(_ kind: CleanupReviewKind, _ keys: [CleanupKey]) {
        self.id = UUID()
        self.date = Date()
        self.kind = kind
        self.keys = keys
    }

    fileprivate enum Slot: Hashable {
        case lock(String), seen(CleanupKey), stage(String), pair(CleanupKey, CleanupKey)
    }

    fileprivate var slot: Slot {
        switch kind {
        case .locked: return .lock(keys[0].id)
        case .seen: return .seen(keys[0])
        case .staged: return .stage(keys[0].id)
        default: return .pair(keys[0], keys[1])
        }
    }

    fileprivate var valid: Bool {
        guard keys.allSatisfy({ !$0.id.isEmpty && !$0.version.isEmpty }) else { return false }
        switch kind {
        case .locked, .seen, .staged: return keys.count == 1
        default: return keys.count == 2 && keys[0].id < keys[1].id
        }
    }
}

/// One injected instance per store. Queries never hit disk. Only committed changes
/// are visible to observers, including when a lock displaces a draft selection.
@MainActor public final class CleanupDecisions: NSObject {
    public static let didChange = Notification.Name("CleanupDecisions.didChange")
    private typealias Record = CleanupReviewRecord
    private let store: CleanupDecisionStore
    private var records: [Record.Slot: Record] = [:]
    private var kept: [CleanupKey: Int] = [:]
    private struct Change {
        var remove: [Record] = []
        var add: [Record] = []
    }
    private var undoStack: [Change] = []
    private(set) var revision = UUID()
    private var unsaved = Set<Record.Slot>()
    public var canDelete: Bool { unsaved.isEmpty }
    public private(set) var staged: Set<CleanupKey> = []
    public var canUndo: Bool { !undoStack.isEmpty }
    public var history: [CleanupReviewRecord] { records.values.sorted { $0.date > $1.date } }

    public init(directory: URL?) throws {
        store = try CleanupDecisionStore(directory: directory)
        super.init()
        for record in try store.load() {
            guard record.valid, records[record.slot] == nil else { throw CleanupReviewError.invalidDecision }
            apply(record, adding: true)
        }
        guard !staged.contains(where: { isLocked($0) || isKept($0) }) else {
            throw CleanupReviewError.invalidDecision
        }
    }

    public func isLocked(_ key: CleanupKey) -> Bool { records[.lock(key.id)] != nil }
    public func isSeen(_ key: CleanupKey) -> Bool { records[.seen(key)] != nil }
    public func isStaged(_ key: CleanupKey) -> Bool { staged.contains(key) }
    public func isKept(_ key: CleanupKey) -> Bool { kept[key] != nil }

    public func decision(_ a: CleanupKey, _ b: CleanupKey) -> CleanupPairDecision? {
        let slot: Record.Slot = a.id < b.id ? .pair(a, b) : .pair(b, a)
        return records[slot].flatMap { CleanupPairDecision(rawValue: $0.kind.rawValue) }
    }

    public func isPending(_ a: CleanupKey, _ b: CleanupKey, exact: Bool = false) -> Bool {
        guard a.id != b.id, !isStaged(a), !isStaged(b) else { return false }
        guard let choice = decision(a, b) else { return true }
        return exact && choice == .notSimilar
    }

    public func setLocked(_ locked: Bool, for key: CleanupKey) throws {
        let old = records[.lock(key.id)]
        guard locked != (old != nil) else { return }
        try commit(Change(remove: [old, records[.stage(key.id)]].compactMap { $0 },
                          add: locked ? [Record(.locked, [key])] : []))
    }

    public func setSeen(_ seen: Bool, for key: CleanupKey) throws {
        let old = records[.seen(key)]
        guard seen != (old != nil) else { return }
        try commit(Change(remove: [old].compactMap { $0 }, add: seen ? [Record(.seen, [key])] : []))
    }

    /// Draft storage only. Use CleanupDeletionPlan to validate group and resource constraints.
    public func setStaged(_ selected: Bool, for keys: Set<CleanupKey>) throws {
        var change = Change()
        var ids = Set<String>()
        for key in keys {
            guard ids.insert(key.id).inserted else { throw CleanupReviewError.invalidDecision }
            if selected && (isLocked(key) || isKept(key)) { throw CleanupReviewError.protectedItem }
            if selected == isStaged(key) { continue }
            if let old = records[.stage(key.id)] { change.remove.append(old) }
            if selected { change.add.append(Record(.staged, [key])) }
        }
        try commit(change)
    }

    public func setDecision(_ choice: CleanupPairDecision?, between a: CleanupKey, and b: CleanupKey,
                            exact: Bool = false) throws {
        guard a.id != b.id, !(exact && choice == .notSimilar) else { throw CleanupReviewError.invalidDecision }
        guard decision(a, b) != choice else { return }
        let pair = a.id < b.id ? [a, b] : [b, a]
        var change = Change()
        if let old = records[.pair(pair[0], pair[1])] { change.remove.append(old) }
        if choice == .keepBoth {
            change.remove += pair.filter(isStaged).compactMap { records[.stage($0.id)] }
        }
        if let choice, let kind = CleanupReviewKind(rawValue: choice.rawValue) {
            change.add.append(Record(kind, pair))
        }
        try commit(change)
    }

    public func remove(_ record: CleanupReviewRecord) throws {
        guard record.valid, records[record.slot] == record else { return }
        try commit(Change(remove: [record]))
    }

    public func undo() throws {
        guard let change = undoStack.last else { return }
        try commit(change, undoing: true)
    }

    public func reset() throws {
        try commit(Change(remove: Array(records.values)), resetting: true)
    }

    private func apply(_ record: Record, adding: Bool) {
        records[record.slot] = adding ? record : nil
        if record.kind == .staged {
            if adding { staged.insert(record.keys[0]) } else { staged.remove(record.keys[0]) }
        } else if record.kind == .keepBoth {
            for key in record.keys {
                kept[key, default: 0] += adding ? 1 : -1
                if kept[key] == 0 { kept[key] = nil }
            }
        }
    }

    private func commit(_ change: Change, undoing: Bool = false, resetting: Bool = false) throws {
        guard resetting || !change.remove.isEmpty || !change.add.isEmpty else { return }
        guard change.add.allSatisfy(\.valid) else { throw CleanupReviewError.invalidDecision }
        defer {
            revision = UUID()
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
        let affected = (change.remove + change.add).map(\.slot)
        do {
            try store.write(removing: change.remove, adding: change.add)
        } catch {
            unsaved.formUnion(affected)
            throw error
        }
        if resetting { unsaved.removeAll() } else { unsaved.subtract(affected) }
        for record in change.remove { apply(record, adding: false) }
        for record in change.add { apply(record, adding: true) }
        if resetting { undoStack.removeAll() }
        else if undoing { undoStack.removeLast() }
        else { undoStack.append(Change(remove: change.add, add: change.remove)) }
    }
}
