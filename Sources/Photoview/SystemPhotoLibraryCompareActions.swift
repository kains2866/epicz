import AppKit

extension SystemPhotoLibraryViewController {
    private func comparisonTarget(_ sender: Any?) -> LibraryImageItem? {
        guard !isPeeking, let window = view.window, window === NSApp.keyWindow,
              window.attachedSheet == nil, !(window.firstResponder is NSText),
              comparison != nil || selectionCanUseSavedPhotos else { return nil }
        return savedPhotoTarget(sender)
    }

    func validateComparison(_ menu: NSMenuItem) -> Bool? {
        let action = (menu.representedObject as? LibraryContextTarget)?.action ?? menu.action
        switch action {
        case #selector(compareSelection(_:)):
            let count = orderedSelectionIDs.count
            CompareView.updateSelectionTitle(menu, count: count)
            return comparison?.grid == nil && count >= 2 && comparisonTarget(menu) != nil
        case #selector(toggleCompare(_:)), #selector(toggleCompare4(_:)), #selector(compareCount(_:)):
            let count = comparison?.grid?.panes.count ?? 0
            let explicit = action == #selector(compareCount(_:))
            let desired = explicit ? menu.tag : (action == #selector(toggleCompare(_:)) ? 2 : 4)
            guard CompareView.counts.contains(desired) else { return false }
            menu.state = count == desired ? .on : .off
            guard let target = comparisonTarget(menu), let assets else { return false }
            return gridCandidates(from: target, in: assets, upTo: explicit ? desired : 2).count >= (explicit ? desired : 2)
        case #selector(toggleCompareSync(_:)):
            menu.state = comparison?.synced == true ? .on : .off
            return displayedAsset != nil && comparison?.grid != nil
        case #selector(toggleBeforeAfter(_:)):
            menu.state = comparison?.overlay != nil ? .on : .off
            guard comparisonTarget(menu) != nil, let assets else { return false }
            if comparison?.overlay != nil { return true }
            return overlayPair(menu, in: assets)?.allSatisfy(canUseSavedPhoto) != false
        default: return nil
        }
    }

    func handleComparisonKey(_ event: NSEvent) -> Bool {
        guard let action = Shortcuts.action(for: event) else { return false }
        switch action {
        case .comparePane:
            guard let comparison, let grid = comparison.grid else { return false }
            if !event.isARepeat, comparisonTarget(nil) != nil {
                comparison.activate((comparison.active + 1) % grid.panes.count)
            }
            return true
        case .compare, .compare4, .beforeAfter, .compareSync:
            guard !event.isARepeat, comparisonTarget(nil) != nil else { return true }
            switch action {
            case .compare: toggleCompare(nil)
            case .compare4: toggleCompare4(nil)
            case .beforeAfter: toggleBeforeAfter(nil)
            case .compareSync: toggleCompareSync(nil)
            default: break
            }
            return true
        case .rotateCW, .rotateCCW: return comparison != nil
        default: return false
        }
    }

    @objc func toggleCompare(_ sender: Any?) { openGrid(2, sender: sender) }
    @objc func toggleCompare4(_ sender: Any?) { openGrid(4, sender: sender) }
    @objc func compareCount(_ sender: NSMenuItem) {
        guard CompareView.counts.contains(sender.tag) else { return }
        openGrid(sender.tag, sender: sender)
    }
    @objc func compareSelection(_ sender: NSMenuItem) {
        guard comparison?.grid == nil, orderedSelectionIDs.count >= 2 else { return }
        openGrid(CompareView.counts.upperBound, sender: sender)
    }
    @objc func toggleCompareSync(_ sender: Any?) {
        guard displayedAsset != nil, let assets else { return }
        comparison?.toggleSync()
        comparison?.updateLabels(in: assets, details: details, picks: browsingPicks)
    }

    private func makeComparison(beforeAfter: Bool) -> LibraryPhotoComparison {
        stopSlideshow()
        endComparison(resume: false)
        suspendCanvas(preserveViewport: beforeAfter)
        let session = LibraryPhotoComparison(beforeAfter: beforeAfter, source: source, canvas: canvas, overlayArea: overlayArea,
            canRead: { [weak self] in self?.hasAccess() == true }, close: { [weak self] in self?.endComparison(resume: true) })
        session.overlay?.beforeView.windowDragHandle = titleBar
        session.overlay?.afterView.windowDragHandle = titleBar
        comparison = session
        session.onLabelsChanged = { [weak self] in
            guard let self, let assets = self.assets else { return }
            self.comparison?.updateLabels(in: assets, details: self.details, picks: self.browsingPicks)
        }
        session.onStale = { [weak self] in self?.revalidateSnapshot() }
        session.onActivate = { [weak self] in self?.displayComparisonItem($0) }
        session.onNavigate = { [weak self] in self?.navigate($0, bounce: true) }
        session.onBoundary = { [weak self] first in
            let wasOverlay = self?.comparison?.overlay != nil
            if first { self?.goFirst(nil) } else { self?.goLast(nil) }
            if wasOverlay { self?.focusCanvas() }
        }
        session.onInput = { [weak self] in self?.handleComparisonKey($0) ?? true }
        session.onFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        session.onInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        return session
    }

    private func gridCandidates(from target: LibraryImageItem, in assets: LibraryAssets, upTo desired: Int) -> [LibraryImageItem] {
        let old = comparison?.grid == nil ? [] : comparison?.renditions.map(\.item) ?? []
        let selected = old.isEmpty ? orderedSelectionIDs : []
        if selected.count >= 2 {
            let picked = selected.prefix(desired).compactMap { assets.index(of: $0).map(assets.item(at:)) }
            return picked.allSatisfy(canUseSavedPhoto) ? picked : []
        }
        var items = Array(old.prefix(desired))
        if let comparison, comparison.active >= desired, old.indices.contains(comparison.active) {
            items[desired - 1] = old[comparison.active]
        }
        let next = old.compactMap { assets.index(of: $0.id) }.max().map { $0 + 1 } ?? assets.index(of: target.id) ?? 0
        for offset in 0..<assets.count {
            if items.count == desired { break }
            let item = assets.item(at: (next + offset) % assets.count)
            if canUseSavedPhoto(item), !items.contains(where: { $0.id == item.id }) { items.append(item) }
        }
        return items
    }

    private func openGrid(_ desired: Int, sender: Any?) {
        guard let target = comparisonTarget(sender), let assets, assets.count >= 2 else { return }
        let existing = comparison?.grid != nil ? comparison : nil
        let oldCount = existing?.renditions.count ?? 0
        if oldCount == desired { endComparison(resume: true); return }
        let selectionCount = existing == nil ? orderedSelectionIDs.count : 0
        let items = gridCandidates(from: target, in: assets, upTo: desired)
        guard items.count >= 2 else { return }
        if oldCount == items.count { endComparison(resume: true); return }
        let active = min(existing?.active ?? (items.count == 2 ? 1 : 0), items.count - 1)
        let session = existing ?? makeComparison(beforeAfter: false)
        session.setItems(items, active: active)
        session.updateLabels(in: assets, details: details, picks: browsingPicks)
        if desired == 4, selectionCount > 4 {
            session.showMessage(L10n.f("msg.compareFirstFour", "选了 %d 张，只对比前 4 张", selectionCount), empty: false)
        } else if desired == CompareView.counts.upperBound, selectionCount > desired {
            session.showMessage(CompareView.limitMessage, empty: false)
        }
    }

    func navigateComparison(_ delta: Int, in assets: LibraryAssets) {
        guard let comparison, let i = assets.index(of: comparison.renditions[comparison.active].item.id) else { return }
        let occupied = Set(comparison.renditions.map { $0.item.id })
        for distance in 1..<assets.count {
            let index = ((i + delta.signum() * distance) % assets.count + assets.count) % assets.count
            let item = assets.item(at: index)
            if !item.isVideo, !occupied.contains(item.id) { showComparisonItem(index, in: assets); return }
        }
    }

    func showComparisonItem(_ index: Int, in assets: LibraryAssets) {
        let item = assets.item(at: index)
        guard let comparison, !item.isVideo else { return }
        var items = comparison.renditions.map(\.item)
        items[comparison.active] = item
        comparison.setItems(items, active: comparison.active)
        comparison.updateLabels(in: assets, details: details, picks: browsingPicks)
    }

    @objc func toggleBeforeAfter(_ sender: Any?) {
        guard let target = comparisonTarget(sender), let assets else { return }
        if comparison?.overlay != nil { endComparison(resume: true); return }
        let pair = overlayPair(sender, in: assets)
        guard pair?.allSatisfy(canUseSavedPhoto) != false else { return }
        let session = makeComparison(beforeAfter: true)
        if let pair {
            session.setItems(pair, active: 0)
        } else {
            displayComparisonItem(target, preserveSelection: true)
            beforeAfterSubject = target
            if target.hasAdjustments { session.setItems([target, target], sameAsset: true, active: 0) }
            else {
                session.showMessage(L10n.t("photoLibrary.compare.noEdits",
                    "此照片尚未编辑。要对比两张独立的照片，请关闭对比，选中两张照片，再打开修图前后对比。"), empty: true)
            }
        }
    }

    private func overlayPair(_ sender: Any?, in assets: LibraryAssets) -> [LibraryImageItem]? {
        let context = ((sender as? NSMenuItem)?.representedObject as? LibraryContextTarget)?.menuTarget != nil
        let ids = orderedSelectionIDs
        guard !context, ids.count == 2 else { return nil }
        return ids.compactMap { assets.index(of: $0).map(assets.item(at:)) }
    }

    func reconcileComparison(in snapshot: LibraryAssets) {
        guard let comparison else { return }
        if let subject = beforeAfterSubject,
           snapshot.index(of: subject.id).map(snapshot.item(at:))?.hasAdjustments != subject.hasAdjustments {
            endComparison(resume: true); return
        }
        if comparison.grid != nil {
            comparison.removeMissing(in: snapshot)
            if comparison.renditions.count < 2 { endComparison(resume: true); return }
        }
        let old = comparison.renditions.map(\.item)
        let current = old.compactMap { snapshot.index(of: $0.id).map(snapshot.item(at:)) }
        guard current.count == old.count, !current.contains(where: \.isVideo) else { endComparison(resume: true); return }
        comparison.view.isHidden = false
        if !current.isEmpty { comparison.setItems(current, sameAsset: beforeAfterSubject != nil, active: comparison.active) }
        comparison.updateLabels(in: snapshot, details: details, picks: browsingPicks)
    }
}
