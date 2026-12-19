import Foundation

public struct CleanupResource: Hashable, Sendable {
    public let id: String
    public let bytes: Int64?
    public let hardLink: Bool
    package let standaloneVersion: String?

    public init(id: String, bytes: Int64? = nil, hardLink: Bool = false, standaloneVersion: String? = nil) {
        self.id = id
        self.bytes = bytes
        self.hardLink = hardLink
        self.standaloneVersion = standaloneVersion
    }
}

public struct CleanupDeletionItem: Equatable, Sendable {
    public let key: CleanupKey
    public let bytes: Int64?
    public let hardLink: Bool
    public let favorite: Bool
    public let edited: Bool
    public let resources: [CleanupResource]
    public let verified: Bool

    public init(key: CleanupKey, bytes: Int64? = nil, hardLink: Bool = false,
                favorite: Bool = false, edited: Bool = false, resources: [CleanupResource] = [],
                verified: Bool = true) {
        self.key = key
        self.bytes = bytes
        self.hardLink = hardLink
        self.favorite = favorite
        self.edited = edited
        self.resources = resources
        self.verified = verified
    }

    fileprivate var allResources: [CleanupResource] {
        [CleanupResource(id: key.id, bytes: bytes, hardLink: hardLink)] + resources
    }
}

public struct CleanupAlbumRemovalPlan: Sendable {
    public let keys: Set<CleanupKey>
}

/// Only protections follow a change in link count. Never transfer a pending
/// deletion to a different directory entry. Build once per review snapshot.
package struct CleanupFileProtections {
    private var locks = [String: CleanupKey]()
    private var linkLocks = [String: Set<CleanupKey>]()
    private var kept = Set<CleanupKey>()
    private var keptLinks = Set<CleanupKey>()

    package init(history: [CleanupReviewRecord]) {
        for record in history where record.kind == .locked || record.kind == .keepBoth || record.kind == .retained {
            for key in record.keys {
                let inode = CleanupResourceIdentity.inodeID(forLink: key.id)
                if record.kind == .locked {
                    locks[key.id] = key
                    if let inode { linkLocks[inode, default: []].insert(key) }
                } else {
                    kept.insert(key)
                    if let inode { keptLinks.insert(CleanupKey(id: inode, version: key.version)) }
                }
            }
        }
    }

    // An inode-only lock predates the split and covers every name. Once a
    // single name remains it may have been renamed, so honor any path lock.
    // While links coexist, locking one name still permits removing another.
    package func isLocked(_ key: CleanupKey) -> Bool {
        locks[key.id] != nil || linkLocks[key.id] != nil || legacyLock(key.id) != nil
    }

    private func legacyLock(_ id: String) -> CleanupKey? {
        CleanupResourceIdentity.inodeID(forLink: id).flatMap { locks[$0] }
    }

    package func lockKeys(for keys: Set<CleanupKey>) -> Set<CleanupKey> {
        var result = Set<CleanupKey>()
        for key in keys {
            if let direct = locks[key.id] { result.insert(direct) }
            if let legacy = legacyLock(key.id) { result.insert(legacy) }
            if let links = linkLocks[key.id] { result.formUnion(links) }
        }
        return result
    }

    package func isKept(_ key: CleanupKey) -> Bool {
        if kept.contains(key) || keptLinks.contains(key) { return true }
        guard let inode = CleanupResourceIdentity.inodeID(forLink: key.id) else { return false }
        return kept.contains(CleanupKey(id: inode, version: key.version))
    }
}

/// A snapshot, never an authorization to delete. Rebuild with current verified
/// source data and .review after staging, including when reopening saved drafts.
public struct CleanupDeletionPlan: Sendable {
    public enum Mode: Sendable {
        case manual, exactSuggestion, review
    }

    public let keys: Set<CleanupKey>
    public let items: [CleanupDeletionItem]
    public let retained: Set<CleanupKey>
    public let overriddenKeeps: Set<CleanupKey>
    public let requiresConfirmation: Bool
    public let bytes: Int64
    public let unknownCount: Int
    public let hardLinks: Set<CleanupKey>
    private let revision: UUID
    private let mode: Mode

    /// Pass all current group memberships, including overlaps, and only explicitly
    /// accepted exact suggestions in automatic mode. Source order breaks ties.
    @MainActor public init(items input: [CleanupDeletionItem], groups: [Set<CleanupKey>],
                           requested: Set<CleanupKey>, decisions: CleanupDecisions, mode: Mode = .manual,
                           allowKeepOverride: Bool = false) {
        self.mode = mode
        revision = decisions.revision
        var unique = [String: CleanupDeletionItem]()
        var invalid = Set<String>()
        var ordered = [CleanupDeletionItem]()
        for item in input {
            let id = item.key.id
            if let previous = unique[id] {
                if previous != item { invalid.insert(id) }
            } else {
                unique[id] = item
                ordered.append(item)
            }
            if !item.verified || item.key.version.isEmpty || item.allResources.contains(where: { $0.id.isEmpty }) {
                invalid.insert(id)
            }
        }
        let verified = Set(ordered.lazy.map(\.key).filter { !invalid.contains($0.id) })
        let existing = mode == .review ? [] : verified.intersection(decisions.staged)
        // A third duplicate can introduce new pending edges to an already reviewed pair.
        // Neither endpoint should be selected automatically through those edges.
        var excluded = Set<CleanupKey>()
        if mode == .exactSuggestion {
            for record in decisions.history where record.kind == .later || record.kind == .completed {
                excluded.formUnion(record.keys)
            }
        }
        var memberships = [CleanupKey: [Int]]()
        var remaining = [Int]()
        for (index, group) in groups.enumerated() {
            // An unavailable peer cannot be relied on as the surviving copy.
            let members = group.filter { verified.contains($0) && !existing.contains($0) }
            remaining.append(members.count)
            for key in members { memberships[key, default: []].append(index) }
        }
        var selected = Set<CleanupKey>()
        let mayOverride = mode == .manual && allowKeepOverride
        for item in ordered {
            let key = item.key
            guard decisions.canDelete, requested.contains(key), verified.contains(key), !excluded.contains(key),
                  mayOverride || !decisions.isProtected(key),
                  decisions.isStaged(key) == (mode == .review) else { continue }
            let indices = memberships[key] ?? []
            if mode == .exactSuggestion && (indices.isEmpty || indices.contains(where: { remaining[$0] <= 1 })) {
                continue
            }
            selected.insert(key)
            for index in indices { remaining[index] -= 1 }
        }

        // Retaining one owner protects every file in its bundle. Propagate to
        // other owners, including transitive overlaps through RAW/MOV/XMP files.
        var owners = [String: [CleanupKey]]()
        var protected = Set<String>()
        let overridable = mayOverride ? selected.filter(decisions.isProtected) : []
        for item in input {
            for resource in item.allResources {
                if selected.contains(item.key) {
                    owners[resource.id, default: []].append(item.key)
                    // A RAW may have been kept before it became a JPEG companion.
                    let resourceKey = unique[resource.id]?.key ?? CleanupKey(id: resource.id, version: resource.standaloneVersion ?? "")
                    if decisions.isProtected(resourceKey), !overridable.contains(resourceKey) {
                        protected.insert(resource.id)
                    }
                    if let version = resource.standaloneVersion, version != resourceKey.version {
                        let standalone = CleanupKey(id: resource.id, version: version)
                        if decisions.isProtected(standalone), !overridable.contains(standalone) { protected.insert(resource.id) }
                    }
                } else {
                    protected.insert(resource.id)
                }
            }
        }
        while let id = protected.popFirst() {
            for key in owners.removeValue(forKey: id) ?? [] {
                guard selected.remove(key) != nil, let item = unique[key.id] else { continue }
                protected.formUnion(item.allResources.map(\.id))
                for index in memberships[key] ?? [] { remaining[index] += 1 }
            }
        }
        keys = selected
        overriddenKeeps = selected.intersection(overridable)
        items = ordered.filter { selected.contains($0.key) }
        retained = Set(input.map(\.key)).subtracting(selected).subtracting(existing)
        requiresConfirmation = selected.contains { key in
            // A draft can be reopened after its reference disappeared, or in
            // a narrower album. Never infer a surviving copy from that draft.
            guard let groups = memberships[key] else { return mode == .review }
            return groups.contains { remaining[$0] == 0 }
        }

        var links = Set<CleanupKey>()
        var total: Int64 = 0
        var unknown = 0
        let resources = Dictionary(grouping: items.flatMap(\.allResources), by: \.id)
        for (id, copies) in resources {
            if copies.contains(where: \.hardLink) {
                links.formUnion(owners[id] ?? [])
            } else if let size = copies.first?.bytes, size >= 0, copies.allSatisfy({ $0.bytes == size }),
                      size <= Int64.max - total {
                total += size
            } else {
                unknown += 1
            }
        }
        bytes = total
        unknownCount = unknown
        hardLinks = links
    }

    @MainActor public func stage(in decisions: CleanupDecisions, confirmedLast: Bool = false, confirmedKeepOverride: Bool = false) throws {
        guard mode != .review else { throw CleanupReviewError.invalidDecision }
        try check(decisions, confirmedLast: confirmedLast)
        guard overriddenKeeps.isEmpty || confirmedKeepOverride else { throw CleanupReviewError.confirmationRequired }
        try decisions.setStaged(true, for: keys, overriding: overriddenKeeps)
    }

    /// Check immediately before acting on an explicitly confirmed final review.
    /// The source adapter must independently revalidate identity and permissions.
    @MainActor public func validate(in decisions: CleanupDecisions, confirmedLast: Bool = false) throws {
        guard mode == .review, !keys.isEmpty else { throw CleanupReviewError.invalidDecision }
        try check(decisions, confirmedLast: confirmedLast)
    }

    @MainActor private func check(_ decisions: CleanupDecisions, confirmedLast: Bool) throws {
        guard decisions.canDelete, revision == decisions.revision else { throw CleanupReviewError.stalePlan }
        guard !requiresConfirmation || confirmedLast else { throw CleanupReviewError.confirmationRequired }
    }

    public func albumRemoval(canRemove: Bool) -> CleanupAlbumRemovalPlan? {
        guard canRemove, !keys.isEmpty else { return nil }
        return CleanupAlbumRemovalPlan(keys: keys)
    }
}
