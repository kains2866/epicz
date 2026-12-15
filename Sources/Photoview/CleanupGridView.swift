import AppKit

struct CleanupGridItem {
    let id: String
    let title: String
    let detail: String
    let locked: Bool
    let staged: Bool
    let suggested: Bool
}

struct CleanupGridGroup {
    let id: String
    let title: String
    let items: [CleanupGridItem]
}

// The original folder-only CleanupController still owns the top-level CleanupGridView name.
extension CleanupGridGroup {
    @MainActor
    final class CleanupGridView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let grid = NSCollectionView()
        var onSelection: ((String, Set<String>) -> Void)?
        var onOpen: ((String) -> Void)?

        private let scroll = NSScrollView()
        private let itemID = NSUserInterfaceItemIdentifier("CleanupPhoto")
        private let headerID = NSUserInterfaceItemIdentifier("CleanupGroup")
        private var groups: [CleanupGridGroup] = []
        private var sections: [String: Int] = [:]
        private var occurrences: [String: [IndexPath]] = [:]
        private var focused: String?
        private var restoring = false
        private var image: (@MainActor (String, Int) async -> CGImage?)?
        private var waiting: [PhotoCell] = []
        private var running: [UUID: Task<Void, Never>] = [:]

        override init(frame: NSRect) {
            super.init(frame: frame)
            let flow = NSCollectionViewFlowLayout()
            flow.itemSize = NSSize(width: 180, height: 212)
            flow.minimumInteritemSpacing = 8
            flow.minimumLineSpacing = 8
            flow.sectionInset = NSEdgeInsets(top: 0, left: 12, bottom: 12, right: 12)
            flow.headerReferenceSize = NSSize(width: 1, height: 36)
            grid.collectionViewLayout = flow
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

        func show(_ groups: [CleanupGridGroup], selected: Set<String>,
                  image: @escaping @MainActor (String, Int) async -> CGImage?) {
            let anchor = scrollAnchor()
            let previous = selectedGroups()
            restoring = true
            defer { restoring = false }
            waiting.removeAll()
            running.values.forEach { $0.cancel() }
            self.image = image
            self.groups = groups
            sections.removeAll(keepingCapacity: true)
            occurrences.removeAll(keepingCapacity: true)
            for (section, group) in groups.enumerated() {
                sections[group.id] = section
                for (item, photo) in group.items.enumerated() {
                    occurrences[photo.id, default: []].append(IndexPath(item: item, section: section))
                }
            }
            if let focused, sections[focused] == nil { self.focused = nil }
            grid.reloadData()
            restoreSelection(selected, previous: previous)
            restoreScroll(anchor)
        }

        func clear() {
            show([], selected: []) { _, _ in nil }
            image = nil
        }

        // A bridge photo can appear in several groups. Keep its selected occurrence stable.
        private func selectedGroups() -> [String: Set<String>] {
            var result: [String: Set<String>] = [:]
            for path in grid.selectionIndexPaths {
                let group = groups[path.section]
                result[group.items[path.item].id, default: []].insert(group.id)
            }
            return result
        }

        private func restoreSelection(_ ids: Set<String>, previous: [String: Set<String>]) {
            var paths = Set<IndexPath>()
            for id in ids {
                guard let candidates = occurrences[id], let first = candidates.first else { continue }
                let retained = candidates.filter { previous[id]?.contains(groups[$0.section].id) == true }
                if retained.isEmpty {
                    paths.insert(candidates.first { groups[$0.section].id == focused } ?? first)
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
            guard let section = sections[group], !groups[section].items.isEmpty else { return }
            focused = group
            restoring = true
            defer { restoring = false }
            var previous = selectedGroups()
            for photo in groups[section].items where previous[photo.id]?.count == 1 {
                previous[photo.id] = [group]
            }
            restoreSelection(Set(previous.keys), previous: previous)
            let path = grid.selectionIndexPaths.filter { $0.section == section }.min()
                ?? IndexPath(item: 0, section: section)
            if let frame = grid.layoutAttributesForItem(at: path)?.frame {
                grid.scrollToVisible(frame.insetBy(dx: 0, dy: -36))
            }
            window?.makeFirstResponder(grid)
        }

        private typealias Anchor = (group: String, photo: String, offset: CGFloat)

        private func scrollAnchor() -> Anchor? {
            // Display notifications can lag a synchronous scroll by one layout pass.
            let visible = grid.collectionViewLayout?.layoutAttributesForElements(in: grid.visibleRect)
                .filter { $0.representedElementCategory == .item && $0.frame.intersects(grid.visibleRect) } ?? []
            let target = visible.first { attribute in
                guard let path = attribute.indexPath else { return false }
                return groups[path.section].id == focused && grid.selectionIndexPaths.contains(path)
            } ?? visible.first { attribute in
                guard let path = attribute.indexPath else { return false }
                return groups[path.section].id == focused
            } ?? visible.min { $0.frame.minY < $1.frame.minY }
            guard let target, let path = target.indexPath else { return nil }
            let frame = target.frame
            let group = groups[path.section]
            return (group.id, group.items[path.item].id, frame.minY - grid.visibleRect.minY)
        }

        private func restoreScroll(_ anchor: Anchor?) {
            scroll.layoutSubtreeIfNeeded()
            guard let anchor, let section = sections[anchor.group], !groups[section].items.isEmpty else { return }
            let path = occurrences[anchor.photo]?.first { $0.section == section } ?? IndexPath(item: 0, section: section)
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
            if let path = grid.indexPathForItem(at: point) {
                onOpen?(groups[path.section].id)
            } else if let header = grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader)
                .first(where: { $0.frame.contains(point) }) as? GroupHeading {
                onOpen?(header.groupID)
            }
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int { groups.count }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            groups[section].items.count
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
            cell.configure(groups[path.section].items[path.item])
            return cell
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
            guard !restoring, let path = paths.min() else { return }
            let group = groups[path.section].id
            focused = group
            onSelection?(group, Set(selectedGroups().keys))
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) {
            guard !restoring, let path = grid.selectionIndexPaths.min() ?? paths.min() else { return }
            let group = groups[path.section].id
            focused = group
            onSelection?(group, Set(selectedGroups().keys))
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
            cell.preview.image = nil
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
                    cell.preview.image = NSImage(cgImage: result, size: .zero)
                }
            }
        }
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

private final class PhotoCell: NSCollectionViewItem {
    var request = UUID()
    var photoID = ""
    let preview = NSImageView(frame: NSRect(x: 6, y: 48, width: 168, height: 158))
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let badges = NSStackView()

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 180, height: 212))
        view.wantsLayer = true
        view.layer?.cornerRadius = 8
        preview.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(preview)
        name.frame = NSRect(x: 6, y: 24, width: 168, height: 18)
        detail.frame = NSRect(x: 6, y: 6, width: 168, height: 16)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        for label in [name, detail] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingMiddle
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
            badges.widthAnchor.constraint(lessThanOrEqualToConstant: 160)
        ])
    }

    override var isSelected: Bool {
        didSet { view.layer?.borderWidth = isSelected ? 2 : 0 }
    }

    func configure(_ photo: CleanupGridItem) {
        photoID = photo.id
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
        preview.image = nil
        name.stringValue = photo.title
        detail.stringValue = photo.detail
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var labels = [photo.title, photo.detail]
        func badge(_ symbol: String, _ text: String) {
            labels.append(text)
            let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: text)!)
            let label = NSTextField(labelWithString: text)
            label.textColor = .white
            icon.contentTintColor = .white
            label.font = .systemFont(ofSize: 11, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
            let row = NSStackView(views: [icon, label])
            row.spacing = 4
            row.edgeInsets = NSEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)
            row.wantsLayer = true
            row.layer?.cornerRadius = 4
            row.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
            badges.addArrangedSubview(row)
        }
        if photo.locked { badge("lock.fill", L10n.t("cleanup.ui.locked", "已锁定")) }
        if photo.staged { badge("trash", L10n.t("cleanup.ui.pending", "待删除")) }
        if photo.suggested { badge("star.fill", L10n.t("cleanup.ui.suggested", "推荐保留")) }
        let summary = labels.filter { !$0.isEmpty }.joined(separator: ", ")
        view.toolTip = summary
        view.setAccessibilityLabel(summary)
    }
}
