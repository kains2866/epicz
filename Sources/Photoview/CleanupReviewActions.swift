import AppKit
import CleanupCore

// NSAlert otherwise focuses the filenames, selects all text and scrolls to the
// middle of a long list. Keep mouse selection and copying available.
private final class CleanupFileList: NSTextView {
    override var canBecomeKeyView: Bool { false }
    private var previewKeys = [CleanupKey]()
    private(set) var previewKey: CleanupKey?

    @discardableResult static func attach(to alert: NSAlert, names: [String], previewKeys: [CleanupKey] = []) -> CleanupFileList {
        let height = CGFloat(min(8, max(1, names.count)) * 20 + 24)
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: height))
        list.wantsLayer = true
        list.layer?.cornerRadius = 8
        list.layer?.masksToBounds = true
        list.layer?.borderWidth = 1
        list.layer?.borderColor = NSColor.separatorColor.cgColor
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        let text = CleanupFileList(frame: list.bounds)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.font = .systemFont(ofSize: 13)
        text.textColor = .labelColor
        text.setNames(names, previewKeys: previewKeys)
        list.documentView = text
        alert.accessoryView = list
        return text
    }

    private func setNames(_ names: [String], previewKeys: [CleanupKey]) {
        string = names.joined(separator: "\n")
        guard !previewKeys.isEmpty, names.count == previewKeys.count, let textStorage else { return }
        self.previewKeys = previewKeys
        // Link ranges follow the exact displayed strings, including combined
        // filenames, badges and line breaks. Never look up a photo by its name.
        var start = 0
        textStorage.beginEditing()
        for (index, name) in names.enumerated() {
            let range = NSRange(location: start, length: name.utf16.count)
            textStorage.addAttributes([.link: "preview:\(index)", .toolTip: cleanupText("preview")], range: range)
            start = NSMaxRange(range) + 1
        }
        textStorage.endEditing()
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        guard let window, NSApp.modalWindow === window, let storage = textStorage,
              charIndex >= 0, charIndex < storage.length,
              let target = storage.attribute(.link, at: charIndex, effectiveRange: nil) as? String,
              let index = Int(target.dropFirst("preview:".count)), previewKeys.indices.contains(index) else { return }
        previewKey = previewKeys[index]
        NSApp.abortModal()
    }
}

extension CleanupWindowController {
    var canDelete: Bool {
        guard let run, !stale, run.namespace != nil, let decisions, decisions.canDelete else { return false }
        if run.finished {
            guard !run.restoring, run.valid, run.historyCurrent, run.source.provider?.hasLimitedAccess != true else { return false }
            if section == .pending, CleanupPendingReview.fullLibrary(run), let namespace = run.namespace {
                guard !run.pendingReview.isChecking, run.pendingReview.unavailable.isEmpty else { return false }
                let expected = decisions.staged.filter { $0.id.hasPrefix(namespace + ":") }
                let shown = rows.flatMap(\.ids)
                return !shown.isEmpty && shown.count == expected.count && shown.allSatisfy { id in
                    guard let photo = run.photos[id] else { return false }
                    return expected.contains(photo.key) && !run.missing.contains(id) && !decisions.isLocked(photo.key) && !decisions.isKept(photo.key)
                }
            }
            return true
        }
        return section == .pending && run.pendingReview.ready(ids: Set(rows.flatMap(\.ids)), run: run, decisions: decisions)
    }
    var actionKeys: [String] { availableActions(for: selected) }

    var obsoleteDrafts: Set<CleanupKey> {
        guard let run, run.valid, run.historyCurrent, !stale, let decisions else { return [] }
        let all = CleanupPendingReview.fullLibrary(run)
        if !run.finished { return all ? run.pendingReview.unresolved.intersection(decisions.staged) : [] }
        // Only an unfiltered, fully authorized scope can identify missing drafts.
        return decisions.staged.filter { draft in
            guard let photo = run.photos[draft.id] else {
                return all && run.namespace.map { draft.id.hasPrefix($0 + ":") } == true
            }
            return photo.key != draft
        }
    }

    private static func stageExclusion(_ id: String, run: CleanupRun, decisions: CleanupDecisions) -> String? {
        guard let key = run.photos[id]?.key, !key.version.isEmpty, !run.missing.contains(id) else { return "unverified" }
        if decisions.isStaged(key) { return "pending" }
        return nil
    }

    func keepImpact(for id: String) -> Int {
        keepImpact(excluding: [id])
    }

    func keepImpact(excluding kept: Set<String>) -> Int {
        guard let row else { return 0 }
        return stageImpact(for: Set(row.ids).subtracting(kept))
    }

    func stageImpact(for ids: Set<String>) -> Int {
        guard !stale, let run, let decisions else { return 0 }
        return Self.stagingCounts(for: ids, run: run, decisions: decisions).eligible
    }

    static func stagingCounts(for ids: Set<String>, run: CleanupRun, decisions: CleanupDecisions) -> (eligible: Int, excluded: [String: Int]) {
        guard !run.stopped, !run.restoring, run.namespace != nil, decisions.canDelete else { return (0, [:]) }
        var excluded = [String: Int]()
        let candidates = ids.filter { id in
            guard let reason = stageExclusion(id, run: run, decisions: decisions) else { return true }
            excluded[reason, default: 0] += 1
            return false
        }
        guard !candidates.isEmpty, !run.companionOwners.isEmpty else { return (candidates.count, excluded) }

        // A retained owner of any requested RAW, MOV or XMP protects the entire bundle.
        // Group membership affects confirmation, not which manual requests can be staged.
        var scope = candidates
        for candidate in candidates {
            scope.formUnion(run.companionOwners[candidate] ?? [])
            for resource in run.photos[candidate]?.file?.companionIDs ?? [] {
                scope.insert(resource)
                scope.formUnion(run.companionOwners[resource] ?? [])
            }
        }
        let items = scope.compactMap { deletionItem($0, run: run) }
        let requested = Set(candidates.compactMap { run.photos[$0]?.key })
        let eligible = CleanupDeletionPlan(items: items, groups: [], requested: requested, decisions: decisions,
                                           allowKeepOverride: true).keys.count
        if eligible < candidates.count { excluded["protectedCompanion"] = candidates.count - eligible }
        return (eligible, excluded)
    }

    func cardActions(for group: CleanupRow) -> [String: [String]] {
        guard let run, let decisions else { return [:] }
        if run.restoring && section != .pending { return [:] }
        let eligible = Set(group.ids.filter { id in
            !stale && !run.stopped && run.namespace != nil && decisions.canDelete &&
                Self.stageExclusion(id, run: run, decisions: decisions) == nil
        })
        var result = [String: [String]]()
        for id in group.ids {
            guard let photo = run.photoForReview(id) else { continue }
            if section == .pending {
                if decisions.isStaged(photo.key) { result[id] = ["unstage"] }
                continue
            }
            var keys = [String]()
            if eligible.count > (eligible.contains(id) ? 1 : 0) { keys.append("keep") }
            if eligible.contains(id), run.companionOwners.isEmpty || stageImpact(for: [id]) > 0 { keys.append("stage") }
            result[id] = keys
        }
        return result
    }

    private func retainKeys(_ run: CleanupRun, _ decisions: CleanupDecisions) -> [CleanupKey] {
        guard run.namespace != nil else { return [] }
        let targets = retainTargets
        let keys = targets.compactMap { run.photos[$0]?.key }
        guard keys.count == targets.count,
              keys.allSatisfy({ !$0.version.isEmpty && !decisions.isStaged($0) }) else { return [] }
        switch keys.count {
        case 1: return decisions.isProtected(keys[0]) ? [] : keys
        case 2: return decisions.isPending(keys[0], keys[1], honorLegacyReviews: false) ? keys : []
        default: return []
        }
    }

    func availableActions(for selection: Set<String>) -> [String] {
        guard let run, let decisions else { return [] }
        var keys = ["full"]
        guard !stale else { return keys }
        if !isScanFinished { keys.append("stop") }
        if section == .pending && focused == nil && !obsoleteDrafts.isEmpty { keys.append("staleDrafts") }
        if run.restoring {
            if section == .pending, !selection.isEmpty, selection.isSubset(of: run.pendingReview.photos.keys) {
                keys.append("unstage")
            }
            return keys
        }
        if decisions.canUndo { keys.append("undo") }
        if section == .duplicate && focused == nil && !run.stopped && !rows.isEmpty && run.namespace != nil && decisions.canDelete { keys.append("suggested") }
        if section == .pending, focused == nil, canDelete, run.source.album?.membership.contains(.remove) == true,
           run.source.provider?.canEditAlbumMembership == true { keys.append("remove") }
        if !selection.isEmpty {
            if section == .pending { keys.append("unstage") }
            else if stageImpact(for: selection) > 0 { keys.append("stage") }
        }
        if let focused, section.toReview {
            keys.append("later")
            if !retainKeys(run, decisions).isEmpty { keys.append("retain") }
            if section.groupsPhotos, stageImpact(for: Set(focused.ids)) > 0 { keys.append("deleteAll") }
        }
        if section.groupsPhotos, !selection.isEmpty, let row, selection.isSubset(of: row.ids),
           keepImpact(excluding: selection) > 0 {
            keys.append("keep")
        }
        return keys
    }

    func performReviewAction(_ key: String, targets: Set<String>? = nil) {
        let selection = targets ?? selected
        guard !mutation.isBusy, !checking, availableActions(for: selection).contains(key) else { return }
        if key == "full" { full = true; restart(); return }
        if key == "later" { skipCurrentComparison(); return }
        guard let run, let decisions else { return }
        if key != "stop", run.source.provider != nil, !run.historyCurrent || run.namespace != run.source.namespace {
            libraryChanged()
            return
        }
        let keys = Set(selection.compactMap { run.photoForReview($0)?.key })
        func target(_ affected: Set<CleanupKey>) -> String {
            if affected.count == 1, let key = affected.first, let photo = run.photoForReview(key.id), photo.key == key { return photo.name }
            return L10n.f("cleanup.detail.count", "%d 张", affected.count)
        }
        var message = L10n.f("cleanup.ui.reviewSaved", "已记录「%@」", cleanupText(key))
        do {
            switch key {
            case "stop": run.cancel(); refresh(); return
            case "undo": undoReview(); return
            case "retain":
                let members = retainKeys(run, decisions)
                guard !members.isEmpty else { feedback(cleanupText("changed")); return }
                try decisions.retain(members)
            case "unstage", "staleDrafts":
                let affected = key == "staleDrafts" ? obsoleteDrafts : keys.filter(decisions.isStaged)
                guard !affected.isEmpty else { return }
                let name = target(affected)
                try decisions.setStaged(false, for: affected)
                message = L10n.f("cleanup.ui.didUnstage", "已将 %@ 移出待删除", name)
            case "remove": applyDeletion(albumOnly: true); return
            case "stage", "keep", "suggested", "deleteAll":
                let suggested = key == "suggested"
                let ids: Set<String>
                switch key {
                case "suggested": ids = Set(rows.flatMap(\.ids)).subtracting(rows.compactMap(\.keeper))
                case "keep": ids = Set(row?.ids ?? []).subtracting(selection)
                case "deleteAll": ids = Set(focused?.ids ?? [])
                default: ids = selection
                }
                let plan = deletionPlan(ids: ids, final: false, run: run, decisions: decisions, automatic: suggested)
                guard !plan.keys.isEmpty else { feedback(cleanupText("protected")); return }
                let skipped = ids.count - plan.keys.count
                let skippedText = skipped > 0 ? L10n.f("cleanup.ui.skippedProtected", "跳过 %d 张受保护或不可用的照片", skipped) : ""
                let checked = key == "keep" && selection.count == 1 && selected.count > 1
                    ? plan.keys.filter { selected.contains($0.id) }.count : 0
                let override = plan.overriddenKeeps.isEmpty ? "" : keepOverrideWarning(plan.overriddenKeeps.count)
                if key == "deleteAll" {
                    guard try stageGroup(plan, skipped: skippedText, override: override, run: run, decisions: decisions) else { return }
                } else {
                    var summary = ""
                    if suggested {
                        let retained = Set(rows.flatMap(\.ids)).subtracting(plan.keys.map(\.id)).count
                        summary = L10n.f("cleanup.ui.keptCount", "保留 %d 张", retained)
                    } else if checked > 0 {
                        summary = L10n.f("cleanup.ui.keepConflict", "你勾选的照片中，有 %d 张也会加入待删除。", checked)
                    }
                    let category = section
                    let comparison = row?.id
                    let needsPrompt = suggested || plan.requiresConfirmation || checked > 0 || !override.isEmpty
                    if needsPrompt {
                        let warning = [override, summary, skippedText].filter { !$0.isEmpty }.joined(separator: "\n")
                        guard confirm(plan, title: cleanupText("stage"), warning: warning, run: run,
                                      destructive: !override.isEmpty) else { return }
                    }
                    guard self.run === run, self.decisions === decisions, run.valid, !run.restoring, run.historyCurrent,
                          !stale, section == category, row?.id == comparison else { return }
                    if needsPrompt {
                        let fresh = deletionPlan(ids: ids, final: false, run: run, decisions: decisions, automatic: suggested)
                        guard plan.keys == fresh.keys, plan.items == fresh.items,
                              plan.overriddenKeeps == fresh.overriddenKeeps, plan.requiresConfirmation == fresh.requiresConfirmation,
                              plan.overriddenKeeps.isEmpty || reviewMembersCurrent(plan.keys, run: run)
                        else { throw CleanupReviewError.stalePlan }
                    }
                    try plan.stage(in: decisions, confirmedLast: plan.requiresConfirmation, confirmedKeepOverride: !override.isEmpty)
                }
                let staged = Set(plan.keys.map(\.id))
                let affected = relatedGroupCount(for: staged)
                let related = affected > 1 ? L10n.f("cleanup.ui.related", "涉及 %d 个分组", affected) : ""
                message = [L10n.f("cleanup.ui.queued", "已将 %@ 加入待删除", target(plan.keys)), skippedText, related]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            default: return
            }
            continueReview(after: key == "deleteAll" ? "stage" : key)
            if key == "keep", selection.count == 1, let id = selection.first, let photo = run.photos[id] {
                let remaining = relatedGroupCount(for: selection) - (focused?.ids.contains(id) == true ? 1 : 0)
                if remaining > 0 { message += " · " + L10n.f("cleanup.ui.sharedPhoto", "%1$@ 还出现在另外 %2$d 组", photo.name, remaining) }
            }
            feedback(message, undoable: true)
        } catch CleanupReviewError.stalePlan { feedback(cleanupText("changed")) }
        catch { feedback(cleanupText("error")) }
    }

    private func keepOverrideWarning(_ count: Int) -> String {
        L10n.f("cleanup.ui.overrideKeep", "%d 张照片已保留。将它们加入待删除会覆盖之前的保留决定。", count)
    }

    private func reviewMembersCurrent(_ keys: some Sequence<CleanupKey>, run: CleanupRun) -> Bool {
        keys.allSatisfy { key in
            guard let photo = run.photos[key.id], photo.key == key else { return false }
            if let file = photo.file { return file.identities.allSatisfy { $0.value.stillMatches($0.key) } }
            guard let asset = photo.asset else { return false }
            return run.source.provider?.isCurrent(asset) == true
        }
    }

    private func stageGroup(_ plan: CleanupDeletionPlan, skipped: String, override: String,
                            run: CleanupRun, decisions: CleanupDecisions) throws -> Bool {
        guard let host = window, host.isVisible, host.attachedSheet == nil, let group = focused,
              !refreshingLibrary, !run.restoring, run.valid, run.historyCurrent else { throw CleanupReviewError.stalePlan }
        let category = section
        let versions = group.ids.compactMap { run.photos[$0]?.key }
        guard versions.count == group.ids.count else { throw CleanupReviewError.stalePlan }
        checking = true
        defer {
            checking = false
            finishLibraryCheck()
            controls()
            closeIfDetached()
        }
        controls()
        let title = L10n.f("cleanup.ui.queueGroup", "将本组可删除的 %d 张加入待删除", plan.keys.count)
        let warning = [override, cleanupText("deleteAllHint"), skipped].filter { !$0.isEmpty }.joined(separator: "\n")
        guard confirm(plan, title: title, warning: warning, run: run, destructive: true) else { return false }
        // runModal spins the main loop. Even protected members belong to the reviewed snapshot.
        guard window === host, host.isVisible, host.attachedSheet == nil, self.run === run, self.decisions === decisions,
              !stale, !refreshingLibrary, !mutation.isBusy, !run.restoring, run.valid, run.historyCurrent,
              section == category, focused?.id == group.id, focused?.ids == group.ids,
              reviewMembersCurrent(versions, run: run) else { throw CleanupReviewError.stalePlan }
        let fresh = deletionPlan(ids: Set(group.ids), final: false, run: run, decisions: decisions)
        // The scan can add unrelated photos to retained while the confirmation is open.
        guard plan.keys == fresh.keys, plan.items == fresh.items, plan.overriddenKeeps == fresh.overriddenKeeps,
              plan.requiresConfirmation == fresh.requiresConfirmation else { throw CleanupReviewError.stalePlan }
        try plan.stage(in: decisions, confirmedLast: plan.requiresConfirmation, confirmedKeepOverride: !override.isEmpty)
        return true
    }

    private static func deletionItem(_ id: String, run: CleanupRun) -> CleanupDeletionItem? {
        guard let p = run.photos[id] else { return nil }
        return CleanupDeletionItem(key: p.key, bytes: p.file?.bytes, hardLink: p.file?.hardLink ?? false,
            favorite: p.asset?.isFavorite ?? false, edited: p.asset?.hasAdjustments ?? false,
            resources: p.file?.companionResources ?? [],
            verified: !run.missing.contains(id))
    }

    private func deletionPlan(ids: Set<String>, final: Bool, run: CleanupRun, decisions: CleanupDecisions, automatic: Bool = false) -> CleanupDeletionPlan {
        let items = run.order.compactMap { Self.deletionItem($0, run: run) }
        let groups = Array(run.session.duplicates.values) + run.matches.map { [$0.a, $0.b] }
        return CleanupDeletionPlan(items: items, groups: groups.map { ids in Set(ids.compactMap { run.photos[$0]?.key }) },
            requested: Set(ids.compactMap { run.photos[$0]?.key }), decisions: decisions,
            mode: final ? .review : automatic ? .exactSuggestion : .manual,
            allowKeepOverride: !final && !automatic)
    }

    @objc func showUnavailablePhotos() {
        guard !checking, !mutation.isBusy, focused == nil else { return }
        let names = unavailableNames
        guard !names.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("cleanup.ui.unavailableCount", "无法核对 (%d)", names.count)
        alert.informativeText = cleanupText("downloadOriginals")
        CleanupFileList.attach(to: alert, names: names)
        alert.addButton(withTitle: L10n.t("alert.close", "关闭"))
        alert.runModal()
    }

    private func confirm(_ plan: CleanupDeletionPlan, title: String, warning: String, run: CleanupRun,
                         destructive: Bool = false, final: Bool = false, albumOnly: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        var scope = final && plan.keys.count > 1
            ? L10n.f("photoLibrary.batch.all", "「%1$@」中的全部 %2$d 张照片", cleanupText("pending"), plan.keys.count)
            : L10n.f("cleanup.detail.count", "%d 张", plan.keys.count)
        if plan.unknownCount == 0 { scope += " · " + ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file) }
        let lastKey = !final ? "stageLast" : run.finished ? "last" : "pendingLast"
        let last = plan.requiresConfirmation && !albumOnly ? cleanupText(lastKey) : ""
        alert.informativeText = [scope, final ? pendingScope : "", warning, plan.hardLinks.isEmpty ? "" : cleanupText("hardlinkNote"), last,
                                 final ? cleanupText("previewFromList") : ""]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let reviewed = final && !run.finished ? run.pendingReview.photos : run.photos
        var prefixes = [String: String]()
        if final {
            for row in rows where !row.pendingPrefix.isEmpty { prefixes[row.id] = row.pendingPrefix }
        }
        var names = [String]()
        for item in plan.items {
            guard let photo = reviewed[item.key.id], photo.key == item.key else { return false }
            let name = photo.file?.urls.map(\.lastPathComponent).joined(separator: " + ") ?? photo.name
            var badges = (item.favorite ? " ♥" : "") + (item.edited ? " ✎" : "") + (item.hardLink ? " · " + cleanupText("hardlink") : "")
            if plan.overriddenKeeps.contains(item.key) { badges += " · " + cleanupText("kept") }
            names.append((prefixes[photo.id] ?? "") + name + badges)
        }
        let text = CleanupFileList.attach(to: alert, names: names, previewKeys: final ? plan.items.map(\.key) : [])
        let accept = alert.addButton(withTitle: final && plan.keys.count > 1
            ? title + " (" + L10n.f("cleanup.ui.allCount", "全部 %d 张", plan.keys.count) + ")" : title)
        if final { accept.setAccessibilityHelp(pendingScope) }
        accept.hasDestructiveAction = destructive
        accept.keyEquivalent = destructive ? "" : "\r"
        let cancel = alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        cancel.keyEquivalent = "\u{1b}"
        if destructive { alert.window.initialFirstResponder = cancel }
        let response = alert.runModal()
        if let key = text.previewKey {
            previewPending(key, in: run)
            return false
        }
        return response == .alertFirstButtonReturn
    }

    func applyDeletion(albumOnly: Bool) {
        guard canDelete, !checking, !mutation.isBusy, let decisions, let run, run.historyCurrent,
              section == .pending, focused == nil else { return }
        let ids = Set(rows.flatMap(\.ids))
        let targets = ids.compactMap { run.finished ? run.photos[$0] : run.pendingReview.photos[$0] }
        guard !ids.isEmpty, targets.count == ids.count else { notice.stringValue = cleanupText("changed"); return }
        let album = albumOnly ? run.source.album : nil
        guard !albumOnly || (run.finished && album?.membership.contains(.remove) == true) else { return }
        let files = run.source.provider == nil
        let title = files ? L10n.t("cleanup.trash", "移到废纸篓") : cleanupText(albumOnly ? "remove" : "delete")
        let external = files && Trash.usesLocalCopy(targets.flatMap { $0.file?.urls ?? [] })
        let warning: String
        if let album {
            warning = L10n.f("membership.confirmRemove", "从“%2$@”移除 %1$d 张照片。照片仍会保留在图库中。", ids.count, album.title)
        } else if files { warning = external ? L10n.t("set.trashNote", "") : "" }
        else { warning = cleanupText("warning") }
        let sameQueue = { [weak self] in
            guard let self, self.run === run, self.decisions === decisions, !self.stale, run.historyCurrent,
                  self.window?.isVisible == true, self.section == .pending, self.focused == nil else { return false }
            return Set(self.rows.flatMap(\.ids)) == ids
        }
        let revision = mutation.fileRevision
        var uncertain = false
        let finish: (Set<String>, String?) -> Void = { [weak self] succeeded, message in
            guard let self else { return }
            endDeletionProgress()
            checking = false
            defer { closeIfDetached() }
            if uncertain || !succeeded.isEmpty || mutation.fileRevision != revision {
                changed = true
                if files || albumOnly { invalidate() }
            }
            if !run.pendingReview.unavailable.isEmpty, self.run === run, !stale {
                updateProgress(run)
            } else if let message { notice.stringValue = message; notice.toolTip = message }
            var failure = files || !run.pendingReview.unavailable.isEmpty ? nil : message
            if !succeeded.isEmpty {
                let keys = Set(targets.filter { succeeded.contains($0.asset?.id ?? $0.id) }.map(\.key))
                do { try decisions.finishDeletion(of: keys) } catch {
                    guard !files, !albumOnly else { invalidate(message: cleanupText("error")); return }
                    failure = cleanupText("error")
                }
                if !files, !albumOnly, self.run === run { removeConfirmedRows(Set(keys.map(\.id))) }
            }
            finishLibraryCheck(deleted: !files && !albumOnly && !succeeded.isEmpty,
                               failure: failure, uncertain: uncertain)
            refresh()
        }
        if !run.finished {
            checking = true; controls()
            run.pendingReview.delete(ids: ids, run: run, decisions: decisions, mutation: mutation,
                whileCurrent: sameQueue, confirm: { plan in
                    confirm(plan, title: title, warning: warning, run: run, destructive: true, final: true)
                }, started: { beginVerification($0, total: targets.count) }, progress: verificationProgress,
                submitting: submittingDeletion, uncertain: { uncertain = true }, completion: finish)
            return
        }
        let plan = deletionPlan(ids: ids, final: true, run: run, decisions: decisions)
        let required = ids.union(run.deletionPeers(of: ids))
        let versions = required.compactMap { run.photos[$0]?.asset }
        func photosCurrent(_ provider: SystemLibraryProviding) -> Bool {
            versions.count == required.count && provider.areCurrent(versions)
        }
        guard plan.keys.count == ids.count, plan.keys == Set(targets.map(\.key)),
              run.source.provider.map(photosCurrent) ?? true, run.historyCurrent else {
            notice.stringValue = cleanupText("changed"); return
        }
        checking = true; controls()
        guard confirm(plan, title: title, warning: warning, run: run, destructive: true, final: true, albumOnly: albumOnly) else {
            checking = false; finishLibraryCheck(); controls(); closeIfDetached(); return
        }
        let current = { [weak self] in
            sameQueue() && self?.canDelete == true &&
                (try? plan.validate(in: decisions, confirmedLast: plan.requiresConfirmation)) != nil
        }
        guard current() else { finish([], cleanupText("changed")); return }
        let verify = !albumOnly && CleanupPendingReview.fullLibrary(run)
        let task = Task {
            guard !Task.isCancelled else { finish([], nil); return }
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
                if verify {
                    guard await CleanupPendingReview.verifyLocal(targets, run: run, provider: provider,
                                                                 whileCurrent: current, progress: verificationProgress) else {
                        finish([], Task.isCancelled ? nil : cleanupText("changed")); return
                    }
                }
                let valid = await provider.checkReviewVersions(LibraryReviewVersions(items: versions))
                guard !Task.isCancelled else { finish([], nil); return }
                guard valid, versions.count == required.count, current() else {
                    finish([], cleanupText("changed")); return
                }
                if !albumOnly { submittingDeletion() }
                mutation.delete(targets.compactMap(\.asset), source: provider, removingFrom: album,
                                whileCurrent: current, uncertain: { uncertain = true }, completion: finish)
            }
        }
        if verify { beginVerification(task, total: targets.count) }
    }

    var canUndo: Bool {
        guard run?.restoring != true, !checking, !mutation.isBusy, window?.attachedSheet == nil else { return false }
        if mutation.hasUndo(after: decisions?.lastUndoTime) { return mutation.canUndo }
        return !stale && decisions?.canUndo == true
    }

    func undoReview() {
        guard !stale, run?.restoring != true, decisions?.canUndo == true, !checking, !mutation.isBusy else { return }
        do {
            let time = decisions?.lastUndoTime
            try decisions?.undo()
            continueReview(after: "undo", undoTime: time)
            feedback(cleanupText("undoDone"))
        } catch { feedback(cleanupText("error")) }
    }

    func undo() {
        guard canUndo else { return }
        guard mutation.hasUndo(after: decisions?.lastUndoTime) else { undoReview(); return }
        checking = true
        controls()
        mutation.undo { [weak self] message in
            guard let self else { return }
            checking = false
            changed = true; invalidate(); notice.stringValue = message ?? ""
            closeIfDetached()
        }
    }
}
