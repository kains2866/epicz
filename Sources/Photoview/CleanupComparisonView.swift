import AppKit
import CleanupCore

struct CleanupComparisonItem {
    let id: String
    let title: String
    let detail: String
    /// Top-left normalized coordinates in the first item's oriented image.
    let crop: CGRect?
    var sourceLongEdge: CGFloat = 0
    var kept = false
    var staged = false
    var suggested = false
    var suggestionReason: String?
}

/// The first item stays pinned. Browsing B never changes the review selection.
final class CleanupComparisonView: NSView {
    var onSelection: ((Set<String>) -> Void)?
    var onPresentationChange: (() -> Void)?
    var onAction: ((String, String) -> Void)?
    var keepImpact: ((String) -> Int)?
    var restriction: ((String, String) -> String)?
    var contextMenu: ((String) -> NSMenu?)?
    var previewKey: ((String) -> CleanupKey?)?
    var upcoming: (() -> [String])?
    var activeID: String? { photoID(side: active) }
    var showsPair: Bool { items.count > 1 && preview == nil }

    private typealias Loader = @MainActor (String, Int) async -> CGImage?
    private var loader: Loader?
    private let previews = CleanupPreviewBuffer()
    private var items: [CleanupComparisonItem] = []
    private var actions: [String: [String]] = [:]
    private var selected = Set<String>()
    private var candidate = 1
    private var selectionAnchor = 1
    private var preview: Int?
    private var active = 1
    private var focusObservation: NSKeyValueObservation?
    private var viewport: ZoomableImageView.ViewState?
    private var installing = false
    private let panels = [Panel(), Panel()]
    private let strip = CleanupComparisonStrip()
    private enum Mode: Int { case parallel, split, alternate }
    private enum Alignment { case pending, aligned, unaligned }
    private var preferredMode = Mode.split
    private var userChoseMode = false
    private var alignment = Alignment.unaligned
    private var aligned: Bool { alignment == .aligned }
    private var awaitingSplit: Bool {
        showsPair && preferredMode == .split && crop == nil && alignment == .pending
    }
    private var checkingAlignment: Task<Void, Never>?
    private let splitBackdrop = NSView()
    private let splitStatus = NSTextField(labelWithString: L10n.t("wb.loading", "正在加载…"))
    private let shared = EpiczBeforeAfterView(frame: .zero, showsOpacityBar: false)
    private let splitTitle = L10n.t("beforeAfter.split", "对比分割线")
    private lazy var modes = GalleryModeSwitch(target: self, action: #selector(changeComparisonMode(_:)), options: [
        ("rectangle.split.2x1", L10n.t("wb.compareTip", "两张照片并排，同步缩放")),
        ("rectangle.lefthalf.filled", splitTitle),
        ("arrow.left.arrow.right", cleanupToolTip(L10n.t("cleanup.compare.alternate", "闪切"), shortcut: "␣"))
    ])
    private let zoom = NSStackView()
    private let slider = GallerySlider()
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private var showingOverlay: Bool { !shared.isHidden }
    private var currentMode: Mode {
        guard showsPair, panels.allSatisfy({ $0.image.currentImage != nil && $0.retry.isHidden }) else { return .parallel }
        return preferredMode == .split && !aligned ? .parallel : preferredMode
    }
    private let overlay = CALayer()
    private let outline = CALayer()
    private let names = [L10n.t("cleanup.compare.reference", "参考图"), L10n.t("cleanup.compare.candidate", "对比图")]
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        strip.view.collectionView.onClick = { [weak self] index, flags in self?.choose(index, flags: flags) }
        strip.view.collectionView.onContextMenu = { [weak self] index in
            guard let self, self.items.indices.contains(index) else { return nil }
            return self.contextMenu?(self.items[index].id)
        }
        configureZoom()
        shared.isHidden = true
        shared.appearance = NSAppearance(named: .darkAqua)
        shared.onActivateSide = { [weak self] side in self?.activate(side) }
        shared.menuForSide = { [weak self] side in self?.panels[side].makeMenu?() }
        shared.onViewportChange = { [weak self] in
            guard let self, !self.installing, self.showingOverlay else { return }
            let state = self.shared.viewState
            self.viewport = state
            self.syncZoom()
            self.installing = true
            for panel in self.panels where panel.image.currentImage != nil {
                panel.image.applyViewState(state)
            }
            self.installing = false
        }
        addSubview(strip.view)
        addSubview(modes)
        addSubview(zoom)
        outline.borderColor = NSColor.white.cgColor
        outline.borderWidth = 2
        outline.shadowColor = NSColor.black.cgColor
        outline.shadowOpacity = 1
        outline.shadowOffset = .zero
        outline.shadowRadius = 2
        overlay.addSublayer(outline)
        for (side, panel) in panels.enumerated() {
            addSubview(panel)
            panel.check.tag = side
            panel.check.target = self
            panel.check.action = #selector(selectPhoto(_:))
            panel.retry.tag = side
            panel.retry.identifier = .init("cleanup.retryDetail.\(side)")
            panel.retry.target = self
            panel.retry.action = #selector(retryDetail(_:))
            panel.configureButtons(side: side, target: self, action: #selector(performAction(_:)))
            panel.makeMenu = { [weak self] in
                guard let self, let id = self.photoID(side: side) else { return nil }
                self.activate(side)
                return self.contextMenu?(id)
            }
            panel.image.dragsWindowWhenFit = false
            panel.image.viewStateUsesEffectiveFitScale = true
            panel.image.setAccessibilityElement(true)
            panel.image.setAccessibilityRole(.image)
            panel.image.onMouseDown = { [weak self] in self?.activate(side) }
            panel.image.onViewChange = { [weak self] state, animated in
                guard let self, !self.installing, !self.showingOverlay, !self.panels[side].isHidden,
                      self.panels[side].image.currentImage != nil else { return }
                self.viewport = state
                self.syncZoom()
                self.panels[1 - side].image.applyViewState(state, animated: animated)
            }
        }
        panels[0].image.onImageFrameChange = { [weak self] in self?.positionOutline() }
        splitBackdrop.wantsLayer = true
        splitBackdrop.layer?.backgroundColor = NSColor.black.cgColor
        splitBackdrop.isHidden = true
        splitStatus.alignment = .center
        splitStatus.textColor = .white
        splitStatus.lineBreakMode = .byTruncatingTail
        splitBackdrop.addSubview(splitStatus)
        addSubview(splitBackdrop)
        addSubview(shared)
        clear()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ items: [CleanupComparisonItem], selected: Set<String>, preferred: String? = nil, single: Bool = false,
              preferSplit: Bool = true,
              image: @escaping @MainActor (String, Int) async -> CGImage?) {
        guard !items.isEmpty else { clear(); return }
        resetPanels()
        if !userChoseMode { preferredMode = preferSplit ? .split : .parallel }
        var orderedItems = items
        // Keep the recommended photo in the left-hand A pane whenever a group
        // provides one. Preserve the incoming order for groups without a suggestion.
        if let suggested = orderedItems.firstIndex(where: \.suggested), suggested != 0 {
            orderedItems.swapAt(0, suggested)
        }
        self.items = orderedItems
        loader = image
        let target = preferred ?? (selected.count == 1 ? selected.first : nil)
        active = orderedItems.count == 1 || orderedItems[0].id == target ? 0 : 1
        let alternatives = orderedItems.indices.dropFirst()
        if let index = alternatives.first(where: { orderedItems[$0].id == target }) ?? alternatives.first(where: { selected.contains(orderedItems[$0].id) }) {
            candidate = index
        }
        selectionAnchor = selected.contains(orderedItems[0].id) ? 0 : candidate
        let candidateTip = cleanupToolTip(names[1], shortcut: items.count > 2 ? "↑ / ↓" : nil)
        if items.count > 2 {
            strip.view.toolTip = candidateTip
            strip.show(orderedItems, image: image)
        }
        let openSingle = single || items.count == 1
        alignment = !openSingle && crop == nil ? .pending : .unaligned
        display(openSingle ? active : nil, focus: false)
        preparePreviews()
        updateSelection(selected)
        if items.count > 2 { strip.view.scrollTo(index: candidate) }
    }

    func clear() {
        previews.clear()
        resetPanels()
    }

    func invalidatePreviews() {
        resetAlignment()
        previews.clear()
        for panel in panels {
            panel.task?.cancel()
            panel.retry.isHidden = true
            panel.needsLayout = true
        }
    }

    private func resetPanels() {
        resetAlignment()
        shared.splitPosition = 0.5
        loader = nil
        items.removeAll()
        actions.removeAll()
        selected.removeAll()
        strip.clear()
        candidate = 1
        viewport = nil
        preview = nil
        panels[0].image.setOverlayLayer(nil)
        for panel in panels {
            panel.reset()
            panel.pane.isActive = false
            panel.detail.stringValue = ""
            panel.actionSlots.removeAll()
            panel.showActions([])
        }
        subviews.forEach { $0.isHidden = true }
    }

    private func photo(side: Int) -> CleanupComparisonItem? {
        let index = side == 0 ? 0 : candidate
        guard panels.indices.contains(side), items.indices.contains(index) else { return nil }
        return items[index]
    }

    func photoID(side: Int) -> String? { photo(side: side)?.id }

    func updateActions(_ actions: [String: [String]], reserving reserved: Set<String> = [], pair: Bool = false) {
        self.actions = actions
        // Eligibility can change during a comparison. Keep the same slots on both cards
        // until a new group opens, even while all actions are temporarily unavailable.
        var slots = reserved.union(actions.values.joined())
        if pair || (items.count == 2 && panels[0].actionSlots.contains("keep") && !panels[0].actionSlots.contains("stage")) {
            slots.remove("stage")
        }
        for (side, panel) in panels.enumerated() {
            if !slots.isSubset(of: panel.actionSlots) {
                panel.actionSlots.formUnion(slots)
                panel.maxKeepCount = items.count - 1
                panel.needsLayout = true
                needsLayout = true
            }
            guard let item = photo(side: side) else { continue }
            showActions(for: item, in: panel)
        }
    }

    private func showActions(for item: CleanupComparisonItem, in panel: Panel) {
        let keys = actions[item.id] ?? []
        let count = keys.contains("keep") ? keepImpact?(item.id) ?? 1 : 0
        panel.showActions(keys, count: count, isPair: items.count == 2) { key in
            restriction?(key, item.id) ?? cleanupText("protected")
        }
    }

    /// A decision may change the preferred order. Keep the pinned and displayed photos in place.
    func refreshItems(_ items: [CleanupComparisonItem]) {
        guard items.count == self.items.count, !items.isEmpty else { return }
        if self.items.elementsEqual(items, by: { $0.id == $1.id }) {
            self.items = items
        } else {
            let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ordered = self.items.compactMap { byID[$0.id] }
            guard ordered.count == items.count else { return }
            self.items = ordered
        }
        for side in panels.indices { refreshPanel(side: side) }
        preparePreviews()
        updateCrop()
        if items.count > 2 { strip.refresh(self.items) }
    }

    func updateSelection(_ ids: Set<String>) {
        selected = ids
        for (side, index) in [0, candidate].enumerated() where items.indices.contains(index) {
            panels[side].check.state = ids.contains(items[index].id) ? .on : .off
        }
        strip.update(selected: ids, candidate: candidate, active: active)
    }

    func togglePreview() {
        guard items.count > 1 else { return }
        if currentMode == .alternate {
            activate(1 - active)
            onPresentationChange?()
            return
        }
        display(preview == nil ? active : nil)
    }

    @objc private func selectPhoto(_ sender: NSButton) {
        guard items.count > 2, let id = photoID(side: sender.tag) else { return }
        selectionAnchor = sender.tag == 0 ? 0 : candidate
        if sender.state == .on { selected.insert(id) } else { selected.remove(id) }
        activate(sender.tag)
        onSelection?(selected)
    }

    @objc private func performAction(_ sender: NSButton) {
        guard sender.isEnabled, let id = photoID(side: sender.tag), let key = panels[sender.tag].key(for: sender),
              actions[id]?.contains(key) == true else { return }
        activate(sender.tag)
        onAction?(key, id)
    }

    func moveCandidate(by delta: Int) {
        guard items.count > 2, delta != 0 else { return }
        let next = candidate + max(1 - candidate, min(items.count - 1 - candidate, delta))
        choose(next, flags: [])
        strip.view.scrollTo(index: next)
    }

    private func choose(_ index: Int, flags: NSEvent.ModifierFlags) {
        guard items.indices.contains(index) else { return }
        let side = index == 0 ? 0 : 1
        let changed = side == 1 && candidate != index
        if changed {
            candidate = index
            shared.splitPosition = 0.5
        }
        if preview != nil && preview != side {
            display(side)
        } else {
            if changed { refreshPanel(side: side) }
            activate(side)
        }
        if changed {
            preparePreviews()
            onPresentationChange?()
        }
        var ids = selected
        if flags.contains(.shift) {
            let range = min(selectionAnchor, index)...max(selectionAnchor, index)
            if !flags.contains(.command) { ids.removeAll() }
            ids.formUnion(items[range].map(\.id))
        } else {
            selectionAnchor = index
            if flags.contains(.command) { ids.formSymmetricDifference([items[index].id]) }
        }
        guard ids != selected else { return }
        updateSelection(ids)
        onSelection?(ids)
    }

    private func activate(_ side: Int, focus: Bool = true) {
        active = side
        for index in panels.indices { panels[index].pane.isActive = index == side }
        strip.update(selected: selected, candidate: candidate, active: side)
        if showingOverlay && preferredMode == .alternate { shared.visibleSide = active }
        updateActiveLabel()
        if focus && !panels[side].isHiddenOrHasHiddenAncestor && window?.attachedSheet == nil {
            window?.makeFirstResponder(showingOverlay ? shared.image(for: side) : panels[side].image)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Tab navigation must move the shortcut target without stealing focus from a button.
        focusObservation = window?.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let view = window.firstResponder as? NSView,
                      let side = self.panels.indices.first(where: { i in
                          let panel = self.panels[i]
                          return (!panel.isHiddenOrHasHiddenAncestor && view.isDescendant(of: panel)) ||
                              (self.showingOverlay && view === self.shared.image(for: i))
                      }),
                      side != self.active else { return }
                self.activate(side, focus: false)
            }
        }
    }

    func focusActiveImage() {
        guard let window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              activeID != nil, !panels[active].isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(showingOverlay ? shared.image(for: active) : panels[active].image)
    }

    @objc private func changeComparisonMode(_ sender: NSButton) {
        guard let mode = Mode(rawValue: sender.tag), mode != .split || aligned else { return }
        userChoseMode = true
        preferredMode = mode
        if preview != nil { display(nil) }
        else { updatePresentation(animated: true); focusActiveImage(); onPresentationChange?() }
    }

    private func configureZoom() {
        zoom.spacing = 3
        zoom.alignment = .centerY
        func button(_ tag: Int, _ symbol: String, _ title: String) {
            let (box, button) = ToolbarButton.iconButton(target: self, symbol: symbol, tip: title,
                action: #selector(changeZoom(_:)), size: .init(width: 24, height: 24), cornerRadius: 6, symbolSize: 13)
            button.tag = tag
            button.setAccessibilityLabel(title)
            zoom.addArrangedSubview(box)
        }
        button(0, "minus.magnifyingglass", ShortcutAction.zoomOut.title)
        slider.configureTrack()
        slider.minValue = 0
        slider.maxValue = 3
        slider.target = self
        slider.action = #selector(slide)
        slider.setAccessibilityLabel(L10n.t("menu.windowZoom", "缩放"))
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        zoom.addArrangedSubview(slider)
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomLabel.textColor = .secondaryLabelColor
        zoomLabel.widthAnchor.constraint(equalToConstant: 46).isActive = true
        zoomLabel.alignment = .center
        zoom.addArrangedSubview(zoomLabel)
        button(2, "plus.magnifyingglass", ShortcutAction.zoomIn.title)
        button(1, "arrow.down.right.and.arrow.up.left", L10n.t("menu.fit", "适应窗口"))
    }

    private func syncZoom() {
        let value = viewport.flatMap { $0.fit ? nil : $0.zoom } ?? 1
        slider.doubleValue = log2(max(1, value))
        zoomLabel.stringValue = "\(Int((value * 100).rounded()))%"
        slider.setAccessibilityValueDescription(zoomLabel.stringValue)
    }

    private var zoomTarget: ZoomableImageView {
        if showingOverlay { return shared.image(for: active) }
        let side = panels[active].image.currentImage == nil ? 1 - active : active
        return panels[side].image
    }

    @objc private func slide() {
        if slider.doubleValue == 0 { zoomTarget.fit() }
        else { zoomTarget.zoom(toFitMultiple: exp2(slider.doubleValue)) }
    }

    @objc private func changeZoom(_ sender: NSButton) {
        let image = zoomTarget
        switch sender.tag {
        case 0: image.zoomOut()
        case 1: image.fit()
        case 2: image.zoomIn()
        default: break
        }
    }

    private func resetAlignment(pending: Bool = false) {
        checkingAlignment?.cancel()
        checkingAlignment = nil
        alignment = pending && showsPair && crop == nil ? .pending : .unaligned
        hideSharedView()
    }

    private func hideSharedView() {
        guard showingOverlay else { return }
        shared.isHidden = true
        for side in panels.indices {
            shared.image(for: side).onSingleClick = nil
            shared.image(for: side).set(image: nil, resetToFit: true, isNew: false)
            panels[side].pane.isHidden = false
        }
        needsLayout = true
    }

    private func checkAlignment() {
        checkingAlignment?.cancel()
        checkingAlignment = nil
        guard showsPair, crop == nil, panels.allSatisfy({ $0.retry.isHidden }) else {
            alignment = .unaligned
            updatePresentation()
            return
        }
        guard let a = panels[0].image.currentImage, let b = panels[1].image.currentImage else {
            let canStillLoad = panels.allSatisfy { $0.task != nil || $0.image.currentImage != nil || $0.loadedID == nil }
            alignment = canStillLoad ? .pending : .unaligned
            updatePresentation()
            return
        }
        guard CleanupVisualVerification.canOverlaySizes(a, b) else {
            alignment = .unaligned
            updatePresentation()
            return
        }
        if max(a.width * a.height, b.width * b.height) <= 1_000_000 {
            alignment = CleanupVisualVerification.canOverlay(a, b) ? .aligned : .unaligned
            updatePresentation()
            return
        }
        // Keep an already-determined presentation (.aligned split view or .unaligned
        // parallel panes) visible while higher-resolution renditions re-verify alignment
        // asynchronously; only an undetermined pair (.pending) shows splitBackdrop.
        updatePresentation()
        checkingAlignment = Task { [weak self] in
            let result = await Self.matches(a, b)
            guard !Task.isCancelled, let self, self.panels[0].image.currentImage === a,
                  self.panels[1].image.currentImage === b else { return }
            self.alignment = result ? .aligned : .unaligned
            self.updatePresentation()
        }
    }

    private nonisolated static func matches(_ a: CGImage, _ b: CGImage) async -> Bool {
        !Task.isCancelled && CleanupVisualVerification.canOverlay(a, b)
    }

    private var headerHeight: CGFloat {
        let separateStrip = bounds.width < 540 && items.count > 2
        return items.count < 3 ? 36 : separateStrip ? 92 : 60
    }

    private func overlayFrame(top: CGFloat) -> CGRect {
        let height = panels.map { $0.pane.frame.height }.min() ?? 0
        return CGRect(x: 0, y: top, width: bounds.width, height: height)
    }

    private func updateActiveLabel() {
        for (i, panel) in panels.enumerated() {
            let color: NSColor = showingOverlay && active == i ? .controlAccentColor : .labelColor
            panel.filename.textColor = color
            panel.check.contentTintColor = color
        }
    }

    private func updatePresentation(animated: Bool = false) {
        let mode = currentMode
        let ready = panels.allSatisfy { $0.image.currentImage != nil && $0.retry.isHidden }
        let awaiting = awaitingSplit
        modes.setEnabled(aligned, at: 1, tip: aligned ? splitTitle : L10n.t("cleanup.compare.unaligned", "无法确认两张照片对齐，请使用并排或闪切"))
        modes.setEnabled(ready, at: 2, tip: cleanupToolTip(L10n.t("cleanup.compare.alternate", "闪切"), shortcut: "␣"))
        modes.select(index: preview == nil ? (awaiting ? Mode.split.rawValue : mode.rawValue) : -1, animated: animated)
        let focused = window?.firstResponder as? ZoomableImageView
        let restore = focused.map { $0.isDescendant(of: self) } ?? false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if mode != .parallel, let a = panels[0].image.currentImage, let b = panels[1].image.currentImage {
            let wasShowing = showingOverlay
            splitBackdrop.isHidden = true
            let frame = overlayFrame(top: headerHeight)
            if !frame.isEmpty, shared.frame != frame { shared.frame = frame }
            shared.visibleSide = mode == .alternate ? active : nil
            for side in panels.indices {
                panels[side].pane.isHidden = true
                panels[side].status.isHidden = true
                shared.image(for: side).onSingleClick = { [weak self] in
                    guard let self, self.currentMode == .alternate, self.active == side else { return }
                    self.togglePreview()
                }
                shared.image(for: side).setAccessibilityLabel(panels[side].image.accessibilityLabel())
            }
            if shared.beforeView.currentImage !== a || shared.afterView.currentImage !== b {
                installing = true
                // Match the viewer's fit-scale cap even when one rendition is a small export.
                let larger = a.width >= b.width ? a : b
                let commonSize = a.width * b.height == b.width * a.height
                    ? CGSize(width: larger.width, height: larger.height) : nil
                shared.setImages(before: a, after: b, beforeLogicalSize: commonSize, afterLogicalSize: commonSize,
                                 resetToFit: !wasShowing,
                                 initialViewState: viewport ?? (wasShowing ? shared.viewState : nil))
                installing = false
            }
            shared.isHidden = false
            if !frame.isEmpty { shared.layoutSubtreeIfNeeded() }
        } else if awaiting {
            hideSharedView()
            let frame = overlayFrame(top: headerHeight)
            if !frame.isEmpty {
                splitBackdrop.frame = frame
                splitStatus.frame = CGRect(x: 8, y: floor((frame.height - 20) / 2),
                                           width: max(0, frame.width - 16), height: 20)
            }
            splitBackdrop.isHidden = false
            splitStatus.isHidden = !panels.contains { $0.image.currentImage == nil }
            for side in panels.indices {
                panels[side].pane.isHidden = true
                panels[side].status.isHidden = true
            }
        } else {
            splitBackdrop.isHidden = true
            hideSharedView()
            for side in panels.indices {
                panels[side].pane.isHidden = false
                panels[side].status.isHidden = panels[side].image.currentImage != nil
            }
        }
        CATransaction.commit()
        updateActiveLabel()
        syncZoom()
        needsLayout = true
        if restore { focusActiveImage() }
    }

    private func display(_ side: Int?, focus: Bool = true) {
        preview = side
        modes.isHidden = items.count < 2
        strip.view.isHidden = items.count < 3
        zoom.isHidden = false
        for (index, panel) in panels.enumerated() { panel.isHidden = side != nil && side != index }
        activate(side ?? active, focus: focus)
        needsLayout = true
        layoutSubtreeIfNeeded()
        for index in panels.indices { refreshPanel(side: index) }
        updatePresentation()
        if focus { onPresentationChange?() }
    }

    private func refreshPanel(side: Int) {
        let panel = panels[side]
        guard let id = photoID(side: side) else { return }
        // The key may be nil. Distinguish an unopened side from an unversioned photo.
        if !panel.isHidden && (panel.loadedID != id || panel.loadedKey != previewKey?(id) || panel.task?.isCancelled == true) {
            load(side: side)
        } else {
            configure(side: side)
        }
    }

    private func configure(side: Int) {
        let item = items[side == 0 ? 0 : candidate]
        let panel = panels[side]
        let title = "\(L10n.t("cleanup.compare.select", "选择照片")) \(side == 0 ? "A" : "B") · \(item.title)"
        panel.check.isHidden = items.count <= 2
        panel.filename.isHidden = !panel.check.isHidden
        panel.filename.stringValue = items.count > 1 ? "\(side == 0 ? "A" : "B")   \(item.title)" : item.title
        panel.filename.toolTip = item.title
        panel.check.title = title
        panel.check.state = selected.contains(item.id) ? .on : .off
        panel.check.toolTip = title
        panel.check.setAccessibilityLabel(title)
        panel.badges.configure(item)
        panel.detail.stringValue = item.detail
        panel.detail.toolTip = item.detail
        showActions(for: item, in: panel)
        panel.needsLayout = true
    }

    private func preparePreviews() {
        guard let loader, let previewKey else { return }
        let visible = Set(panels.indices.compactMap { photoID(side: $0).flatMap(previewKey) })
        let candidates = items.dropFirst(candidate + 1).prefix(2).map(\.id)
        let next = (candidates + (upcoming?() ?? [])).compactMap(previewKey)
        previews.prepare(next, visible: visible) { key, pixels in
            guard previewKey(key.id) == key else { return nil }
            let result = await loader(key.id, pixels)
            return previewKey(key.id) == key ? result : nil
        }
    }

    private func install(_ image: CGImage, side: Int, preview: Bool) {
        let target = panels[side]
        target.status.isHidden = true
        target.retry.isHidden = true
        let sourceEdge = photo(side: side)?.sourceLongEdge ?? 0
        let fullSize = sourceEdge > 0 && CGFloat(max(image.width, image.height)) >= sourceEdge
        installing = true
        target.image.set(image: image, resetToFit: true, isNew: target.image.currentImage == nil,
                         draft: preview && !fullSize, initialViewState: viewport, manualFadeDuration: 0)
        installing = false
        positionOutline()
        checkAlignment()
    }

    @objc private func retryDetail(_ sender: NSButton) {
        let side = sender.tag
        guard panels.indices.contains(side), !sender.isHiddenOrHasHiddenAncestor, let id = photoID(side: side),
              panels[side].loadedKey == previewKey?(id), panels[side].task == nil else { return }
        sender.isHidden = true
        panels[side].needsLayout = true
        load(side: side, retry: true)
    }

    private func load(side: Int, retry: Bool = false) {
        guard let loader, let id = photoID(side: side) else { return }
        let panel = panels[side]
        let key = previewKey?(id)
        if !retry {
            resetAlignment(pending: true)
            panel.reset()
            updatePresentation()
            configure(side: side)
            updateCrop()
            panel.loadedID = id
            panel.loadedKey = key
            if let ready = key.flatMap(previews.cached) {
                install(ready, side: side, preview: true)
                if !panel.image.isShowingDraft { return }
            } else {
                panel.status.stringValue = L10n.t("wb.loading", "正在加载…")
                panel.status.isHidden = awaitingSplit
            }
        }
        let pending = retry ? nil : key.flatMap(previews.pending)
        let pixels = min(6144, max(2048, Int(max(bounds.width, bounds.height) * (window?.backingScaleFactor ?? 2) * 2)))
        let request = UUID()
        panel.request = request
        panel.task = Task(priority: .userInitiated) { [weak self] in
            defer {
                if !Task.isCancelled, self?.panels[side].request == request { self?.panels[side].task = nil }
            }
            @MainActor func current() -> Bool {
                guard !Task.isCancelled, let self, self.panels[side].request == request else { return false }
                return self.photoID(side: side) == id && self.previewKey?(id) == key
            }
            guard current() else { return }
            if let pending {
                let draft = await pending.value
                guard current(), let self else { return }
                if let draft {
                    self.install(draft, side: side, preview: true)
                    if !self.panels[side].image.isShowingDraft { return }
                }
            }
            guard current() else { return }
            let result = await loader(id, pixels)
            guard current(), let self else { return }
            let hadPreview = self.panels[side].image.currentImage != nil
            guard let result else {
                if hadPreview {
                    self.panels[side].retry.isHidden = false
                    self.panels[side].needsLayout = true
                    self.resetAlignment()
                    self.updatePresentation()
                } else {
                    self.panels[side].status.stringValue = L10n.t("cleanup.compare.unavailable", "图片不可用")
                    self.resetAlignment()
                    self.updatePresentation()
                }
                return
            }
            self.install(result, side: side, preview: false)
            if !hadPreview, let key { await self.previews.store(result, for: key) }
        }
    }

    private var crop: CGRect? {
        guard items.indices.contains(candidate), let rect = items[candidate].crop,
              rect.origin.x.isFinite, rect.origin.y.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else { return nil }
        let clipped = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return clipped.isEmpty ? nil : clipped
    }

    private func updateCrop() {
        panels[0].image.setOverlayLayer(crop == nil ? nil : overlay)
        positionOutline()
        for (side, index) in [0, candidate].enumerated() where items.indices.contains(index) {
            let hint = side == 0 && crop != nil ? L10n.t("cleanup.compare.crop", "参考图上的裁切区域") : ""
            panels[side].image.setAccessibilityLabel([names[side], items[index].title, hint].filter { !$0.isEmpty }.joined(separator: ", "))
        }
    }

    private func positionOutline() {
        guard let crop else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.frame = crop.applying(CGAffineTransform(scaleX: overlay.bounds.width, y: overlay.bounds.height))
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard !items.isEmpty else { return }
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let width = bounds.width
        let separateStrip = width < 540 && items.count > 2
        let top: CGFloat = items.count < 3 ? 36 : separateStrip ? 92 : 60
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = CGRect(x: rtl ? width - x - w : x, y: y, width: max(0, w), height: max(0, h))
        }
        let y: CGFloat = items.count < 3 || separateStrip ? 4 : 16
        let zoomWidth = min(290, max(194, width * 0.36))
        let switchWidth = modes.intrinsicContentSize.width
        let centerModes = items.count == 2 && width >= zoomWidth * 2 + switchWidth + 16
        place(modes, centerModes ? floor((width - switchWidth) / 2) : 0, y, switchWidth, 24)
        place(zoom, width - zoomWidth, y, zoomWidth, 24)
        if items.count > 2 {
            let oldWidth = strip.view.bounds.width
            place(strip.view, separateStrip ? 0 : switchWidth + 8, separateStrip ? 32 : 0,
                  width - (separateStrip ? 0 : switchWidth + zoomWidth + 16), 56)
            if oldWidth != strip.view.bounds.width { strip.view.scrollTo(index: candidate) }
        }
        let half = floor((width - 8) / 2)
        // NSTextField reserves two points at each edge inside the label frame.
        let detailWidth = (items.count > 1 ? half : width) - 8 - 4
        let font = panels[0].detail.font ?? NSFont.systemFont(ofSize: 12)
        let singleLine = items.count <= 2 && items.allSatisfy {
            !$0.detail.contains(where: \.isNewline) && ceil(($0.detail as NSString).size(withAttributes: [.font: font]).width) <= detailWidth
        }
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font)) + 1
        let detailHeight = lineHeight * (singleLine || bounds.height - top < 196 ? 1 : 2)
        installing = true
        defer { installing = false }
        for (index, panel) in panels.enumerated() where !panel.isHidden {
            if panel.detailHeight != detailHeight { panel.detailHeight = detailHeight; panel.needsLayout = true }
            place(panel, preview == nil && index == 1 ? half + 8 : 0, top, preview == nil ? half : width, bounds.height - top)
            panel.layoutSubtreeIfNeeded()
            if let viewport { panel.image.applyViewState(viewport) }
        }
        if showingOverlay {
            shared.frame = overlayFrame(top: top)
            shared.layoutSubtreeIfNeeded()
            splitBackdrop.frame = .zero
        } else if !splitBackdrop.isHidden {
            let frame = overlayFrame(top: top)
            splitBackdrop.frame = frame
            splitStatus.frame = CGRect(x: 8, y: floor((frame.height - 20) / 2),
                                       width: max(0, frame.width - 16), height: 20)
        } else {
            splitBackdrop.frame = .zero
        }
    }

    private final class Panel: NSView {
        // AppKit resolves the footer's required insets before the first manual layout.
        let pane = ComparePane(frame: CGRect(x: 0, y: 0, width: 160, height: 120))
        var image: ZoomableImageView { pane.imageView }
        let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let filename = NSTextField(labelWithString: "")
        let badges = CleanupComparisonBadges()
        let status = NSTextField(labelWithString: "")
        let retry = NSButton(title: L10n.t("cleanup.compare.detailRetry", "仅预览，高清载入失败 · 重试"), target: nil, action: nil)
        let detail = NSTextField(wrappingLabelWithString: "")
        private var buttons: [(key: String, button: NSButton)] = []
        private var keepCount = -1
        var actionSlots = Set<String>()
        var maxKeepCount = 0
        var detailHeight: CGFloat = 0
        var makeMenu: (() -> NSMenu?)?
        var task: Task<Void, Never>?
        var request: UUID?
        var loadedID: String?
        var loadedKey: CleanupKey?
        override var isFlipped: Bool { true }
        override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }

        override init(frame: NSRect) {
            super.init(frame: frame)
            pane.appearance = NSAppearance(named: .darkAqua)
            pane.showsInfo = false
            Theme.paint(pane, border: .controlAccentColor)
            check.cell?.lineBreakMode = .byTruncatingMiddle
            filename.lineBreakMode = .byTruncatingMiddle
            filename.font = .systemFont(ofSize: 13, weight: .medium)
            status.alignment = .center
            status.textColor = .white
            status.lineBreakMode = .byTruncatingTail
            retry.bezelStyle = .regularSquare
            retry.controlSize = .small
            retry.cell?.wraps = true
            retry.toolTip = retry.title
            retry.setAccessibilityLabel(retry.title)
            detail.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            detail.textColor = .secondaryLabelColor
            detail.maximumNumberOfLines = 2
            detail.lineBreakMode = .byTruncatingTail
            addSubview(pane)
            addSubview(check)
            addSubview(filename)
            addSubview(badges)
            addSubview(status)
            addSubview(retry)
            addSubview(detail)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { task?.cancel() }

        func configureButtons(side: Int, target: AnyObject, action: Selector) {
            for (key, symbol) in [("keep", "checkmark"), ("stage", "trash"), ("unstage", "arrow.uturn.backward")] {
                let title = key == "keep" ? cleanupText("keepOnly") : cleanupText(key)
                let button = CleanupActionButton()
                button.title = title
                button.target = target
                button.action = action
                button.identifier = .init("cleanup.\(key).\(side)")
                button.tag = side
                button.bezelStyle = .rounded
                button.cell?.usesSingleLineMode = true
                button.cell?.lineBreakMode = .byClipping
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                button.imagePosition = .imageLeading
                button.isBordered = false
                button.imageHugsTitle = true
                addSubview(button)
                buttons.append((key, button))
            }
        }

        func key(for sender: NSButton) -> String? { buttons.first { $0.button === sender }?.key }

        func showActions(_ keys: [String], count: Int = 0, isPair: Bool = false,
                         restriction: (String) -> String = { _ in "" }) {
            for (key, button) in buttons {
                let visible = actionSlots.contains(key)
                let enabled = keys.contains(key) && (key != "keep" || count > 0)
                if button.isEnabled != enabled || button.isHidden == visible {
                    button.isEnabled = enabled
                    button.isHidden = !visible
                    needsLayout = true
                }
                guard visible else {
                    if key == "keep" { keepCount = -1 }
                    continue
                }
                if key == "keep", count != keepCount {
                    keepCount = count
                    button.title = isPair ? cleanupPairChoice(side: button.tag, compact: false) : cleanupKeepTitle(count)
                    needsLayout = true
                }
                let title = key != "keep" ? button.title : isPair ? cleanupPairChoice(side: button.tag, compact: false)
                    : cleanupKeepTitle(count, compact: false)
                let help = enabled ? nil : restriction(key)
                let shortcut = ["keep": String(button.tag + 1), "stage": "⌫", "unstage": "⌫"][key]
                button.toolTip = help.map { title + "\n" + $0 } ?? cleanupToolTip(title, shortcut: shortcut)
                button.setAccessibilityHelp(help)
                button.setAccessibilityLabel("\(title) · \(button.tag == 0 ? "A" : "B")")
            }
        }

        func reset() {
            task?.cancel()
            task = nil
            request = nil
            retry.isHidden = true
            loadedID = nil
            loadedKey = nil
            image.set(image: nil, resetToFit: true, isNew: false)
        }

        override func layout() {
            super.layout()
            let width = max(0, bounds.width - 8)
            let slots = buttons.filter { actionSlots.contains($0.key) }
            let retrySpace: CGFloat = retry.isHidden ? 0 : 48
            let footer = 28 + detailHeight + (slots.isEmpty ? 0 : 34) + retrySpace
            pane.frame = CGRect(x: 0, y: 0, width: max(64, bounds.width), height: max(0, bounds.height - footer))
            status.frame = CGRect(x: 4, y: pane.frame.midY - 10, width: width, height: 20)
            let retryWidth = min(width, ceil(retry.intrinsicContentSize.width) + 12)
            let retryHeight: CGFloat = retryWidth < retry.intrinsicContentSize.width ? 44 : 28
            retry.frame = CGRect(x: floor((bounds.width - retryWidth) / 2), y: pane.frame.maxY + (retrySpace - retryHeight) / 2,
                                 width: retryWidth, height: retryHeight)
            let rtl = userInterfaceLayoutDirection == .rightToLeft
            check.controlSize = width < 360 ? .small : .regular
            // Badge text may collapse to icons, but must not move the filename or checkbox.
            let title = check.isHidden ? filename.intrinsicContentSize.width : check.intrinsicContentSize.width
            let reserved = min(floor(width * 0.45), max(CleanupComparisonBadges.maximumIconWidth + 6, width - ceil(title)))
            let badgeWidth = badges.width(fitting: reserved - 6)
            let y = pane.frame.maxY + retrySpace
            badges.frame = CGRect(x: rtl ? 4 : width + 4 - badgeWidth, y: y + 6, width: badgeWidth, height: 18)
            check.frame = CGRect(x: rtl ? 4 + reserved : 4, y: y + 3, width: max(0, width - reserved), height: 22)
            filename.frame = CGRect(x: check.frame.minX, y: y + 6, width: check.frame.width, height: 18)
            detail.frame = CGRect(x: 4, y: y + 28, width: width, height: detailHeight)
            guard !slots.isEmpty else { return }

            // Prefer full titles. Collapse secondary controls to their symbols first in compact windows.
            let gap: CGFloat = 8
            let available = width - CGFloat(slots.count - 1) * gap
            var compact = width < 360
            for (_, button) in slots {
                button.controlSize = width < 360 ? .small : .regular
                button.imagePosition = .imageLeading
            }
            // Leave enough room for the title even with a leading symbol.
            func sizes() -> [CGFloat] {
                slots.map { key, button in
                    if key == "keep", maxKeepCount == 1 { button.title = cleanupPairChoice(side: button.tag, compact: compact) }
                    let inset: CGFloat = button.imagePosition == .imageOnly ? 0 : 14
                    var size = button.intrinsicContentSize.width
                    if key == "keep", maxKeepCount >= 2 {
                        // Size for both the one-photo and counted labels across eligibility changes.
                        button.title = cleanupKeepTitle(1)
                        size = button.intrinsicContentSize.width
                        button.title = cleanupKeepTitle(maxKeepCount, compact: compact)
                        size = max(size, button.intrinsicContentSize.width)
                        button.title = cleanupKeepTitle(keepCount, compact: compact)
                    }
                    return max(32, ceil(size) + inset)
                }
            }
            var widths = sizes()
            if widths.reduce(0, +) > available {
                for (_, button) in slots where button.imagePosition == .imageLeading { button.imagePosition = .noImage }
                widths = sizes()
            }
            for (key, button) in slots.reversed() where key != "keep" && widths.reduce(0, +) > available && button.imagePosition != .imageOnly && button.image != nil {
                button.imagePosition = .imageOnly
                widths = sizes()
            }
            if widths.reduce(0, +) > available, maxKeepCount >= 1, !compact {
                compact = true
                widths = sizes()
            }
            let remaining = bounds.width - widths.reduce(0, +) - gap * CGFloat(slots.count - 1)
            var x = floor(remaining / 2)
            if maxKeepCount == 1, slots.count == 1, slots.first?.key == "keep", superview?.bounds.width != bounds.width {
                x = check.tag == 0 ? remaining - 4 : 4
            }
            for (index, entry) in slots.enumerated() {
                let w = widths[index]
                let h = ceil(entry.button.intrinsicContentSize.height)
                entry.button.frame = CGRect(x: rtl ? bounds.width - x - w : x, y: floor(bounds.height - 15 - h / 2), width: w, height: h)
                x += w + gap
            }
        }
    }
}
