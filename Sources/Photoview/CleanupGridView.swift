import AppKit
import AVFoundation

struct CleanupGridItem: Equatable {
    let id: String
    let title: String
    let detail: String
    var kept = false
    let staged: Bool
    let suggested: Bool
    var suggestionReason: String?
}

struct CleanupGridGroup: Equatable {
    let id: String
    let title: String
    let items: [CleanupGridItem]
}

@MainActor
final class CleanupGridView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    let grid: NSCollectionView
    var onSelection: ((String, Set<String>) -> Void)?
    var onOpen: ((String, String?) -> Void)?
    var contextMenu: ((String, Set<String>) -> NSMenu?)?

    private let scroll = NSScrollView()
    private let deck = CleanupDeckLayout()
    private let itemID = NSUserInterfaceItemIdentifier("CleanupPhoto")
    private let headerID = NSUserInterfaceItemIdentifier("CleanupGroup")
    private let cardID = NSUserInterfaceItemIdentifier("CleanupGroupCard")
    private var groups: [CleanupGridGroup] = []
    private var flatItems: [IndexPath]?
    private var firstPaths: [String: IndexPath] = [:]
    private var occurrences: [String: [IndexPath]] = [:]
    private var focused: String?
    private var restoring = false
    private var image: (@MainActor (String, Int) async -> CGImage?)?
    private var waiting: [PhotoCell] = []
    private var running: [UUID: Task<Void, Never>] = [:]

    override init(frame: NSRect) {
        let grid = PhotoCollectionView()
        self.grid = grid
        super.init(frame: frame)
        grid.collectionViewLayout = deck
        grid.menuForItem = { [weak self] path in self?.menuForItem(at: path) }
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(PhotoCell.self, forItemWithIdentifier: itemID)
        grid.register(GroupHeading.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                      withIdentifier: headerID)
        grid.register(GroupCardBackground.self, forSupplementaryViewOfKind: CleanupDeckLayout.cardKind,
                      withIdentifier: cardID)
        grid.dataSource = self
        grid.delegate = self
        let open = NSClickGestureRecognizer(target: self, action: #selector(doubleClick(_:)))
        open.numberOfClicksRequired = 2
        open.delaysPrimaryMouseButtonEvents = false
        grid.addGestureRecognizer(open)
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = grid
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ groups: [CleanupGridGroup], selected: Set<String>, flat: Bool = false,
              image: @escaping @MainActor (String, Int) async -> CGImage?) {
        if self.groups == groups, (flatItems != nil) == flat {
            self.image = image
            updateSelection(selected)
            return
        }
        let anchor = scrollAnchor()
        let previous = selectedGroups()
        restoring = true
        defer { restoring = false }
        waiting.removeAll()
        running.values.forEach { $0.cancel() }
        self.image = image
        self.groups = groups
        flatItems = flat ? [] : nil
        flatItems?.reserveCapacity(groups.count)
        firstPaths.removeAll(keepingCapacity: true)
        occurrences.removeAll(keepingCapacity: true)
        for (index, group) in groups.enumerated() {
            for (item, photo) in group.items.enumerated() {
                let source = IndexPath(item: item, section: index)
                let path = flatItems.map { IndexPath(item: $0.count, section: 0) } ?? source
                flatItems?.append(source)
                if item == 0 { firstPaths[group.id] = path }
                occurrences[photo.id, default: []].append(path)
            }
        }
        if let focused, firstPaths[focused] == nil { self.focused = nil }
        deck.isFlat = flat
        grid.reloadData()
        restoreSelection(selected, previous: previous)
        restoreScroll(anchor)
        updateCardFocus()
    }

    func clear() {
        show([], selected: []) { _, _ in nil }
        image = nil
    }

    // Flat rows share a display section, but each still opens its own review group.
    private func contains(_ path: IndexPath) -> Bool {
        if let flatItems { return path.section == 0 && flatItems.indices.contains(path.item) }
        return groups.indices.contains(path.section) && groups[path.section].items.indices.contains(path.item)
    }

    private func entry(at path: IndexPath) -> (group: CleanupGridGroup, photo: CleanupGridItem) {
        let source = flatItems?[path.item] ?? path
        let group = groups[source.section]
        return (group, group.items[source.item])
    }

    // A bridge photo can appear in several groups. Keep its selected occurrence stable.
    private func selectedGroups() -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for path in grid.selectionIndexPaths where contains(path) {
            let item = entry(at: path)
            result[item.photo.id, default: []].insert(item.group.id)
        }
        return result
    }

    private func restoreSelection(_ ids: Set<String>, previous: [String: Set<String>]) {
        var paths = Set<IndexPath>()
        for id in ids {
            guard let candidates = occurrences[id], let first = candidates.first else { continue }
            let retained = candidates.filter { previous[id]?.contains(entry(at: $0).group.id) == true }
            if retained.isEmpty {
                paths.insert(candidates.first { entry(at: $0).group.id == focused } ?? first)
            } else {
                paths.formUnion(retained)
            }
        }
        if paths != grid.selectionIndexPaths { grid.selectionIndexPaths = paths }
    }

    func updateSelection(_ ids: Set<String>) {
        restoring = true
        defer { restoring = false }
        restoreSelection(ids, previous: selectedGroups())
        updateCardFocus()
    }

    func focus(group: String) {
        guard let first = firstPaths[group] else { return }
        focused = group
        restoring = true
        defer { restoring = false }
        var previous = selectedGroups()
        for photo in entry(at: first).group.items where previous[photo.id]?.count == 1 {
            previous[photo.id] = [group]
        }
        restoreSelection(Set(previous.keys), previous: previous)
        let path = grid.selectionIndexPaths.filter { contains($0) && entry(at: $0).group.id == group }.min() ?? first
        if let frame = grid.layoutAttributesForItem(at: path)?.frame {
            grid.scrollToVisible(frame.insetBy(dx: 0, dy: -CleanupDeckLayout.headerHeight - 12))
        }
        updateCardFocus()
        window?.makeFirstResponder(grid)
    }

    private func updateCardFocus() {
        for view in grid.visibleSupplementaryViews(ofKind: CleanupDeckLayout.cardKind) {
            if let card = view as? GroupCardBackground {
                card.isFocusedGroup = !card.groupID.isEmpty && card.groupID == focused
            }
        }
    }

    private typealias Anchor = (group: String, photo: String, offset: CGFloat)

    private func scrollAnchor() -> Anchor? {
        // Display notifications can lag a synchronous scroll by one layout pass.
        // During window resizing, visibleRect already clips the old document to the
        // smaller parent. Measure the previous viewport before reflowing the grid.
        let viewport = scroll.documentVisibleRect
        let visible = grid.collectionViewLayout?.layoutAttributesForElements(in: viewport)
            .filter { $0.representedElementCategory == .item && $0.frame.intersects(viewport) && $0.indexPath.map(contains) == true } ?? []
        let target = visible.first { attribute in
            guard let path = attribute.indexPath else { return false }
            return entry(at: path).group.id == focused && grid.selectionIndexPaths.contains(path)
        } ?? visible.first { attribute in
            guard let path = attribute.indexPath else { return false }
            return entry(at: path).group.id == focused
        } ?? visible.min {
            if $0.frame.minY != $1.frame.minY { return $0.frame.minY < $1.frame.minY }
            return ($0.indexPath ?? IndexPath()) < ($1.indexPath ?? IndexPath())
        }
        guard let target, let path = target.indexPath else { return nil }
        let frame = target.frame
        let item = entry(at: path)
        return (item.group.id, item.photo.id, frame.minY - viewport.minY)
    }

    private func restoreScroll(_ anchor: Anchor?) {
        scroll.layoutSubtreeIfNeeded()
        guard let anchor, let first = firstPaths[anchor.group] else { return }
        let path = occurrences[anchor.photo]?.first { entry(at: $0).group.id == anchor.group } ?? first
        if let frame = grid.layoutAttributesForItem(at: path)?.frame {
            grid.scroll(NSPoint(x: 0, y: frame.minY - anchor.offset))
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let anchor = scrollAnchor()
        super.setFrameSize(newSize)
        deck.invalidateLayout()
        restoreScroll(anchor)
    }

    @objc private func doubleClick(_ sender: NSClickGestureRecognizer) {
        let point = sender.location(in: grid)
        if let path = grid.indexPathForItem(at: point), contains(path) {
            let item = entry(at: path)
            onOpen?(item.group.id, item.photo.id)
        } else if let header = grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader)
            .first(where: { $0.frame.contains(point) }) as? GroupHeading {
            onOpen?(header.groupID, nil)
        }
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { flatItems == nil ? groups.count : 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        flatItems?.count ?? groups[section].items.count
    }

    func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at path: IndexPath) -> NSView {
        if kind == CleanupDeckLayout.cardKind {
            let card = grid.makeSupplementaryView(ofKind: kind, withIdentifier: cardID, for: path) as! GroupCardBackground
            let group = groups[path.section]
            card.groupID = group.id
            card.isFocusedGroup = group.id == focused
            return card
        }
        let header = grid.makeSupplementaryView(ofKind: kind, withIdentifier: headerID, for: path) as! GroupHeading
        let group = groups[path.section]
        header.groupID = group.id
        header.label.stringValue = group.title
        header.setAccessibilityLabel(group.title)
        header.toolTip = group.title
        header.showsCompare = group.items.count > 1
        header.onCompare = { [weak self] id in self?.onOpen?(id, nil) }
        return header
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let cell = grid.makeItem(withIdentifier: itemID, for: path) as! PhotoCell
        cell.configure(entry(at: path).photo)
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
        guard !restoring, let path = paths.min() else { return }
        notifySelection(at: path)
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) {
        guard !restoring, let path = grid.selectionIndexPaths.min() ?? paths.min() else { return }
        notifySelection(at: path)
    }

    @discardableResult
    private func notifySelection(at path: IndexPath) -> (group: String, ids: Set<String>)? {
        // AppKit can finish tracking an earlier selection after a section reload.
        guard contains(path) else { return nil }
        let group = entry(at: path).group.id
        focused = group
        updateCardFocus()
        let ids = Set(grid.selectionIndexPaths.filter(contains).map { entry(at: $0).photo.id })
        onSelection?(group, ids)
        return (group, ids)
    }

    private func menuForItem(at path: IndexPath) -> NSMenu? {
        guard let contextMenu, contains(path) else { return nil }
        if !grid.selectionIndexPaths.contains(path) {
            restoring = true
            grid.selectionIndexPaths = [path]
            restoring = false
        }
        guard let target = notifySelection(at: path) else { return nil }
        return contextMenu(target.group, target.ids)
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        guard let cell = item as? PhotoCell else { return }
        waiting.append(cell)
        loadVisiblePhotos()
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        guard let cell = item as? PhotoCell else { return }
        waiting.removeAll { $0 === cell }
        running[cell.request]?.cancel()
        cell.setPreview(nil)
    }

    private func loadVisiblePhotos() {
        guard let image else { return }
        // Even cancelled providers occupy a slot until they actually return.
        while running.count < 4, !waiting.isEmpty {
            let cell = waiting.removeFirst()
            let id = cell.photoID
            let token = UUID()
            cell.request = token
            running[token] = Task { [weak self, weak cell] in
                defer {
                    self?.running[token] = nil
                    self?.loadVisiblePhotos()
                }
                guard !Task.isCancelled, let result = await image(id, 360), !Task.isCancelled,
                      let cell, cell.request == token else { return }
                cell.setPreview(result)
            }
        }
    }
}

/// Responsive two-column pair card layout for grouped cleanup sections, and a
/// clean headerless grid for flat sections (quality, kept, pending).
private final class CleanupDeckLayout: NSCollectionViewLayout {
    static let cardKind = NSCollectionView.SupplementaryElementKind("CleanupGroupCard")
    static let headerHeight: CGFloat = 34

    var isFlat = false { didSet { if isFlat != oldValue { invalidateLayout() } } }

    private struct SectionLayout {
        let cardFrame: NSRect
        let headerFrame: NSRect
        let itemFrames: [NSRect]
    }

    private var sections: [SectionLayout] = []
    private var flatFrames: [NSRect] = []
    private var contentSize: NSSize = .zero
    private var lastWidth: CGFloat = 0

    override var collectionViewContentSize: NSSize { contentSize }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        abs(newBounds.width - lastWidth) > 0.5
    }

    override func prepare() {
        super.prepare()
        sections.removeAll(keepingCapacity: true)
        flatFrames.removeAll(keepingCapacity: true)
        guard let cv = collectionView else { contentSize = .zero; return }
        let totalWidth = max(240, cv.enclosingScrollView?.contentView.bounds.width ?? cv.bounds.width)
        lastWidth = totalWidth
        let outerX: CGFloat = 18
        let outerY: CGFloat = 14
        let available = max(200, totalWidth - outerX * 2)

        if isFlat {
            let count = cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0
            guard count > 0 else { contentSize = NSSize(width: totalWidth, height: outerY * 2); return }
            let gap: CGFloat = 10
            let columns = max(1, Int((available + gap) / 196))
            let itemW = floor((available - gap * CGFloat(columns - 1)) / CGFloat(columns))
            let itemH: CGFloat = 224
            flatFrames.reserveCapacity(count)
            for index in 0..<count {
                let col = index % columns
                let row = index / columns
                let x = outerX + CGFloat(col) * (itemW + gap)
                let y = outerY + CGFloat(row) * (itemH + gap)
                flatFrames.append(NSRect(x: x, y: y, width: itemW, height: itemH))
            }
            let rows = (count + columns - 1) / columns
            let height = outerY * 2 + CGFloat(rows) * itemH + CGFloat(max(0, rows - 1)) * gap
            contentSize = NSSize(width: totalWidth, height: height)
            return
        }

        let sectionCount = cv.numberOfSections
        guard sectionCount > 0 else { contentSize = NSSize(width: totalWidth, height: outerY * 2); return }
        let deckGap: CGFloat = 14
        let cardPad: CGFloat = 10
        let itemGap: CGFloat = 8
        let itemH: CGFloat = 224
        let twoColumnPairs = available >= 760
        let halfCardW = floor((available - deckGap) / 2)

        sections.reserveCapacity(sectionCount)
        var y = outerY
        var col = 0
        var rowHeight: CGFloat = 0

        func flushRow() {
            if col > 0 {
                y += rowHeight + deckGap
                col = 0
                rowHeight = 0
            }
        }

        for section in 0..<sectionCount {
            let count = cv.numberOfItems(inSection: section)
            let isPairCard = twoColumnPairs && count == 2
            if !isPairCard { flushRow() }

            let cardW = isPairCard ? halfCardW : available
            let cardX = outerX + (isPairCard && col == 1 ? halfCardW + deckGap : 0)
            let innerW = max(120, cardW - cardPad * 2)
            let columns: Int
            let itemW: CGFloat
            if isPairCard {
                columns = 2
                itemW = floor((innerW - itemGap) / 2)
            } else {
                columns = max(1, Int((innerW + itemGap) / 196))
                let natural = floor((innerW - itemGap * CGFloat(columns - 1)) / CGFloat(columns))
                itemW = min(244, natural)
            }
            let rows = max(1, (count + columns - 1) / columns)
            let itemsHeight = count == 0 ? 0 : CGFloat(rows) * itemH + CGFloat(max(0, rows - 1)) * itemGap
            let headerRect = NSRect(x: cardX + cardPad, y: y + 8, width: innerW, height: Self.headerHeight)
            let itemsTop = headerRect.maxY + 4
            var frames = [NSRect]()
            frames.reserveCapacity(count)
            for item in 0..<count {
                let c = item % columns
                let r = item / columns
                let ix = cardX + cardPad + CGFloat(c) * (itemW + itemGap)
                let iy = itemsTop + CGFloat(r) * (itemH + itemGap)
                frames.append(NSRect(x: ix, y: iy, width: itemW, height: itemH))
            }
            let cardH = (count == 0 ? headerRect.maxY : itemsTop + itemsHeight) - y + cardPad
            let cardRect = NSRect(x: cardX, y: y, width: cardW, height: cardH)
            sections.append(SectionLayout(cardFrame: cardRect, headerFrame: headerRect, itemFrames: frames))

            if isPairCard {
                rowHeight = max(rowHeight, cardH)
                col += 1
                if col == 2 { flushRow() }
            } else {
                y += cardH + deckGap
            }
        }
        flushRow()
        let finalHeight = max(outerY * 2, y - deckGap + outerY)
        contentSize = NSSize(width: totalWidth, height: finalHeight)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        var result = [NSCollectionViewLayoutAttributes]()
        if isFlat {
            for (index, frame) in flatFrames.enumerated() where frame.intersects(rect) {
                let attrs = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
                attrs.frame = frame
                result.append(attrs)
            }
            return result
        }
        // Binary search to the first section whose card could intersect rect.minY.
        var lo = 0, hi = sections.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sections[mid].cardFrame.maxY < rect.minY { lo = mid + 1 }
            else { hi = mid }
        }
        let start = max(0, lo - 1) // Guard the left partner in a 2-column row.
        for section in start..<sections.count {
            let layout = sections[section]
            if layout.cardFrame.minY > rect.maxY { break }
            guard layout.cardFrame.intersects(rect) else { continue }
            let sectionPath = IndexPath(item: 0, section: section)
            let cardAttrs = NSCollectionViewLayoutAttributes(forSupplementaryViewOfKind: Self.cardKind, with: sectionPath)
            cardAttrs.frame = layout.cardFrame
            cardAttrs.zIndex = -1
            result.append(cardAttrs)
            if layout.headerFrame.intersects(rect) {
                let headerAttrs = NSCollectionViewLayoutAttributes(
                    forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, with: sectionPath)
                headerAttrs.frame = layout.headerFrame
                result.append(headerAttrs)
            }
            for (item, frame) in layout.itemFrames.enumerated() where frame.intersects(rect) {
                let itemAttrs = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: item, section: section))
                itemAttrs.frame = frame
                result.append(itemAttrs)
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        if isFlat {
            guard indexPath.section == 0, flatFrames.indices.contains(indexPath.item) else { return nil }
            let attrs = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
            attrs.frame = flatFrames[indexPath.item]
            return attrs
        }
        guard sections.indices.contains(indexPath.section),
              sections[indexPath.section].itemFrames.indices.contains(indexPath.item) else { return nil }
        let attrs = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attrs.frame = sections[indexPath.section].itemFrames[indexPath.item]
        return attrs
    }

    override func layoutAttributesForSupplementaryView(ofKind elementKind: NSCollectionView.SupplementaryElementKind,
                                                       at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard !isFlat, sections.indices.contains(indexPath.section) else { return nil }
        let attrs = NSCollectionViewLayoutAttributes(forSupplementaryViewOfKind: elementKind, with: indexPath)
        if elementKind == Self.cardKind {
            attrs.frame = sections[indexPath.section].cardFrame
            attrs.zIndex = -1
            return attrs
        }
        if elementKind == NSCollectionView.elementKindSectionHeader {
            attrs.frame = sections[indexPath.section].headerFrame
            return attrs
        }
        return nil
    }
}

private final class PhotoCollectionView: NSCollectionView {
    var menuForItem: ((IndexPath) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return menuForItem?(path)
    }
}

private final class GroupCardBackground: NSView, NSCollectionViewElement {
    var groupID = ""
    var isFocusedGroup = false { didSet { if isFocusedGroup != oldValue { repaint() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        repaint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func repaint() {
        Theme.paint(self,
                    background: Theme.overlay(isFocusedGroup ? 0.055 : 0.032),
                    border: isFocusedGroup ? Theme.overlay(0.28) : Theme.overlay(0.085))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

private final class GroupHeading: NSView, NSCollectionViewElement {
    var groupID = ""
    var onCompare: ((String) -> Void)?
    let label = NSTextField(labelWithString: "")
    private let compareButton = NSButton()
    var showsCompare = true { didSet { compareButton.isHidden = !showsCompare; needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        addSubview(label)
        compareButton.isBordered = false
        compareButton.wantsLayer = true
        compareButton.layer?.cornerRadius = 6
        compareButton.title = cleanupText("review")
        compareButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        compareButton.contentTintColor = .secondaryLabelColor
        compareButton.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        compareButton.imagePosition = .imageLeading
        compareButton.target = self
        compareButton.action = #selector(openGroup)
        compareButton.setAccessibilityElement(false)
        addSubview(compareButton)
    }

    @objc private func openGroup() { onCompare?(groupID) }

    override func layout() {
        super.layout()
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let buttonWidth: CGFloat = showsCompare ? ceil(compareButton.intrinsicContentSize.width) + 14 : 0
        let buttonHeight: CGFloat = 24
        let labelHeight = ceil(label.intrinsicContentSize.height)
        let labelY = floor((bounds.height - labelHeight) / 2)
        if showsCompare {
            let bx = rtl ? 2 : bounds.width - buttonWidth - 2
            compareButton.frame = NSRect(x: bx, y: floor((bounds.height - buttonHeight) / 2), width: buttonWidth, height: buttonHeight)
        }
        let lx = rtl ? buttonWidth + 10 : 4
        let lw = max(0, bounds.width - buttonWidth - 14)
        label.frame = NSRect(x: lx, y: labelY, width: lw, height: labelHeight)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class PhotoCellView: NSView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

private final class PhotoCell: NSCollectionViewItem {
    var request = UUID()
    var photoID = ""
    private let matte = NSView()
    private let preview = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let badges = NSStackView()
    private var aspectRatio: NSSize?
    private lazy var badgeWidth = badges.widthAnchor.constraint(lessThanOrEqualToConstant: 160)

    private var previewArea: NSRect {
        NSRect(x: 6, y: 46, width: max(40, view.bounds.width - 12), height: max(40, view.bounds.height - 52))
    }

    override func loadView() {
        let cellView = PhotoCellView(frame: NSRect(x: 0, y: 0, width: 196, height: 224))
        cellView.onLayout = { [weak self] in self?.layoutContents() }
        view = cellView
        Theme.paint(view, border: .controlAccentColor)
        view.layer?.cornerRadius = 9
        Theme.paint(matte, background: Theme.gray(dark: 0.065, light: 0.91))
        matte.layer?.cornerRadius = 7
        view.addSubview(matte)
        preview.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(preview)
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        detail.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        for label in [name, detail] {
            label.alignment = .left
            view.addSubview(label)
        }
        badges.orientation = .vertical
        badges.alignment = .leading
        badges.spacing = 2
        badges.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(badges)
        NSLayoutConstraint.activate([
            badges.leadingAnchor.constraint(equalTo: preview.leadingAnchor, constant: 4),
            badges.topAnchor.constraint(equalTo: preview.topAnchor, constant: 4),
            badgeWidth
        ])
        layoutContents()
    }

    private func layoutContents() {
        let area = previewArea
        matte.frame = area
        name.frame = NSRect(x: 8, y: 23, width: max(0, view.bounds.width - 16), height: 17)
        detail.frame = NSRect(x: 8, y: 6, width: max(0, view.bounds.width - 16), height: 15)
        if let aspectRatio {
            preview.frame = AVMakeRect(aspectRatio: aspectRatio, insideRect: area)
            updateBadges()
        } else {
            preview.frame = area
        }
    }

    private func updateBadges() {
        guard preview.image != nil, !badges.arrangedSubviews.isEmpty else {
            badges.isHidden = true
            return
        }
        let available = preview.frame.insetBy(dx: 4, dy: 4)
        // Keep the symbol on narrow portraits. The full status is always in the tooltip and AX label.
        for case let row as NSStackView in badges.arrangedSubviews where row.arrangedSubviews.count == 2 {
            row.arrangedSubviews.last?.isHidden = available.width < 60
        }
        badgeWidth.constant = max(28, available.width)
        badges.isHidden = available.width < 28 || available.height < badges.fittingSize.height
    }

    func setPreview(_ image: CGImage?) {
        guard let image else {
            aspectRatio = nil
            preview.image = nil
            badges.isHidden = true
            return
        }
        // Anchor the badges to the aspect-fitted image, excluding any letterboxing.
        aspectRatio = NSSize(width: image.width, height: image.height)
        preview.frame = AVMakeRect(aspectRatio: aspectRatio!, insideRect: previewArea)
        preview.image = NSImage(cgImage: image, size: .zero)
        updateBadges()
    }

    override var isSelected: Bool {
        didSet { view.layer?.borderWidth = isSelected ? 2 : 0 }
    }

    func configure(_ photo: CleanupGridItem) {
        photoID = photo.id
        setPreview(nil)
        name.stringValue = photo.title
        detail.stringValue = photo.detail
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var labels = [photo.title, photo.detail]
        func badge(_ symbol: String, _ text: String) {
            labels.append(text)
            let label = NSTextField(labelWithString: text)
            label.textColor = .white
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
            let row = NSStackView()
            if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                let icon = NSImageView(image: image)
                icon.contentTintColor = symbol == "star.fill" ? NSColor(calibratedRed: 0.96, green: 0.77, blue: 0.32, alpha: 1) : .white
                row.addArrangedSubview(icon)
            }
            row.addArrangedSubview(label)
            row.spacing = 4
            row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
            row.wantsLayer = true
            row.layer?.cornerRadius = 5
            row.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.80).cgColor
            badges.addArrangedSubview(row)
        }
        if photo.staged { badge("trash", L10n.t("cleanup.ui.pending", "待删除")) }
        if photo.kept { badge("heart.fill", cleanupText("kept")) }
        else if photo.suggested { badge("star.fill", L10n.t("cleanup.keep", "推荐保留")) }
        if let reason = photo.suggestionReason { labels.append(reason) }
        let summary = labels.filter { !$0.isEmpty }.joined(separator: ", ")
        view.toolTip = summary
        view.setAccessibilityLabel(summary)
    }
}
