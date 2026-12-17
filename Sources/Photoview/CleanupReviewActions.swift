import AppKit
import CleanupCore

extension CleanupWindowController {
    var canDelete: Bool {
        guard let run else { return false }
        return run.finished && run.valid && run.namespace != nil && !stale && decisions?.canDelete == true
    }
    var actionKeys: [String] { availableActions(for: selected) }

    var obsoleteDrafts: Set<CleanupKey> {
        guard let run, run.finished, run.valid, !stale, let decisions else { return [] }
        // Absence in this folder, album or search is not evidence of deletion.
        return decisions.staged.filter { draft in
            guard let photo = run.photos[draft.id] else { return false }
            return photo.key != draft
        }
    }

    private func canStage(_ id: String) -> Bool {
        guard !stale, let run, run.namespace != nil, let decisions, decisions.canDelete,
              !run.missing.contains(id), let key = run.photos[id]?.key, !key.version.isEmpty else { return false }
        return !decisions.isLocked(key) && !decisions.isKept(key) && !decisions.isStaged(key)
    }

    func keepImpact(for id: String) -> Int {
        guard let row, row.ids.count > 2, let run, let decisions else { return 1 }
        let candidates = row.ids.filter { $0 != id && canStage($0) }
        guard !run.companionOwners.isEmpty else { return candidates.count }

        // A retained owner of any requested RAW, MOV or XMP protects the entire bundle.
        // Group membership affects confirmation, not which manual requests can be staged.
        var scope = Set(candidates)
        for candidate in candidates {
            scope.formUnion(run.companionOwners[candidate] ?? [])
            for resource in run.photos[candidate]?.file?.companionIDs ?? [] {
                scope.insert(resource)
                scope.formUnion(run.companionOwners[resource] ?? [])
            }
        }
        let items = scope.compactMap { deletionItem($0, run: run) }
        let requested = Set(candidates.compactMap { run.photos[$0]?.key })
        return CleanupDeletionPlan(items: items, groups: [], requested: requested, decisions: decisions).keys.count
    }

    func cardActions(for group: CleanupRow) -> [String: [String]] {
        guard let run, let decisions, group.record == nil else { return [:] }
        let eligible = Set(group.ids.filter(canStage))
        var result = [String: [String]]()
        for id in group.ids {
            guard let photo = run.photos[id] else { continue }
            if section == .pending { result[id] = ["unstage"]; continue }
            if section == .locked { result[id] = ["unlock"]; continue }
            var keys = [String]()
            if eligible.count > (eligible.contains(id) ? 1 : 0) { keys.append("keep") }
            if eligible.contains(id) { keys.append("stage") }
            if section == .quality && !decisions.isSeen(photo.key) { keys.append("seen") }
            keys.append(decisions.isLocked(photo.key) ? "unlock" : "lock")
            result[id] = keys
        }
        return result
    }

    func availableActions(for selection: Set<String>) -> [String] {
        var keys = ["full"]
        guard let run, let decisions else { return keys }
        guard !stale else { return keys }
        if !isScanFinished { keys.append("stop") }
        if decisions.canUndo { keys.append("undo") }
        if section == .duplicate && focused == nil && !rows.isEmpty && run.namespace != nil && decisions.canDelete { keys.append("suggested") }
        if let row, let record = row.record {
            keys.append("restore")
            if row.records.count > 1, let batch = record.batchID { keys.append(expanded.contains(batch) ? "collapsePairs" : "expandPairs") }
        }
        if section == .pending && focused == nil && !obsoleteDrafts.isEmpty { keys.append("staleDrafts") }
        if section == .pending, focused == nil, canDelete, run.source.album?.membership.contains(.remove) == true,
           run.source.provider?.canEditAlbumMembership == true { keys.append("remove") }
        if !selection.isEmpty {
            let photos = selection.compactMap { run.photos[$0] }
            if photos.contains(where: { !decisions.isLocked($0.key) }) { keys.append("lock") }
            if photos.contains(where: { decisions.isLocked($0.key) }) { keys.append("unlock") }
            if section != .pending && section != .done && photos.contains(where: { !decisions.isSeen($0.key) }) { keys.append("seen") }
            if section == .pending { keys.append("unstage") }
            else if selection.contains(where: canStage) { keys.append("stage") }
        }
        if let row, row.ids.count > 1, row.record == nil {
            keys += ["later", "both", "complete"]
            if section != .duplicate && (row.ids.count == 2 || selection.intersection(row.ids).count == 2) { keys.append("ignore") }
            if !selection.isEmpty, selection.isSubset(of: row.ids), row.ids.contains(where: { !selection.contains($0) && canStage($0) }) {
                keys.append("keep")
            }
        }
        return keys
    }

    func performReviewAction(_ key: String, targets: Set<String>? = nil) {
        let selection = targets ?? selected
        guard !mutation.isBusy, !checking, availableActions(for: selection).contains(key) else { return }
        if key == "full" { full = true; restart(); return }
        guard let run, let decisions else { return }
        let keys = Set(selection.compactMap { run.photos[$0]?.key })
        func target(_ affected: Set<CleanupKey>) -> String {
            if affected.count == 1, let key = affected.first, let photo = run.photos[key.id], photo.key == key { return photo.name }
            return L10n.f("cleanup.detail.count", "%d 张", affected.count)
        }
        var message = L10n.f("cleanup.ui.reviewSaved", "已记录「%@」", cleanupText(key))
        do {
            switch key {
            case "stop": run.cancel(); refresh(); return
            case "undo": undoReview(); return
            case "expandPairs", "collapsePairs":
                guard let id = row?.record?.batchID else { return }
                if key == "expandPairs" { expanded.insert(id) } else { expanded.remove(id) }
                leave(); return
            case "restore":
                guard let row else { return }
                try decisions.remove(row.records)
                reopenComparison(row)
                feedback(message, undoable: true)
                return
            case "unstage", "staleDrafts":
                let affected = key == "staleDrafts" ? obsoleteDrafts : keys.filter(decisions.isStaged)
                guard !affected.isEmpty else { return }
                try decisions.setStaged(false, for: affected)
                message = L10n.f("cleanup.ui.didUnstage", "已将 %@ 移出待删除", target(affected))
            case "lock", "unlock":
                let locking = key == "lock"
                let affected = keys.filter { decisions.isLocked($0) != locking }
                guard !affected.isEmpty else { return }
                try decisions.setLocked(locking, for: affected)
                message = locking ? L10n.f("cleanup.ui.didLock", "已锁定 %@", target(affected))
                                  : L10n.f("cleanup.ui.didUnlock", "已解锁 %@", target(affected))
            case "seen": try decisions.setSeen(true, for: keys)
            case "remove": applyDeletion(albumOnly: true); return
            case "stage", "keep", "suggested":
                let suggested = key == "suggested"
                let ids = suggested ? Set(rows.flatMap(\.ids)).subtracting(rows.compactMap(\.keeper))
                    : key == "keep" ? Set(row?.ids ?? []).subtracting(selection) : selection
                let plan = deletionPlan(ids: ids, final: false, run: run, decisions: decisions, automatic: suggested)
                guard !plan.keys.isEmpty else { feedback(cleanupText("protected")); return }
                let skipped = ids.count - plan.keys.count
                let skippedText = skipped > 0 ? L10n.f("cleanup.ui.skippedProtected", "跳过 %d 张受保护或不可用的照片", skipped) : ""
                if suggested || plan.requiresConfirmation {
                    let retained = Set(rows.flatMap(\.ids)).subtracting(plan.keys.map(\.id)).count
                    let summary = suggested ? L10n.f("cleanup.ui.keptCount", "保留 %d 张", retained) : ""
                    let warning = [summary, skippedText].filter { !$0.isEmpty }.joined(separator: "\n")
                    guard confirm(plan, title: cleanupText("stage"), warning: warning, run: run) else { return }
                }
                guard self.run === run, run.valid, !stale else { return }
                try plan.stage(in: decisions, confirmedLast: plan.requiresConfirmation)
                let staged = Set(plan.keys.map(\.id))
                let affected = relatedGroupCount(for: staged)
                let related = affected > 1 ? L10n.f("cleanup.ui.related", "涉及 %d 个分组", affected) : ""
                message = [L10n.f("cleanup.ui.queued", "已将 %@ 加入待删除", target(plan.keys)), skippedText, related]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            default:
                guard let row else { return }
                let ids = key == "ignore" && row.ids.count > 2 ? row.ids.filter(selection.contains) : row.ids
                let members = ids.compactMap { run.photos[$0]?.key }
                guard members.count == ids.count, key != "ignore" || members.count == 2 else { feedback(cleanupText("selectPair")); return }
                let choice: CleanupPairDecision = key == "ignore" ? .notSimilar : key == "later" ? .later : key == "both" ? .keepBoth : .completed
                try decisions.setDecision(choice, among: members, exact: section == .duplicate)
            }
            continueReview(after: key)
            feedback(message, undoable: true)
        } catch { feedback(cleanupText("error")) }
    }

    private func deletionItem(_ id: String, run: CleanupRun) -> CleanupDeletionItem? {
        guard let p = run.photos[id] else { return nil }
        return CleanupDeletionItem(key: p.key, bytes: p.file?.bytes, hardLink: p.file?.hardLink ?? false,
            favorite: p.asset?.isFavorite ?? false, edited: p.asset?.hasAdjustments ?? false,
            resources: p.file?.companionIDs.map { CleanupResource(id: $0, bytes: 0) } ?? [],
            verified: !run.missing.contains(id))
    }

    private func deletionPlan(ids: Set<String>, final: Bool, run: CleanupRun, decisions: CleanupDecisions, automatic: Bool = false) -> CleanupDeletionPlan {
        let items = run.order.compactMap { deletionItem($0, run: run) }
        let groups = Array(run.session.duplicates.values) + run.matches.map { [$0.a, $0.b] }
        return CleanupDeletionPlan(items: items, groups: groups.map { ids in Set(ids.compactMap { run.photos[$0]?.key }) },
            requested: Set(ids.compactMap { run.photos[$0]?.key }), decisions: decisions, mode: final ? .review : automatic ? .exactSuggestion : .manual)
    }

    private func confirm(_ plan: CleanupDeletionPlan, title: String, warning: String, run: CleanupRun, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        let size = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
        alert.informativeText = [L10n.f("cleanup.selected", "已选 %d 张 · %@", plan.keys.count, plan.unknownCount == 0 ? size : "—"),
                                 warning, plan.hardLinks.isEmpty ? "" : cleanupText("hardlinkNote"),
                                 plan.requiresConfirmation ? cleanupText("last") : ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let height = CGFloat(min(8, max(1, plan.items.count)) * 20 + 24)
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: height))
        list.wantsLayer = true
        list.layer?.cornerRadius = 8
        list.layer?.masksToBounds = true
        list.layer?.borderWidth = 1
        list.layer?.borderColor = NSColor.separatorColor.cgColor
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        let text = NSTextView(frame: list.bounds)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.font = .systemFont(ofSize: 13)
        text.textColor = .labelColor
        text.string = plan.items.compactMap { item in
            guard let photo = run.photos[item.key.id] else { return nil }
            let name = photo.file?.urls.map(\.lastPathComponent).joined(separator: " + ") ?? photo.name
            return name + (item.favorite ? " ♥" : "") + (item.edited ? " ✎" : "") + (item.hardLink ? " · " + cleanupText("hardlink") : "")
        }.joined(separator: "\n")
        list.documentView = text
        alert.accessoryView = list
        let accept = alert.addButton(withTitle: title)
        accept.hasDestructiveAction = destructive
        accept.keyEquivalent = destructive ? "" : "\r"
        let cancel = alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        cancel.keyEquivalent = "\u{1b}"
        if destructive { alert.window.initialFirstResponder = cancel }
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applyDeletion(albumOnly: Bool) {
        guard canDelete, !checking, !mutation.isBusy, let decisions, let run, section == .pending, focused == nil else { return }
        let ids = Set(rows.flatMap(\.ids))
        let plan = deletionPlan(ids: ids, final: true, run: run, decisions: decisions)
        guard plan.keys.count == ids.count, !ids.isEmpty else { notice.stringValue = cleanupText("changed"); return }
        let album = albumOnly ? run.source.album : nil
        guard !albumOnly || album?.membership.contains(.remove) == true else { return }
        let files = run.source.provider == nil
        let title = files ? L10n.t("cleanup.trash", "移到废纸篓") : cleanupText(albumOnly ? "remove" : "delete")
        let external = files && Trash.usesLocalCopy(plan.keys.flatMap { run.photos[$0.id]?.file?.urls ?? [] })
        let warning = files ? (external ? L10n.t("set.trashNote", "") : "") : albumOnly ? album?.title ?? "" : cleanupText("warning")
        checking = true; controls()
        guard confirm(plan, title: title, warning: warning, run: run, destructive: true) else { checking = false; controls(); closeIfDetached(); return }
        let targets = plan.keys.compactMap { run.photos[$0.id] }
        let peers = Array(run.session.duplicates.values) + run.matches.map { [$0.a, $0.b] }
        let required = ids.union(peers.filter { !ids.isDisjoint(with: $0) }.flatMap { $0 })
        let current = { [weak self] in
            self?.run === run && self?.canDelete == true && self?.window?.isVisible == true &&
                (try? plan.validate(in: decisions, confirmedLast: plan.requiresConfirmation)) != nil
        }
        let revision = mutation.fileRevision
        let finish: (Set<String>, String?) -> Void = { [self] succeeded, message in
            checking = false
            defer { closeIfDetached() }
            if !succeeded.isEmpty || mutation.fileRevision != revision { changed = true; invalidate() }
            if let message { notice.stringValue = message; notice.toolTip = message }
            if !succeeded.isEmpty {
                let keys = Set(targets.filter { succeeded.contains($0.asset?.id ?? $0.id) }.map(\.key))
                do { try decisions.finishDeletion(of: keys) } catch { notice.stringValue = cleanupText("error") }
            }
            refresh()
        }
        Task {
            guard current() else { finish([], cleanupText("changed")); return }
            switch run.source {
            case let .folder(folder):
                let known = folder.knownPhotoFiles
                let check = required.compactMap { run.photos[$0] }
                let safe = await Task.detached {
                    let inventory = CleanupFolderResources.Inventory(knownPhotoFiles: known)
                    return check.allSatisfy { photo in
                        guard let unit = photo.unit, let old = photo.file,
                              let fresh = CleanupFolderResources(unit: unit, inventory: inventory) else { return false }
                        return fresh.id == old.id && fresh.version == old.version && fresh.urls == old.urls &&
                            old.identities.allSatisfy { $0.value.stillMatches($0.key) }
                    }
                }.value
                guard safe, current() else { finish([], cleanupText("changed")); return }
                var urls = [String: [URL]](), expected = [URL: RawFileSafety.FileIdentity]()
                for photo in targets {
                    urls[photo.id] = photo.file?.urls
                    expected.merge(photo.file?.identities ?? [:]) { first, _ in first }
                }
                mutation.trash(urls, known: known, expected: expected, whileCurrent: current, completion: finish)
            case let .photos(provider, _, _, _, _):
                guard required.allSatisfy({ run.photos[$0]?.asset.map(provider.isCurrent) == true }), current() else {
                    finish([], cleanupText("changed")); return
                }
                mutation.delete(targets.compactMap(\.asset), source: provider, removingFrom: album, whileCurrent: current, completion: finish)
            }
        }
    }

    var canUndo: Bool {
        !checking && !mutation.isBusy && window?.attachedSheet == nil &&
            (mutation.hasUndo(after: decisions?.lastUndoTime) ? mutation.canUndo : decisions?.canUndo == true)
    }

    func undoReview() {
        guard decisions?.canUndo == true, !checking, !mutation.isBusy else { return }
        do {
            try decisions?.undo()
            continueReview(after: "undo")
            feedback(cleanupText("undoDone"))
        } catch { feedback(cleanupText("error")) }
    }

    func undo() {
        guard canUndo else { return }
        guard mutation.hasUndo(after: decisions?.lastUndoTime) else { undoReview(); return }
        checking = true
        controls()
        mutation.undo { [self] message in
            checking = false
            changed = true; invalidate(); notice.stringValue = message ?? ""
            closeIfDetached()
        }
    }
}
