import AppKit
import CleanupCore

enum CleanupSection: String, CaseIterable {
    case duplicate, visual, similar, quality, later, kept, ignored, done, locked, pending
    var flat: Bool { self == .quality || self == .pending || self == .locked }
    var groupsPhotos: Bool { self == .duplicate || self == .visual || self == .similar }
    var title: String {
        switch self {
        case .duplicate: return CleanupCategory.duplicate.title
        case .similar: return CleanupCategory.similar.title
        default: return cleanupText(rawValue)
        }
    }
}

struct CleanupRow {
    let id: String
    var ids: [String]
    let title: String
    var keeper: String?
    var keeperVotes: Int?
    var keeperReasons = [String: CleanupBurst.Reason]()
    var crop: CGRect?
    var records: [CleanupReviewRecord] = []
    var pendingPrefix = ""
    var record: CleanupReviewRecord? { records.first }

    @MainActor func fullyProtected(_ photos: [String: CleanupPhoto], missing: Set<String>, decisions: CleanupDecisions) -> Bool {
        guard record == nil, ids.count > 1 else { return false }
        return ids.allSatisfy { id in
            guard let key = photos[id]?.key, !key.version.isEmpty, !missing.contains(id), !decisions.isStaged(key) else { return false }
            return decisions.isKept(key) || decisions.isLocked(key)
        }
    }

    func keeperExplanation(photos: [String: CleanupPhoto]) -> String? {
        guard let votes = keeperVotes else { return nil }
        guard !keeperReasons.isEmpty else {
            return L10n.f("cleanup.ui.keeperVotes", "按睁眼、收藏、评分和画质逐对比较。这张获推荐 %d 次。", votes)
        }
        var lines = [L10n.f("cleanup.ui.keeperWins", "组内比较中获推荐 %d 次。", votes)]
        for (index, id) in ids.enumerated() {
            guard let reason = keeperReasons[id], let photo = photos[id] else { continue }
            let label: String
            switch reason {
            case .locked, .kept: label = cleanupText(reason.rawValue)
            default: label = cleanupText("reason." + reason.rawValue)
            }
            if ids.count == 2 { lines.append(label); continue }
            let repeated = ids.contains { $0 != id && photos[$0]?.name == photo.name }
            let name = repeated ? "#\(index + 1) · " + photo.name : photo.name
            lines.append(L10n.f("cleanup.ui.keeperAgainst", "%1$@（对比 %2$@）", label, name))
        }
        return lines.joined(separator: "\n")
    }
}

struct CleanupKeptSource {
    let row: CleanupRow?
    let records: [CleanupReviewRecord]
    let canRemove: Bool
}

@MainActor enum CleanupReviewState {
    static func keptSources(for key: CleanupKey, in rows: [CleanupRow], history: [CleanupReviewRecord],
                            fullScope: Bool) -> [CleanupKeptSource] {
        let visible = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let related = history.filter { record in
            guard record.kind == .keepBoth else { return false }
            if record.keys.contains(key) { return true }
            return key.id.hasPrefix("files:") && CleanupFileProtections(history: [record]).isKept(key)
        }
        var sources = [CleanupKeptSource]()
        for (batch, records) in Dictionary(grouping: related, by: { $0.batchID ?? $0.id }) {
            let row = visible[batch.uuidString]
            let visiblePairs = Set(row?.records ?? [])
            if let row, !visiblePairs.isDisjoint(with: records) {
                sources.append(CleanupKeptSource(row: row, records: row.records, canRemove: false))
            }
            // A partially visible batch can still protect this photo through
            // unmatched pairs. Never remove an unrelated pair in that batch.
            let missing = records.filter { !visiblePairs.contains($0) }
            if !missing.isEmpty { sources.append(CleanupKeptSource(row: nil, records: missing, canRemove: fullScope)) }
        }
        return sources.sorted { ($0.records.first?.date ?? .distantPast) > ($1.records.first?.date ?? .distantPast) }
    }

    static func keptKeys(in photos: [String: CleanupPhoto], decisions: CleanupDecisions,
                         history: [CleanupReviewRecord]? = nil) -> Set<CleanupKey> {
        let kept = (history ?? decisions.history).filter { $0.kind == .keepBoth }
        guard !kept.isEmpty else { return [] }
        // Folder keys can inherit protection when the link count changes.
        if photos.first?.key.hasPrefix("files:") == true {
            return Set(photos.values.lazy.map(\.key).filter { decisions.isKept($0) })
        }
        return Set(kept.lazy.flatMap(\.keys).filter { photos[$0.id]?.key == $0 })
    }

    static func pendingBytes(for keys: Set<CleanupKey>, run: CleanupRun, decisions: CleanupDecisions) -> Int64? {
        guard case .folder = run.source, run.valid, run.finished, run.photos.count == run.total,
              !keys.isEmpty, decisions.canDelete else { return nil }
        var items = [CleanupDeletionItem]()
        for key in keys {
            guard let photo = run.photos[key.id], photo.key == key, !key.version.isEmpty,
                  decisions.isStaged(key), !decisions.isKept(key), !decisions.isLocked(key),
                  !run.missing.contains(key.id), photo.digest != nil, let file = photo.file else { return nil }
            items.append(.init(key: key, bytes: file.bytes, hardLink: file.hardLink,
                               resources: file.companionIDs.map { CleanupResource(id: $0, bytes: 0) }))
        }
        return bundleBytes(items, companionOwners: run.companionOwners, decisions: decisions) { run.photos[$0] != nil }
    }

    // Each bundle's byte count already includes its sidecars. A companion
    // may itself be the primary file of a photo that stays in the folder.
    static func bundleBytes(_ items: [CleanupDeletionItem], companionOwners: [String: [String]],
                            decisions: CleanupDecisions, isPrimary: (String) -> Bool) -> Int64? {
        let ids = Set(items.map(\.key.id))
        var resources = Set<String>()
        var total: Int64 = 0
        for item in items {
            guard let bytes = item.bytes, bytes >= 0, !item.hardLink else { return nil }
            for resource in [item.key.id] + item.resources.map(\.id) {
                guard resources.insert(resource).inserted, ids.contains(resource) || !isPrimary(resource),
                      !(companionOwners[resource] ?? []).contains(where: { !ids.contains($0) }),
                      !decisions.isLocked(.init(id: resource, version: "")) else { return nil }
            }
            let (next, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = next
        }
        return total
    }

    private static var shared: CleanupDecisions?
    private static func directory() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        return root.appendingPathComponent(AppInfo.dataFolderName).appendingPathComponent("CleanupDecisions")
    }

    static func reset() throws {
        guard !QuietTest.on else { return }
        if let shared { try shared.reset() }
        else { try CleanupDecisions.reset(directory: directory()) }
    }

    static func store(persistent: Bool) throws -> CleanupDecisions {
        guard persistent && !QuietTest.on else { return try CleanupDecisions(directory: nil) }
        if let shared { return shared.makeSession() }
        let store = try CleanupDecisions(directory: directory())
        shared = store
        return store.makeSession()
    }

    static func rows(_ section: CleanupSection, run: CleanupRun, decisions: CleanupDecisions,
                     history: [CleanupReviewRecord]? = nil, expanded: Set<UUID> = []) -> [CleanupRow] {
        let photos = run.photos
        var rows = [CleanupRow]()
        switch section {
        case .duplicate:
            let decided = Set((history ?? decisions.history).lazy.filter { $0.keys.count == 2 }.flatMap(\.keys))
            for (digest, ids) in run.session.duplicates.sorted(by: { $0.key < $1.key }) {
                // All members have the same digest. Separate already decided
                // pairs when a later batch introduces a new member.
                let available = ids.compactMap { photos[$0]?.key }.filter { !decisions.isStaged($0) }
                guard available.count > 1 else { continue }
                if decided.isDisjoint(with: available) {
                    rows.append(CleanupRow(id: digest, ids: available.map(\.id), title: section.title,
                        keeper: available.first(where: decisions.isLocked)?.id ?? available[0].id))
                    continue
                }
                var groups = [[CleanupKey]]()
                for key in available {
                    if let index = groups.firstIndex(where: { group in
                        group.allSatisfy { decisions.isPending($0, key, exact: true) }
                    }) { groups[index].append(key) } else { groups.append([key]) }
                }
                for (i, group) in groups.enumerated() {
                    if group.count > 1 {
                        rows.append(CleanupRow(id: i == 0 ? digest : digest + group[0].id, ids: group.map(\.id), title: section.title,
                                               keeper: group.first(where: decisions.isLocked)?.id ?? group[0].id))
                    }
                    for prior in groups.prefix(i) {
                        for a in prior { for b in group where decisions.isPending(a, b, exact: true) {
                            rows.append(CleanupRow(id: digest + a.id + b.id, ids: [a.id, b.id], title: section.title))
                        } }
                    }
                }
            }
        case .visual, .similar:
            return matchRows(section, matches: run.matches, photos: photos, decisions: decisions)
        case .pending:
            let independent = !run.finished && run.source.provider != nil && run.namespace != nil
            let pending = independent ? run.pendingReview.photos : photos
            var firstByName = [String: Int]()
            for id in independent ? run.pendingReview.order : run.order {
                guard let photo = pending[id], decisions.isStaged(photo.key),
                      run.photoForReview(id)?.key == photo.key else { continue }
                let index = rows.count
                rows.append(CleanupRow(id: id, ids: [id], title: section.title))
                // Even date and dimensions may match. Number only repeated names,
                // using the position in this list, never the library's asset ID.
                if let first = firstByName[photo.name] {
                    rows[first].pendingPrefix = "#\(first + 1) · "
                    rows[index].pendingPrefix = "#\(index + 1) · "
                } else { firstByName[photo.name] = index }
            }
        case .quality, .locked:
            for id in run.order {
                guard let photo = photos[id] else { continue }
                let include = section == .locked ? decisions.isLocked(photo.key)
                    : (photo.closed || photo.blurry) && !decisions.isSeen(photo.key) && !decisions.isStaged(photo.key)
                if include { rows.append(CleanupRow(id: id, ids: [id], title: section.title)) }
            }
        default:
            var batches = [UUID: Int]()
            for record in history ?? decisions.history {
                switch (section, record.kind) {
                case (.later, .later), (.kept, .keepBoth), (.ignored, .notSimilar), (.done, .completed), (.done, .seen):
                    break
                default: continue
                }
                guard record.keys.allSatisfy({ photos[$0.id]?.key == $0 }) else { continue }
                let batch = record.batchID ?? record.id
                if let index = batches[batch] {
                    rows[index].records.append(record)
                } else {
                    batches[batch] = rows.count
                    rows.append(CleanupRow(id: batch.uuidString, ids: record.keys.map(\.id), title: section.title, records: [record]))
                }
            }
            return rows.flatMap { row -> [CleanupRow] in
                guard row.records.count > 1, let batch = row.record?.batchID else { return [row] }
                let ids = Set(row.records.flatMap(\.keys).map(\.id)).sorted()
                let count = L10n.f("cleanup.ui.pairCount", "%d 对", row.records.count)
                let summary = CleanupRow(id: row.id, ids: ids, title: "\(section.title) · \(count)", records: row.records)
                guard expanded.contains(batch) else { return [summary] }
                return [summary] + row.records.map {
                    CleanupRow(id: $0.id.uuidString, ids: $0.keys.map(\.id), title: section.title, records: [$0])
                }
            }
        }
        return rows
    }

    static func matchRows(_ section: CleanupSection, matches: [CleanupMatch], photos: [String: CleanupPhoto],
                          decisions: CleanupDecisions) -> [CleanupRow] {
        var pairs = [Set<String>: CleanupMatch]()
        var groups = [[String]]()
        var edges = [(String, String)]()
        for match in matches where (match.evidence == nil) == (section == .similar) {
            guard let a = photos[match.a], let b = photos[match.b], a.digest == nil || a.digest != b.digest,
                  decisions.isPending(a.key, b.key) else { continue }
            pairs[[a.id, b.id]] = match
            // Crop coordinates are specific to one ordered pair. Keep its wider frame pinned.
            if let evidence = match.evidence, evidence.crop == nil { edges.append((a.id, b.id)) }
            else if match.evidence?.cropInFirst == false { groups.append([b.id, a.id]) }
            else { groups.append([a.id, b.id]) }
        }
        groups += CleanupVisualGroups.groups(edges)
        return groups.map { ids in
            var votes = [String: Int]()
            var evidence = [CleanupVisualEvidence]()
            for (i, id) in ids.enumerated() {
                for other in ids.prefix(i) {
                    guard let match = pairs[[id, other]] else { continue }
                    votes[match.keeper, default: 0] += 1
                    if let proof = match.evidence { evidence.append(proof) }
                }
            }
            var labels = [section.title]
            if evidence.contains(where: { $0.crop != nil }) { labels.append(cleanupText("crop")) }
            if evidence.contains(where: \.colorShift) { labels.append(cleanupText("color")) }
            if evidence.contains(where: \.transformed) { labels.append(cleanupText("transform")) }
            if evidence.contains(where: \.compressed) { labels.append(cleanupText("compression")) }
            let protected = ids.compactMap { photos[$0]?.key }.first { decisions.isLocked($0) || decisions.isKept($0) }
            let keeper = protected?.id ?? ids.max { votes[$0, default: 0] < votes[$1, default: 0] }
            var reasons = [String: CleanupBurst.Reason]()
            if protected == nil, let keeper {
                for other in ids where other != keeper {
                    guard let pair = pairs[[keeper, other]], pair.keeper == keeper else { continue }
                    reasons[other] = pair.reason
                }
            }
            return CleanupRow(id: section.rawValue + ids.joined(separator: "\0"), ids: ids,
                              title: labels.joined(separator: " · "), keeper: keeper,
                              keeperVotes: protected == nil ? keeper.flatMap { votes[$0] } : nil,
                              keeperReasons: reasons, crop: evidence.first?.crop)
        }
    }
}
