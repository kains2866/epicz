import AppKit

struct CleanupComparisonItem {
    let id: String
    let title: String
    let detail: String
    /// Top-left normalized coordinates in the first item's oriented image.
    let crop: CGRect?
}

/// The first item stays pinned. Browsing B never changes the review selection.
final class CleanupComparisonView: NSView {
    var onSelection: ((Set<String>) -> Void)?

    private typealias Loader = @MainActor (String, Int) async -> CGImage?
    private var loader: Loader?
    private var items: [CleanupComparisonItem] = []
    private var selected = Set<String>()
    private var candidate = 1
    private var preview: Int?
    private var active = 1
    private var viewport: ZoomableImageView.ViewState?
    private var installing = false
    private let panels = [Panel(), Panel()]
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let modes = NSSegmentedControl(labels: ["A", "A | B", "B"], trackingMode: .selectOne, target: nil, action: nil)
    private let zoom = NSSegmentedControl(labels: ["−", "⊡", "+"], trackingMode: .momentary, target: nil, action: nil)
    private let overlay = CALayer()
    private let outline = CALayer()
    private let names = [L10n.t("cleanup.compare.reference", "参考图"), L10n.t("cleanup.compare.candidate", "对比图")]
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        picker.target = self
        picker.action = #selector(chooseCandidate)
        picker.setAccessibilityLabel(names[1])
        picker.cell?.lineBreakMode = .byTruncatingMiddle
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
        addSubview(picker)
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
            panel.image.dragsWindowWhenFit = false
            panel.image.setAccessibilityElement(true)
            panel.image.setAccessibilityRole(.image)
            panel.image.onMouseDown = { [weak self] in self?.active = side }
            panel.image.onViewChange = { [weak self] state, animated in
                guard let self, !self.installing, self.panels[side].image.currentImage != nil else { return }
                self.viewport = state
                self.panels[1 - side].image.applyViewState(state, animated: animated)
            }
        }
        panels[0].image.onImageFrameChange = { [weak self] in self?.positionOutline() }
        clear()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ items: [CleanupComparisonItem], selected: Set<String>,
              image: @escaping @MainActor (String, Int) async -> CGImage?) {
        clear()
        guard !items.isEmpty else { return }
        self.items = items
        loader = image
        active = items.count > 1 ? 1 : 0
        for (index, item) in items.enumerated().dropFirst() {
            picker.addItem(withTitle: "\(index + 1) / \(items.count)  \(item.title)")
        }
        if let index = items.indices.dropFirst().first(where: { selected.contains(items[$0].id) }) {
            candidate = index
            picker.selectItem(at: index - 1)
        }
        picker.isEnabled = items.count > 2
        display(items.count == 1 ? 0 : nil)
        load(side: 0)
        if items.count > 1 { load(side: 1) }
        updateSelection(selected)
    }

    func clear() {
        loader = nil
        items.removeAll()
        selected.removeAll()
        picker.removeAllItems()
        candidate = 1
        viewport = nil
        preview = nil
        panels[0].image.setOverlayLayer(nil)
        for panel in panels {
            panel.reset()
            panel.detail.stringValue = ""
        }
        subviews.forEach { $0.isHidden = true }
    }

    func updateSelection(_ ids: Set<String>) {
        selected = ids
        for (side, index) in [0, candidate].enumerated() where items.indices.contains(index) {
            panels[side].check.state = ids.contains(items[index].id) ? .on : .off
        }
    }

    func togglePreview() {
        guard items.count > 1 else { return }
        display(preview == nil ? active : nil)
    }

    @objc private func selectPhoto(_ sender: NSButton) {
        let index = sender.tag == 0 ? 0 : candidate
        guard items.indices.contains(index) else { return }
        let id = items[index].id
        if sender.state == .on { selected.insert(id) } else { selected.remove(id) }
        active = sender.tag
        onSelection?(selected)
    }

    @objc private func chooseCandidate() {
        let next = picker.indexOfSelectedItem + 1
        guard next > 0, items.indices.contains(next), next != candidate else { return }
        candidate = next
        active = 1
        if preview != nil { display(1) }
        load(side: 1)
        updateSelection(selected)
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

    private func display(_ side: Int?) {
        preview = side
        if let side { active = side }
        modes.selectedSegment = side.map { $0 * 2 } ?? 1
        modes.isHidden = items.count < 2
        picker.isHidden = items.count < 2
        zoom.isHidden = false
        for (index, panel) in panels.enumerated() { panel.isHidden = side != nil && side != index }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func load(side: Int) {
        guard let loader else { return }
        let index = side == 0 ? 0 : candidate
        let item = items[index]
        let panel = panels[side]
        panel.reset()
        let title = "\(L10n.t("cleanup.compare.select", "选择照片")) \(side == 0 ? "A" : "B") · \(item.title)"
        panel.check.title = title
        panel.check.toolTip = title
        panel.check.setAccessibilityLabel(title)
        panel.detail.stringValue = item.detail
        panel.detail.toolTip = item.detail
        panel.needsLayout = true
        panel.pane.setInfo(position: index + 1, total: items.count, name: item.title, rating: 0, marked: false, status: nil)
        panel.status.stringValue = L10n.t("wb.loading", "正在加载…")
        panel.status.isHidden = false
        if side == 1 { picker.toolTip = title }
        updateCrop()
        let pixels = min(6144, max(2048, Int(max(bounds.width, bounds.height) * (window?.backingScaleFactor ?? 2) * 2)))
        panel.task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await loader(item.id, pixels)
            guard !Task.isCancelled, let self else { return }
            let target = self.panels[side]
            target.status.stringValue = result == nil ? L10n.t("cleanup.compare.unavailable", "图片不可用") : ""
            target.status.isHidden = result != nil
            self.installing = true
            target.image.set(image: result, resetToFit: true, isNew: true)
            if let viewport = self.viewport { target.image.applyViewState(viewport) }
            self.installing = false
            self.positionOutline()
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
        let compact = width < 440 && items.count > 1
        let top: CGFloat = compact ? 70 : 38
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = CGRect(x: rtl ? width - x - w : x, y: y, width: max(0, w), height: max(0, h))
        }
        place(modes, 4, 4, 128, 28)
        place(zoom, width - 124, 4, 120, 28)
        place(picker, compact ? 4 : 140, compact ? 36 : 4, width - (compact ? 8 : 272), 28)
        let half = floor((width - 8) / 2)
        installing = true
        defer { installing = false }
        for (index, panel) in panels.enumerated() where !panel.isHidden {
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
        let status = NSTextField(labelWithString: "")
        let detail = NSTextField(wrappingLabelWithString: "")
        let scroll = NSScrollView()
        var task: Task<Void, Never>?
        override var isFlipped: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            check.cell?.lineBreakMode = .byTruncatingMiddle
            status.alignment = .center
            status.lineBreakMode = .byTruncatingTail
            detail.font = .systemFont(ofSize: 12)
            detail.textColor = .secondaryLabelColor
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = detail
            addSubview(pane)
            addSubview(check)
            addSubview(status)
            addSubview(scroll)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit { task?.cancel() }

        func reset() {
            task?.cancel()
            task = nil
            image.set(image: nil, resetToFit: true, isNew: false)
            scroll.contentView.scroll(to: .zero)
        }

        override func layout() {
            super.layout()
            let width = max(0, bounds.width - 12)
            let height = min(48, floor(bounds.height / 4))
            pane.frame = CGRect(x: 0, y: 0, width: max(64, bounds.width), height: max(0, bounds.height - height - 32))
            status.frame = CGRect(x: 6, y: pane.frame.midY - 10, width: width, height: 20)
            check.frame = CGRect(x: 6, y: pane.frame.maxY + 4, width: width, height: 24)
            scroll.frame = CGRect(x: 6, y: pane.frame.maxY + 32, width: width, height: height)
            let textWidth = max(1, scroll.contentSize.width)
            let size = detail.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: textWidth, height: 10000)) ?? .zero
            detail.frame = CGRect(x: 0, y: 0, width: textWidth, height: ceil(size.height))
        }
    }
}
