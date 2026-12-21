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
    private let flow = NSCollectionViewFlowLayout()
    private let itemID = NSUserInterfaceItemIdentifier("CleanupPhoto")
    private let headerID = NSUserInterfaceItemIdentifier("CleanupGroup")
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
        flow.itemSize = NSSize(width: 180, height: 212)
        flow.minimumInteritemSpacing = 8
        flow.minimumLineSpacing = 8
        flow.sectionInset = NSEdgeInsets(top: 0, left: 12, bottom: 12, right: 12)
        grid.collectionViewLayout = flow
        grid.menuForItem = { [weak self] path in self?.menuForItem(at: path) }
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(PhotoCell.self, forItemWithIdentifier: itemID)
        grid.register(GroupHeading.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                      withIdentifier: headerID)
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
        flow.headerReferenceSize = flat ? .zero : NSSize(width: 1, height: 36)
        grid.reloadData()
        restoreSelection(selected, previous: previous)
        restoreScroll(anchor)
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
            grid.scrollToVisible(frame.insetBy(dx: 0, dy: -flow.headerReferenceSize.height))
        }
        window?.makeFirstResponder(grid)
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
        let header = grid.makeSupplementaryView(ofKind: kind, withIdentifier: headerID, for: path) as! GroupHeading
        let group = groups[path.section]
        header.groupID = group.id
        header.label.stringValue = group.title
        header.setAccessibilityLabel(group.title)
        header.toolTip = group.title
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

private final class PhotoCollectionView: NSCollectionView {
    var menuForItem: ((IndexPath) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return menuForItem?(path)
    }
}

private final class GroupHeading: NSView, NSCollectionViewElement {
    var groupID = ""
    let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: 12, dy: 8)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class PhotoCellView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

private final class PhotoCell: NSCollectionViewItem {
    var request = UUID()
    var photoID = ""
    private let previewArea = NSRect(x: 6, y: 48, width: 168, height: 158)
    private let preview = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let badges = NSStackView()
    private lazy var badgeWidth = badges.widthAnchor.constraint(lessThanOrEqualToConstant: previewArea.width - 8)

    override func loadView() {
        view = PhotoCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 212))
        Theme.paint(view, border: .controlAccentColor)
        view.layer?.cornerRadius = 8
        preview.frame = previewArea
        preview.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(preview)
        name.frame = NSRect(x: 6, y: 24, width: 168, height: 18)
        name.lineBreakMode = .byTruncatingMiddle
        detail.frame = NSRect(x: 6, y: 6, width: 168, height: 16)
        detail.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        for label in [name, detail] {
            label.alignment = .center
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
    }

    func setPreview(_ image: CGImage?) {
        guard let image else {
            preview.image = nil
            badges.isHidden = true
            return
        }
        // Anchor the badges to the aspect-fitted image, excluding any letterboxing.
        let size = NSSize(width: image.width, height: image.height)
        preview.frame = AVMakeRect(aspectRatio: size, insideRect: previewArea)
        preview.image = NSImage(cgImage: image, size: .zero)
        guard !badges.arrangedSubviews.isEmpty else { return }
        let available = preview.frame.insetBy(dx: 4, dy: 4)
        // Keep the symbol on narrow portraits. The full status is always in the tooltip and AX label.
        for case let row as NSStackView in badges.arrangedSubviews where row.arrangedSubviews.count == 2 {
            row.arrangedSubviews.last?.isHidden = available.width < 60
        }
        badgeWidth.constant = max(28, available.width)
        badges.isHidden = available.width < 28 || available.height < badges.fittingSize.height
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
                icon.contentTintColor = .white
                row.addArrangedSubview(icon)
            }
            row.addArrangedSubview(label)
            row.spacing = 4
            row.edgeInsets = NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
            row.wantsLayer = true
            row.layer?.cornerRadius = 4
            row.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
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
