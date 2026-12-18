import AppKit

/// Uses the viewer's horizontal scrolling and click handling, with cleanup-specific cells and reads.
@MainActor final class CleanupComparisonStrip: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    let view = FilmstripView()
    private var grid: FilmstripCollectionView { view.collectionView }
    private let identifier = NSUserInterfaceItemIdentifier("CleanupComparisonThumbnail")
    private var items: [CleanupComparisonItem] = []
    private var image: (@MainActor (String, Int) async -> CGImage?)?
    private var waiting: [Thumbnail] = []
    private var running: [UUID: Task<Void, Never>] = [:]
    private var selected = Set<String>()
    private var candidate = 1
    private var active = 1

    override init() {
        super.init()
        let flow = grid.collectionViewLayout as? NSCollectionViewFlowLayout
        flow?.itemSize = NSSize(width: 64, height: 44)
        flow?.minimumLineSpacing = 6
        grid.register(Thumbnail.self, forItemWithIdentifier: identifier)
        grid.dataSource = self
        grid.delegate = self
        // Checked photos and the current A/B pair are independent of native collection selection.
        grid.isSelectable = false
        view.onScrollSettled = { [weak self] in self?.loadVisible() }
    }

    deinit { running.values.forEach { $0.cancel() } }

    func show(_ items: [CleanupComparisonItem], image: @escaping @MainActor (String, Int) async -> CGImage?) {
        self.items = items
        self.image = image
        grid.reloadData()
    }

    func clear() {
        grid.cancelPendingClick()
        view.cancelCentering()
        image = nil
        items.removeAll()
        selected.removeAll()
        waiting.removeAll()
        running.values.forEach { $0.cancel() }
        grid.reloadData()
    }

    func refresh(_ items: [CleanupComparisonItem]) {
        self.items = items
        for case let cell as Thumbnail in grid.visibleItems() where items.indices.contains(cell.index) {
            cell.configure(items[cell.index])
        }
    }

    func update(selected: Set<String>, candidate: Int, active: Int) {
        guard !items.isEmpty else { return }
        self.selected = selected
        self.candidate = candidate
        self.active = active
        for case let cell as Thumbnail in grid.visibleItems() { update(cell) }
    }

    private func update(_ cell: Thumbnail) {
        guard items.indices.contains(cell.index) else { return }
        let side = cell.index == 0 ? 0 : cell.index == candidate ? 1 : nil
        cell.update(side: side, active: side == active, checked: selected.contains(items[cell.index].id))
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let cell = grid.makeItem(withIdentifier: identifier, for: path) as! Thumbnail
        cell.index = path.item
        cell.configure(items[path.item])
        update(cell)
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        guard let cell = item as? Thumbnail else { return }
        waiting.append(cell)
        loadVisible()
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        guard let cell = item as? Thumbnail else { return }
        waiting.removeAll { $0 === cell }
        running[cell.request]?.cancel()
        cell.view.layer?.contents = nil
    }

    private func loadVisible() {
        guard let image, !view.isFastScrolling else { return }
        // Even a provider that ignores cancellation holds its slot until it returns.
        while running.count < 3, !waiting.isEmpty {
            let cell = waiting.removeFirst()
            let id = items[cell.index].id
            let token = UUID()
            cell.request = token
            running[token] = Task { [weak self, weak cell] in
                defer {
                    self?.running[token] = nil
                    self?.loadVisible()
                }
                guard !Task.isCancelled, let result = await image(id, 144), !Task.isCancelled,
                      let cell, cell.request == token else { return }
                cell.view.layer?.contents = result
            }
        }
    }
}

private final class Thumbnail: NSCollectionViewItem {
    var index = 0
    var request = UUID()
    private let badges = CleanupComparisonBadges()
    private let sideLabel = NSTextField(labelWithString: "")
    private let check = NSImageView()

    override func loadView() {
        let tile = ThumbnailView(frame: NSRect(x: 0, y: 0, width: 64, height: 44))
        tile.item = self
        tile.setAccessibilityElement(true)
        tile.setAccessibilityRole(.button)
        tile.setAccessibilityChildren([])
        Theme.paint(tile, background: .black, border: .controlAccentColor)
        tile.layer?.cornerRadius = 5
        tile.layer?.masksToBounds = true
        tile.layer?.contentsGravity = .resizeAspectFill
        tile.addSubview(badges)
        sideLabel.font = .systemFont(ofSize: 10, weight: .bold)
        sideLabel.textColor = .white
        sideLabel.alignment = .center
        sideLabel.frame = NSRect(x: 3, y: 3, width: 16, height: 14)
        check.frame = NSRect(x: 45, y: 3, width: 16, height: 14)
        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        check.contentTintColor = .white
        for overlay in [sideLabel, check] as [NSView] {
            overlay.wantsLayer = true
            overlay.layer?.cornerRadius = 3
            overlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
            tile.addSubview(overlay)
        }
        view = tile
    }

    func configure(_ item: CleanupComparisonItem) {
        badges.configure(item)
        badges.frame = NSRect(x: 3, y: 23, width: badges.width(fitting: 0), height: 18)
        let summary = [item.title, badges.toolTip].compactMap { $0 }.joined(separator: ", ")
        view.toolTip = summary
        view.setAccessibilityLabel(summary)
    }

    func update(side: Int?, active: Bool, checked: Bool) {
        sideLabel.stringValue = side == 0 ? "A" : "B"
        sideLabel.isHidden = side == nil
        view.layer?.borderWidth = active ? 2 : 0
        check.isHidden = !checked
        view.setAccessibilitySelected(checked)
    }
}

private final class ThumbnailView: NSView {
    weak var item: Thumbnail?
    override func accessibilityPerformPress() -> Bool {
        guard let item, let grid = item.collectionView as? FilmstripCollectionView,
              let path = grid.indexPath(for: item), let click = grid.onClick else { return false }
        click(path.item, [])
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

/// Show all status symbols even when there isn't room for a translated caption.
final class CleanupComparisonBadges: NSView {
    var onPress: ((NSView) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        return onPress == nil ? view : self
    }
    override func mouseDown(with event: NSEvent) {
        if let onPress { onPress(self) } else { super.mouseDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress(self)
        return true
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if onPress != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }
    private static func iconWidth(_ count: Int) -> CGFloat { CGFloat(6 + count * 15) }
    static let maximumIconWidth = iconWidth(3) // kept or suggested, staged and locked
    private let caption = NSTextField(labelWithString: "")
    private var iconsWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        caption.font = .systemFont(ofSize: 11, weight: .medium)
        caption.textColor = .white
        addSubview(caption)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: CleanupComparisonItem) {
        var labels: [String] = []
        subviews.filter { $0 is NSImageView }.forEach { $0.removeFromSuperview() }
        func add(_ symbol: String, _ label: String, _ color: NSColor) {
            let icon = NSImageView(frame: NSRect(x: 4 + labels.count * 15, y: 2, width: 13, height: 14))
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            icon.contentTintColor = color
            addSubview(icon)
            labels.append(label)
        }
        if item.kept { add("heart.fill", cleanupText("kept"), .white) }
        else if item.suggested { add("star.fill", L10n.t("cleanup.keep", "推荐保留"), .systemYellow) }
        if item.staged { add("trash.fill", cleanupText("pending"), .systemOrange) }
        if item.locked { add("lock.fill", cleanupText("locked"), .white) }
        isHidden = labels.isEmpty
        setAccessibilityRole(onPress == nil ? .staticText : .button)
        window?.invalidateCursorRects(for: self)
        let summary = labels + [item.suggestionReason, onPress == nil ? nil : cleanupText("keptSources")].compactMap { $0 }
        toolTip = summary.isEmpty ? nil : summary.joined(separator: ", ")
        setAccessibilityLabel(toolTip)
        iconsWidth = Self.iconWidth(labels.count)
        caption.stringValue = labels.joined(separator: " · ")
        caption.sizeToFit()
        caption.setFrameOrigin(NSPoint(x: iconsWidth, y: floor((18 - caption.frame.height) / 2)))
    }

    func width(fitting available: CGFloat) -> CGFloat {
        guard !isHidden else { return 0 }
        let fullWidth = iconsWidth + ceil(caption.frame.width) + 4
        caption.isHidden = fullWidth > available
        return caption.isHidden ? iconsWidth : fullWidth
    }
}
