import AppKit
import Photos

@MainActor
final class LibraryPhotoComparison {
    let grid: CompareView?
    let overlay: EpiczBeforeAfterView?
    let view: NSView
    private let source: SystemLibraryProviding
    private(set) var renditions: [LibraryComparisonRendition] = []
    private(set) var active = 0
    private(set) var synced = true
    private var placing = false
    private var shared: ZoomableImageView.ViewState?
    let close: () -> Void
    let canRead: () -> Bool
    var onLabelsChanged: (() -> Void)?
    var onStale: (() -> Void)?
    var onActivate: ((LibraryImageItem) -> Void)?
    var onNavigate: ((Int) -> Void)?
    var onBoundary: ((Bool) -> Void)?
    var onInput: ((NSEvent) -> Bool)?
    var onFilmstrip: (() -> Void)?
    var onInfo: (() -> Void)?
    private let controls = NSStackView()
    private let overlayArea: NSLayoutGuide
    private var keyMonitor: Any?

    init(beforeAfter: Bool, source: SystemLibraryProviding, canvas: NSView, overlayArea: NSLayoutGuide,
         canRead: @escaping () -> Bool, close: @escaping () -> Void) {
        self.overlayArea = overlayArea
        self.source = source
        self.canRead = canRead
        self.close = close
        if beforeAfter {
            let overlay = EpiczBeforeAfterView()
            self.overlay = overlay; grid = nil; view = overlay
        } else {
            let grid = CompareView()
            self.grid = grid; overlay = nil; view = grid
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        canvas.superview?.addSubview(view, positioned: .above, relativeTo: canvas)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: canvas.topAnchor), view.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: canvas.leadingAnchor), view.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
        ])
        if let overlay {
            let button = NSButton(title: L10n.t("beforeAfter.close", "关闭对比"), target: self, action: #selector(closeClicked))
            button.controlSize = .small
            controls.orientation = .vertical
            controls.alignment = .trailing
            controls.addArrangedSubview(button)
            controls.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(controls)
            NSLayoutConstraint.activate([controls.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -8),
                                         controls.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: 8)])
            overlay.onNavigate = { [weak self] in self?.onNavigate?($0) }
            overlay.onFirst = { [weak self] in self?.onBoundary?(true) }
            overlay.onLast = { [weak self] in self?.onBoundary?(false) }
            overlay.onViewportChange = { [weak self] in self?.resize() }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.view.window, window === (event.window ?? NSApp.keyWindow),
                      window.attachedSheet == nil, !self.view.isHidden else { return event }
                if ContextHelpPanel.dismissForKey(event, in: window) { return nil }
                if event.keyCode == 53, event.modifierFlags.intersection(KeyCombo.relevantMods).isEmpty {
                    self.close()
                    return nil
                }
                if Shortcuts.action(for: event) == .beforeAfter, self.onInput?(event) == true { return nil }
                return event
            }
        }
        canvas.superview?.layoutSubtreeIfNeeded()
    }

    @objc private func closeClicked() { close() }

    func setItems(_ items: [LibraryImageItem], sameAsset: Bool = false, active next: Int) {
        let previousStates = renditions.map { $0.image.currentImage != nil ? $0.image.viewState : nil }
        placing = true
        while renditions.count > items.count {
            let removed = renditions.removeLast()
            removed.clear()
            removed.button.removeFromSuperview()
        }
        grid?.setPaneCount(items.count)
        view.layoutSubtreeIfNeeded()
        for (i, state) in previousStates.prefix(items.count).enumerated() {
            if let state { renditions[i].image.applyViewState(state) }
        }
        for (i, item) in items.enumerated() {
            if renditions.indices.contains(i) {
                if renditions[i].item != item { grid?.panes[i].resetAdjustment() }
                renditions[i].replace(with: item)
                continue
            }
            let image: ZoomableImageView
            if let grid { image = grid.panes[i].imageView }
            else if let overlay { image = i == 0 ? overlay.beforeView : overlay.afterView }
            else { preconditionFailure() }
            let slot = LibraryComparisonRendition(item, version: sameAsset && i == 0 ? .original : .current,
                                                  image: image, source: source)
            renditions.append(slot)
            slot.canRead = canRead
            slot.onStale = onStale
            if let grid {
                let pane = grid.panes[i]
                let button = slot.button
                pane.addSubview(button)
                button.translatesAutoresizingMaskIntoConstraints = false
                let paneTop = button.topAnchor.constraint(equalTo: pane.topAnchor, constant: 8)
                paneTop.priority = .defaultHigh
                NSLayoutConstraint.activate([paneTop, button.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
                    button.topAnchor.constraint(greaterThanOrEqualTo: overlayArea.topAnchor, constant: 8)])
                slot.onActivate = { [weak self, weak pane] in
                    guard let self, let pane, let index = self.grid?.panes.firstIndex(of: pane) else { return }
                    self.activate(index)
                }
                image.onMouseDown = slot.onActivate
                image.onNavigate = { [weak self, weak slot] d in slot?.onActivate?(); self?.onNavigate?(d) }
                image.onViewChange = { [weak self, weak pane] state, animated in
                    guard let self, let pane, !self.placing else { return }
                    if self.synced {
                        self.grid?.synchronize(from: pane, state: state, animated: animated, shared: &self.shared,
                                               adjustOnly: NSEvent.modifierFlags.contains(.option))
                    }
                    if NSEvent.modifierFlags.contains(.option) { self.onLabelsChanged?() }
                    self.resize()
                }
                image.onFirst = { [weak self] in self?.onBoundary?(true) }
                image.onLast = { [weak self] in self?.onBoundary?(false) }
            } else {
                slot.title = i == 0 ? L10n.t("beforeAfter.before", "修图前") : L10n.t("beforeAfter.after", "修图后")
                controls.insertArrangedSubview(slot.button, at: i)
            }
            image.onEscape = close
            image.onToggleFilmstrip = { [weak self] in self?.onFilmstrip?() }
            image.onToggleInfo = { [weak self] in self?.onInfo?() }
            image.onToggleFullscreen = { [weak self] in self?.view.window?.toggleFullScreen(nil) }
            image.onKeyIntercept = { [weak self] in self?.onInput?($0) ?? true }
            slot.place = { [weak self, weak slot] pixels, size, draft in
                guard let self, let slot else { return }
                self.placing = true
                let image = slot.image
                if let overlay = self.overlay {
                    overlay.setRendition(pixels, in: image, logicalSize: size, draft: draft)
                } else {
                    let state = self.synced ? self.shared : (image.currentImage == nil ? slot.previousViewport : image.viewState)
                    image.set(image: pixels, logicalSize: size, resetToFit: state?.fit ?? true, isNew: false, draft: draft)
                    if let state, let pane = image.superview as? ComparePane {
                        image.applyViewState(self.synced ? pane.placed(state) : state)
                    }
                }
                self.placing = false
            }
        }
        placing = false
        activate(next)
    }

    func activate(_ i: Int) {
        guard renditions.indices.contains(i) else { return }
        if active != i, renditions.indices.contains(active) { renditions[active].deactivate() }
        active = i
        if let grid {
            for (j, pane) in grid.panes.enumerated() { pane.isActive = i == j }
            onActivate?(renditions[i].item)
        }
        focus()
        resize()
    }

    var zoomTarget: ZoomableImageView? {
        if let overlay {
            let before = overlay.beforeView
            let after = overlay.afterView
            if view.window?.firstResponder === after, after.currentImage != nil { return after }
            if before.currentImage != nil { return before }
            return after.currentImage != nil ? after : nil
        }
        guard renditions.indices.contains(active) else { return nil }
        let image = renditions[active].image
        return image.currentImage != nil ? image : nil
    }

    func focus() {
        if let overlay { overlay.focusImage() }
        else if renditions.indices.contains(active) { view.window?.makeFirstResponder(renditions[active].image) }
    }

    func resize() {
        guard !placing, !view.isHidden else { return }
        for (i, slot) in renditions.enumerated() { slot.resize(active: overlay != nil || i == active) }
    }

    func removeMissing(in snapshot: LibraryAssets) {
        guard let grid else { return }
        placing = true
        for i in renditions.indices.reversed() where snapshot.index(of: renditions[i].item.id) == nil {
            renditions.remove(at: i).clear()
            grid.removePane(at: i)
            if i < active { active -= 1 }
        }
        active = min(active, max(0, renditions.count - 1))
        placing = false
    }

    func toggleSync() {
        guard let grid else { return }
        synced.toggle()
        if synced { shared = grid.resumeSync(from: grid.panes[active]) }
    }

    func updateLabels(in snapshot: LibraryAssets, details: LibraryDetailsProviding, picks: LibraryPicksState) {
        guard let grid else { return }
        for (pane, slot) in zip(grid.panes, renditions) {
            guard let i = snapshot.index(of: slot.item.id) else { continue }
            slot.loadFilename(using: details) { [weak self] in self?.onLabelsChanged?() }
            let status = !synced ? L10n.t("ui.compareUnsynced", "未同步")
                : pane.isAdjusted ? L10n.t("ui.compareAdjusted", "单独调过") : nil
            let item = snapshot.item(at: i)
            let rating = LibraryRatingResolver.effective(local: picks.rating(of: item.id), native: item.nativeRating)
            pane.setInfo(position: i + 1, total: snapshot.count, name: slot.filename ?? "",
                         rating: rating ?? 0, marked: picks.isPicked(item.id), status: status)
        }
    }

    func showMessage(_ text: String, empty: Bool) {
        if empty, let overlay {
            for child in overlay.subviews where child !== controls && child !== overlay.beforeView { child.isHidden = true }
            overlay.beforeView.onEscape = close
            overlay.beforeView.onKeyIntercept = onInput
        }
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .white
        label.backgroundColor = .black.withAlphaComponent(0.8)
        label.drawsBackground = true
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -40)])
        if empty { focus() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak label] in label?.removeFromSuperview() } }
    }

    func stop() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        placing = true
        for slot in renditions { slot.clear() }
        renditions.removeAll()
        view.removeFromSuperview()
    }
}
