import AppKit
import CleanupCore

struct CleanupComparisonItem {
    let id: String
    let title: String
    let detail: String
    /// Top-left normalized coordinates in the first item's oriented image.
    let crop: CGRect?
    var sourceLongEdge: CGFloat = 0
    var locked = false
    var kept = false
    var staged = false
    var suggested = false
    var suggestionReason: String?
}

/// The first item stays pinned. Browsing B never changes the review selection.
final class CleanupComparisonView: NSView {
    var onSelection: ((Set<String>) -> Void)?
    var onAction: ((String, String) -> Void)?
    var showKept: ((String, NSView) -> Void)?
    var keepImpact: ((String) -> Int)?
    var restriction: ((String, String) -> String)?
    var contextMenu: ((String) -> NSMenu?)?
    var previewKey: ((String) -> CleanupKey?)?
    var upcoming: (() -> [String])?
    var activeID: String? { photoID(side: active) }

    private typealias Loader = @MainActor (String, Int) async -> CGImage?
    private var loader: Loader?
    private let previews = CleanupPreviewBuffer()
    private var items: [CleanupComparisonItem] = []
    private var actions: [String: [String]] = [:]
    private var allowKeptSources = false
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
    private let modes = NSSegmentedControl(labels: ["A", "A | B", "B"], trackingMode: .selectOne, target: nil, action: nil)
    private let zoom = NSSegmentedControl(labels: ["−", "⊡", "+"], trackingMode: .momentary, target: nil, action: nil)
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
        modes.target = self
        modes.action = #selector(changeComparisonMode)
        zoom.target = self
        zoom.action = #selector(changeZoom)
        let compare = L10n.t("wb.compareTip", "两张照片并排，同步缩放")
        let modeNames = [names[0], compare, names[1]]
        let zoomNames = [L10n.t("menu.zoomOut", "缩小"), L10n.t("menu.fit", "适应窗口"), L10n.t("menu.zoomIn", "放大")]
        modes.setAccessibilityLabel(compare)
        for index in 0..<3 {
            modes.setToolTip(modeNames[index], forSegment: index)
            zoom.setToolTip(zoomNames[index], forSegment: index)
            zoom.setImage(NSImage(systemSymbolName: ["minus", "arrow.down.right.and.arrow.up.left", "plus"][index],
                                  accessibilityDescription: zoomNames[index]), forSegment: index)
            zoom.setLabel("", forSegment: index)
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
            panel.image.setAccessibilityElement(true)
            panel.image.setAccessibilityRole(.image)
            panel.image.onMouseDown = { [weak self] in self?.activate(side) }
            panel.image.onViewChange = { [weak self] state, animated in
                guard let self, !self.installing, !self.panels[side].isHidden,
                      self.panels[side].image.currentImage != nil else { return }
                self.viewport = state
                self.panels[1 - side].image.applyViewState(state, animated: animated)
            }
        }
        panels[0].image.onImageFrameChange = { [weak self] in self?.positionOutline() }
        clear()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ items: [CleanupComparisonItem], selected: Set<String>, preferred: String? = nil, single: Bool = false,
              image: @escaping @MainActor (String, Int) async -> CGImage?) {
        guard !items.isEmpty else { clear(); return }
        resetPanels()
        self.items = items
        loader = image
        let target = preferred ?? (selected.count == 1 ? selected.first : nil)
        active = items.count == 1 || items[0].id == target ? 0 : 1
        let alternatives = items.indices.dropFirst()
        if let index = alternatives.first(where: { items[$0].id == target }) ?? alternatives.first(where: { selected.contains(items[$0].id) }) {
            candidate = index
        }
        selectionAnchor = selected.contains(items[0].id) ? 0 : candidate
        let candidateTip = cleanupToolTip(names[1], shortcut: items.count > 2 ? "↑ / ↓" : nil)
        modes.setToolTip(candidateTip, forSegment: 2)
        if items.count > 2 {
            strip.view.toolTip = candidateTip
            strip.show(items, image: image)
        }
        display(single || items.count == 1 ? active : nil, focus: false)
        preparePreviews()
        updateSelection(selected)
        if items.count > 2 { strip.view.scrollTo(index: candidate) }
    }

    func clear() {
        previews.clear()
        resetPanels()
    }

    func invalidatePreviews() {
        previews.clear()
        for panel in panels {
            panel.task?.cancel()
            panel.retry.isHidden = true
        }
    }

    private func resetPanels() {
        loader = nil
        items.removeAll()
        actions.removeAll()
        allowKeptSources = false
        selected.removeAll()
        strip.clear()
        candidate = 1
        viewport = nil
        preview = nil
        panels[0].image.setOverlayLayer(nil)
        for panel in panels {
            panel.reset()
            panel.badges.onPress = nil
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

    func updateActions(_ actions: [String: [String]], reserving reserved: Set<String> = [], pair: Bool = false,
                       allowKeptSources: Bool = false) {
        self.actions = actions
        let sourcesChanged = self.allowKeptSources != allowKeptSources
        self.allowKeptSources = allowKeptSources
        // Eligibility can change during a comparison. Keep the same slots on both cards
        // until a new group opens, even while all actions are temporarily unavailable.
        var slots = reserved.union(actions.values.joined())
        if slots.remove("unlock") != nil { slots.insert("lock") }
        if items.count > 1 && slots.contains("lock") { slots.formUnion(["keep", "stage"]) }
        if slots.contains("seen") && slots.contains("lock") { slots.insert("stage") }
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
            if sourcesChanged && item.kept { configureBadges(for: item, in: panel) }
            showActions(for: item, in: panel)
        }
    }

    private func showActions(for item: CleanupComparisonItem, in panel: Panel) {
        let keys = actions[item.id] ?? []
        let count = keys.contains("keep") ? keepImpact?(item.id) ?? 1 : 0
        panel.showActions(keys, count: count, isPair: items.count == 2, locked: item.locked) { key in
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
        if changed { candidate = index }
        if preview != nil && preview != side {
            display(side)
        } else {
            if changed { refreshPanel(side: side) }
            activate(side)
        }
        if changed { preparePreviews() }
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
        if focus && !panels[side].isHiddenOrHasHiddenAncestor && window?.attachedSheet == nil {
            window?.makeFirstResponder(panels[side].image)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Tab navigation must move the shortcut target without stealing focus from a button.
        focusObservation = window?.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let view = window.firstResponder as? NSView,
                      let side = self.panels.firstIndex(where: { !$0.isHiddenOrHasHiddenAncestor && view.isDescendant(of: $0) }),
                      side != self.active else { return }
                self.activate(side, focus: false)
            }
        }
    }

    func focusActiveImage() {
        guard let window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              activeID != nil, !panels[active].isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(panels[active].image)
    }

    @objc private func changeComparisonMode() {
        display(modes.selectedSegment == 1 ? nil : modes.selectedSegment / 2)
    }

    @objc private func changeZoom() {
        let side = panels[active].image.currentImage == nil ? 1 - active : active
        let image = panels[side].image
        switch zoom.selectedSegment {
        case 0: image.zoomOut()
        case 1: image.fit()
        case 2: image.zoomIn()
        default: break
        }
    }

    private func display(_ side: Int?, focus: Bool = true) {
        preview = side
        modes.selectedSegment = side.map { $0 * 2 } ?? 1
        modes.isHidden = items.count < 2
        strip.view.isHidden = items.count < 3
        zoom.isHidden = false
        for (index, panel) in panels.enumerated() { panel.isHidden = side != nil && side != index }
        activate(side ?? active, focus: focus)
        needsLayout = true
        layoutSubtreeIfNeeded()
        for index in panels.indices { refreshPanel(side: index) }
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
        panel.filename.stringValue = item.title
        panel.filename.toolTip = item.title
        panel.check.title = title
        panel.check.state = selected.contains(item.id) ? .on : .off
        panel.check.toolTip = title
        panel.check.setAccessibilityLabel(title)
        configureBadges(for: item, in: panel)
        panel.detail.stringValue = item.detail
        panel.detail.toolTip = item.detail
        showActions(for: item, in: panel)
        panel.needsLayout = true
    }

    private func configureBadges(for item: CleanupComparisonItem, in panel: Panel) {
        panel.badges.onPress = item.kept && allowKeptSources ? { [weak self] badge in self?.showKept?(item.id, badge) } : nil
        panel.badges.configure(item)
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
                         draft: preview && !fullSize, initialViewState: viewport)
        installing = false
        positionOutline()
    }

    @objc private func retryDetail(_ sender: NSButton) {
        let side = sender.tag
        guard panels.indices.contains(side), !sender.isHiddenOrHasHiddenAncestor, let id = photoID(side: side),
              panels[side].loadedKey == previewKey?(id), panels[side].task == nil else { return }
        sender.isHidden = true
        load(side: side, retry: true)
    }

    private func load(side: Int, retry: Bool = false) {
        guard let loader, let id = photoID(side: side) else { return }
        let panel = panels[side]
        let key = previewKey?(id)
        if !retry {
            panel.reset()
            configure(side: side)
            updateCrop()
            panel.loadedID = id
            panel.loadedKey = key
            if let ready = key.flatMap(previews.cached) {
                install(ready, side: side, preview: true)
                if !panel.image.isShowingDraft { return }
            } else {
                panel.status.stringValue = L10n.t("wb.loading", "正在加载…")
                panel.status.isHidden = false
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
                if hadPreview { self.panels[side].retry.isHidden = false }
                else { self.panels[side].status.stringValue = L10n.t("cleanup.compare.unavailable", "图片不可用") }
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
        let separateStrip = width < 496 && items.count > 2
        let top: CGFloat = items.count < 3 ? 36 : separateStrip ? 92 : 60
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = CGRect(x: rtl ? width - x - w : x, y: y, width: max(0, w), height: max(0, h))
        }
        let y: CGFloat = items.count < 3 || separateStrip ? 2 : 14
        place(modes, 4, y, 128, 28)
        place(zoom, width - 124, y, 120, 28)
        if items.count > 2 {
            let oldWidth = strip.view.bounds.width
            place(strip.view, separateStrip ? 0 : 140, separateStrip ? 32 : 0, width - (separateStrip ? 0 : 272), 56)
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
            retry.appearance = NSAppearance(named: .darkAqua)
            retry.controlSize = .small
            retry.cell?.wraps = true
            retry.toolTip = retry.title
            retry.setAccessibilityLabel(retry.title)
            detail.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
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
            for (key, symbol) in [("keep", "checkmark"), ("stage", "trash"), ("unstage", "arrow.uturn.backward"),
                                  ("seen", "eye"), ("lock", "lock"), ("unlock", "lock.open")] {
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
                if key == "keep" { button.fill = .controlAccentColor }
                addSubview(button)
                buttons.append((key, button))
            }
        }

        func key(for sender: NSButton) -> String? { buttons.first { $0.button === sender }?.key }

        func showActions(_ keys: [String], count: Int = 0, isPair: Bool = false, locked: Bool = false,
                         restriction: (String) -> String = { _ in "" }) {
            let lockKey = keys.contains("unlock") || (keys.isEmpty && locked) ? "unlock" : "lock"
            for (key, button) in buttons {
                let isLock = key == "lock" || key == "unlock"
                let visible = isLock ? actionSlots.contains("lock") && key == lockKey : actionSlots.contains(key)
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
                let shortcut = ["keep": String(button.tag + 1), "stage": "⌫", "unstage": "⌫", "lock": "L", "unlock": "L"][key]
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
            let footer = 28 + detailHeight + (slots.isEmpty ? 0 : 34)
            pane.frame = CGRect(x: 0, y: 0, width: max(64, bounds.width), height: max(0, bounds.height - footer))
            status.frame = CGRect(x: 4, y: pane.frame.midY - 10, width: width, height: 20)
            let retryWidth = min(width, ceil(retry.intrinsicContentSize.width) + 12)
            let retryHeight: CGFloat = retryWidth < retry.intrinsicContentSize.width ? 44 : 28
            retry.frame = CGRect(x: floor((bounds.width - retryWidth) / 2), y: max(0, pane.frame.maxY - retryHeight - 8),
                                 width: retryWidth, height: retryHeight)
            let rtl = userInterfaceLayoutDirection == .rightToLeft
            check.controlSize = width < 360 ? .small : .regular
            // Badge text may collapse to icons, but must not move the filename or checkbox.
            let title = check.isHidden ? filename.intrinsicContentSize.width : check.intrinsicContentSize.width
            let reserved = min(floor(width * 0.45), max(CleanupComparisonBadges.maximumIconWidth + 6, width - ceil(title)))
            let badgeWidth = badges.width(fitting: reserved - 6)
            let y = pane.frame.maxY
            badges.frame = CGRect(x: rtl ? 4 : width + 4 - badgeWidth, y: y + 6, width: badgeWidth, height: 18)
            check.frame = CGRect(x: rtl ? 4 + reserved : 4, y: y + 3, width: max(0, width - reserved), height: 22)
            filename.frame = CGRect(x: check.frame.minX, y: y + 6, width: check.frame.width, height: 18)
            detail.frame = CGRect(x: 4, y: y + 28, width: width, height: detailHeight)
            guard !slots.isEmpty else { return }

            // Prefer full titles. Collapse secondary controls to their symbols first in compact windows.
            let gap: CGFloat = 8
            let available = width - CGFloat(slots.count - 1) * gap
            let unlock = buttons.first { $0.key == "unlock" }?.button
            unlock?.controlSize = width < 360 ? .small : .regular
            unlock?.imagePosition = .imageOnly
            var compact = width < 360
            for (key, button) in slots {
                button.controlSize = width < 360 ? .small : .regular
                button.imagePosition = key == "lock" ? .imageOnly : .imageLeading
            }
            // Leave enough room for the title even with a leading symbol.
            func sizes() -> [CGFloat] {
                slots.map { key, button in
                    if key == "keep", maxKeepCount == 1 { button.title = cleanupPairChoice(side: button.tag, compact: compact) }
                    let inset: CGFloat = button.imagePosition == .imageOnly ? 0 : 14
                    var size = button.intrinsicContentSize.width
                    if key == "lock" { size = max(size, unlock?.intrinsicContentSize.width ?? 0) }
                    if key == "keep", maxKeepCount >= 2 {
                        // Size for both the one-photo and counted labels, independent of locks.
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
            var x = floor((bounds.width - widths.reduce(0, +) - gap * CGFloat(slots.count - 1)) / 2)
            for (index, entry) in slots.enumerated() {
                let w = widths[index]
                let h = ceil(entry.button.intrinsicContentSize.height)
                entry.button.frame = CGRect(x: rtl ? bounds.width - x - w : x, y: floor(bounds.height - 15 - h / 2), width: w, height: h)
                if entry.key == "lock" { unlock?.frame = entry.button.frame }
                x += w + gap
            }
        }
    }
}
