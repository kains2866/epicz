import AppKit

extension SystemPhotoLibraryViewController {
    private func comparisonTarget(_ sender: Any?) -> LibraryImageItem? {
        guard let item = displayedAsset, let window = view.window, window === NSApp.keyWindow,
              window.attachedSheet == nil, !(window.firstResponder is NSText) else { return nil }
        let origin = (sender as? NSMenuItem)?.representedObject
        if let target = origin as? LibraryMenuTarget { return target === filmstripMenuTarget ? contextAsset : nil }
        if let previous = origin as? LibraryImageItem, previous != item { return nil }
        return item
    }

    func validateComparison(_ menu: NSMenuItem) -> Bool? {
        switch menu.action {
        case #selector(toggleCompare(_:)), #selector(toggleCompare4(_:)):
            let count = comparison?.grid?.panes.count ?? 0
            menu.state = (menu.action == #selector(toggleCompare(_:)) ? count == 2 : count >= 3) ? .on : .off
            return comparisonTarget(menu) != nil && (assets?.count ?? 0) >= 2
        case #selector(toggleCompareSync(_:)):
            menu.state = comparison?.synced == true ? .on : .off
            return displayedAsset != nil && comparison?.grid != nil
        case #selector(toggleBeforeAfter(_:)):
            menu.state = comparison?.overlay != nil ? .on : .off
            return comparisonTarget(menu) != nil
        default: return nil
        }
    }

    func handleComparisonKey(_ event: NSEvent) -> Bool {
        guard let action = Shortcuts.action(for: event) else { return false }
        switch action {
        case .compare, .compare4, .beforeAfter, .comparePane, .compareSync:
            guard !event.isARepeat, comparisonTarget(nil) != nil else { return true }
            switch action {
            case .compare: toggleCompare(nil)
            case .compare4: toggleCompare4(nil)
            case .beforeAfter: toggleBeforeAfter(nil)
            case .compareSync: toggleCompareSync(nil)
            case .comparePane:
                if let comparison, let grid = comparison.grid { comparison.activate((comparison.active + 1) % grid.panes.count) }
            default: break
            }
            return true
        case .rotateCW, .rotateCCW: return comparison != nil
        default: return false
        }
    }

    @objc func toggleCompare(_ sender: Any?) { openGrid(2, sender: sender) }
    @objc func toggleCompare4(_ sender: Any?) { openGrid(4, sender: sender) }
    @objc func toggleCompareSync(_ sender: Any?) {
        guard displayedAsset != nil, let assets else { return }
        comparison?.toggleSync()
        comparison?.updateLabels(in: assets, details: details)
    }

    private func makeComparison(beforeAfter: Bool) -> LibraryPhotoComparison {
        endComparison(resume: false)
        suspendCanvas(preserveViewport: beforeAfter)
        let session = LibraryPhotoComparison(beforeAfter: beforeAfter, source: source, canvas: canvas,
            canRead: { [weak self] in self?.hasAccess() == true }, close: { [weak self] in self?.endComparison(resume: true) })
        comparison = session
        session.onLabelsChanged = { [weak self] in
            guard let self, let assets = self.assets else { return }
            self.comparison?.updateLabels(in: assets, details: self.details)
        }
        session.onStale = { [weak self] in self?.revalidateSnapshot() }
        session.onActivate = { [weak self] in self?.displayComparisonItem($0) }
        session.onNavigate = { [weak self] in self?.navigate($0, bounce: true) }
        session.onBoundary = { [weak self] first in
            if self?.comparison?.overlay != nil { self?.endComparison(resume: true) }
            if first { self?.goFirst(nil) } else { self?.goLast(nil) }
        }
        session.onInput = { [weak self] in self?.handleComparisonKey($0) ?? true }
        session.onFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        session.onInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        return session
    }

    private func openGrid(_ desired: Int, sender: Any?) {
        guard let target = comparisonTarget(sender), let assets, assets.count >= 2 else { return }
        let existing = comparison?.grid != nil ? comparison : nil
        let old = existing?.renditions.map(\.item) ?? []
        if desired == 2 ? old.count == 2 : old.count >= 3 { endComparison(resume: true); return }
        let selected = existing == nil ? orderedSelectionIDs : []
        let useSelection = selected.count >= 2
        let count = useSelection ? min(4, selected.count) : min(desired, assets.count)
        var items = useSelection ? selected.prefix(count).compactMap { assets.index(of: $0).map(assets.item(at:)) }
                                 : Array(old.prefix(count))
        var active = existing?.active ?? (count == 2 ? 1 : 0)
        if active >= count { items[count - 1] = old[active]; active = count - 1 }
        var next = old.compactMap { assets.index(of: $0.id) }.max().map { $0 + 1 } ?? assets.index(of: target.id) ?? 0
        while items.count < count {
            let item = assets.item(at: next % assets.count)
            if !items.contains(where: { $0.id == item.id }) { items.append(item) }
            next += 1
        }
        let session = existing ?? makeComparison(beforeAfter: false)
        session.setItems(items, active: active)
        session.updateLabels(in: assets, details: details)
        if selected.count > 4 {
            session.showMessage(L10n.f("msg.compareFirstFour", "选了 %d 张，只对比前 4 张", selected.count), empty: false)
        }
    }

    func navigateComparison(_ delta: Int, in assets: LibraryAssets) {
        guard let comparison, let i = assets.index(of: comparison.renditions[comparison.active].item.id) else { return }
        let occupied = Set(comparison.renditions.map { $0.item.id })
        for distance in 1...min(assets.count, occupied.count + 1) {
            let index = ((i + delta.signum() * distance) % assets.count + assets.count) % assets.count
            if !occupied.contains(assets.item(at: index).id) { showComparisonItem(index, in: assets); return }
        }
    }

    func showComparisonItem(_ index: Int, in assets: LibraryAssets) {
        guard let comparison else { return }
        var items = comparison.renditions.map(\.item)
        items[comparison.active] = assets.item(at: index)
        comparison.setItems(items, active: comparison.active)
        comparison.updateLabels(in: assets, details: details)
    }

    @objc func toggleBeforeAfter(_ sender: Any?) {
        guard let target = comparisonTarget(sender), let assets else { return }
        if comparison?.overlay != nil { endComparison(resume: true); return }
        let ids = orderedSelectionIDs
        let context = (sender as? NSMenuItem)?.representedObject is LibraryMenuTarget
        let session = makeComparison(beforeAfter: true)
        if !context, ids.count == 2 {
            let pair = ids.compactMap { assets.index(of: $0).map(assets.item(at:)) }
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
        guard current.count == old.count else { endComparison(resume: true); return }
        comparison.view.isHidden = false
        if !current.isEmpty { comparison.setItems(current, sameAsset: beforeAfterSubject != nil, active: comparison.active) }
        comparison.updateLabels(in: snapshot, details: details)
    }
}
