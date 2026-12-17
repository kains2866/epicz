import AppKit
import CleanupCore

extension CleanupWindowController {
    var canDelete: Bool {
        guard let run else { return false }
        return run.finished && run.valid && run.namespace != nil && !stale && decisions?.canDelete == true
    }
    var actionKeys: [String] {
        var keys = ["full"]
        guard let run, let decisions else { return keys }
        func canStage(_ id: String) -> Bool {
            guard !stale, run.namespace != nil, decisions.canDelete, !run.missing.contains(id),
                  let key = run.photos[id]?.key else { return false }
            return !decisions.isLocked(key) && !decisions.isKept(key) && !decisions.isStaged(key)
        }
        if !isScanFinished { keys.append("stop") }
        if decisions.canUndo { keys.append("undo") }
        if section == .duplicate && focused == nil && !rows.isEmpty && run.namespace != nil && !stale { keys.append("suggested") }
        if row?.record != nil { keys.append("restore") }
        if section == .pending, focused == nil, canDelete, run.source.album?.membership.contains(.remove) == true,
           run.source.provider?.canEditAlbumMembership == true { keys.append("remove") }
        if !selected.isEmpty {
            let photos = selected.compactMap { run.photos[$0] }
            if photos.contains(where: { !decisions.isLocked($0.key) }) { keys.append("lock") }
            if photos.contains(where: { decisions.isLocked($0.key) }) { keys.append("unlock") }
            keys.append("seen")
            if section == .pending { keys.append("unstage") }
            else if selected.contains(where: canStage) { keys.append("stage") }
        }
        if let row, row.ids.count > 1, row.record == nil {
            keys += ["later", "both", "complete"]
            if section != .duplicate { keys.append("ignore") }
            if !selected.isEmpty, selected.isSubset(of: row.ids), row.ids.contains(where: { !selected.contains($0) && canStage($0) }) {
                keys.append("keep")
            }
        }
        return keys
    }

    @objc func performAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        performReviewAction(key)
    }

    func performReviewAction(_ key: String) {
        guard actionKeys.contains(key), !mutation.isBusy, !checking else { return }
        if key == "full" { full = true; restart(); return }
        guard let run, let decisions else { return }
        let keys = Set(selected.compactMap { run.photos[$0]?.key })
        do {
            switch key {
            case "stop": run.cancel()
            case "undo": try decisions.undo()
            case "restore": if let record = row?.record { try decisions.remove(record) }
            case "lock", "unlock": try decisions.setLocked(key == "lock", for: keys)
            case "seen": try decisions.setSeen(true, for: keys)
            case "unstage": try decisions.setStaged(false, for: keys)
            case "remove": applyDeletion(albumOnly: true); return
            case "stage", "keep", "suggested":
                let suggested = key == "suggested"
                let ids = suggested ? Set(rows.flatMap(\.ids)).subtracting(rows.compactMap(\.keeper))
                    : key == "keep" ? Set(row?.ids ?? []).subtracting(selected) : selected
                let plan = deletionPlan(ids: ids, final: false, run: run, decisions: decisions, automatic: suggested)
                guard !plan.keys.isEmpty else { notice.stringValue = cleanupText("protected"); return }
                let partial = plan.keys.count != ids.count
                if (suggested || key == "keep" || partial || plan.requiresConfirmation) && !confirm(plan, title: cleanupText("stage"), warning: "", run: run) { return }
                guard self.run === run, !stale else { return }
                try plan.stage(in: decisions, confirmedLast: plan.requiresConfirmation)
            default:
                guard let row else { return }
                let ids = row.ids.filter { selected.contains($0) }
                if key == "both" && row.ids.count > 2 && ids.count != 2 { notice.stringValue = cleanupText("selectPair"); return }
                let members = (ids.count >= 2 && key != "complete" ? ids : row.ids).compactMap { run.photos[$0]?.key }
                if key == "ignore" && members.count != 2 { notice.stringValue = cleanupText("selectPair"); return }
                let choice: CleanupPairDecision = key == "ignore" ? .notSimilar : key == "later" ? .later : key == "both" ? .keepBoth : .completed
                try decisions.setDecision(choice, among: members, exact: section == .duplicate)
            }
            if focused != nil { leave() } else { refresh() }
        } catch { notice.stringValue = cleanupText("error") }
    }

    private func deletionPlan(ids: Set<String>, final: Bool, run: CleanupRun, decisions: CleanupDecisions, automatic: Bool = false) -> CleanupDeletionPlan {
        let items = run.order.compactMap { id -> CleanupDeletionItem? in
            guard let p = run.photos[id] else { return nil }
            return CleanupDeletionItem(key: p.key, bytes: p.file?.bytes, hardLink: p.file?.hardLink ?? false,
                favorite: p.asset?.isFavorite ?? false, edited: p.asset?.hasAdjustments ?? false,
                resources: p.file?.companionIDs.map { CleanupResource(id: $0, bytes: 0) } ?? [],
                verified: !run.missing.contains(id))
        }
        let groups = Array(run.session.duplicates.values) + run.matches.map { [$0.a, $0.b] }
        return CleanupDeletionPlan(items: items, groups: groups.map { ids in Set(ids.compactMap { run.photos[$0]?.key }) },
            requested: Set(ids.compactMap { run.photos[$0]?.key }), decisions: decisions, mode: final ? .review : automatic ? .exactSuggestion : .manual)
    }

    private func confirm(_ plan: CleanupDeletionPlan, title: String, warning: String, run: CleanupRun) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        let size = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
        alert.informativeText = [L10n.f("cleanup.selected", "已选 %d 张 · %@", plan.keys.count, plan.unknownCount == 0 ? size : "—"),
                                 warning, plan.requiresConfirmation ? cleanupText("last") : ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: 160))
        list.hasVerticalScroller = true
        let text = NSTextView(frame: list.bounds)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.string = plan.items.compactMap { item in
            guard let photo = run.photos[item.key.id] else { return nil }
            let name = photo.file?.urls.map(\.lastPathComponent).joined(separator: " + ") ?? photo.name
            return name + (item.favorite ? " ♥" : "") + (item.edited ? " ✎" : "") + (item.hardLink ? " · " + cleanupText("hardlink") : "")
        }.joined(separator: "\n")
        list.documentView = text
        alert.accessoryView = list
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.addButton(withTitle: title)
        return alert.runModal() == .alertSecondButtonReturn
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
        guard confirm(plan, title: title, warning: warning, run: run) else { checking = false; controls(); closeIfDetached(); return }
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
            (mutation.canUndo || decisions?.canUndo == true)
    }

    func undo() {
        guard canUndo else { return }
        guard mutation.canUndo else {
            do {
                try decisions?.undo()
                if focused != nil { leave() } else { refresh() }
            } catch { notice.stringValue = cleanupText("error") }
            return
        }
        checking = true
        controls()
        mutation.undo { [self] message in
            checking = false
            changed = true; invalidate(); notice.stringValue = message ?? ""
            closeIfDetached()
        }
    }
}
