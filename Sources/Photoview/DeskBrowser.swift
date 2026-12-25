#if !FLIPIC_PRO
import AppKit

private final class DeskTile: NSCollectionViewItem {
    static let reuse = NSUserInterfaceItemIdentifier("deskTile")
    var request: Operation?
    override var isSelected: Bool {
        didSet {
            view.layer?.borderWidth = isSelected ? 2 : 1
            Theme.paint(view, border: isSelected ? Theme.overlay(0.55) : Theme.hairline)
        }
    }

    override func loadView() {
        let card = ThemeCardView(background: Theme.cardSurface, border: Theme.hairline, cornerRadius: 9)
        view = card
        let matte = ThemeCardView(background: Theme.matteSurface, border: nil, cornerRadius: 6)
        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: "")
        name.font = .systemFont(ofSize: 11, weight: .medium)
        name.alignment = .center
        name.lineBreakMode = .byTruncatingMiddle
        for child in [matte, image, name] as [NSView] { view.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            matte.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6), matte.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            matte.topAnchor.constraint(equalTo: view.topAnchor, constant: 6), matte.bottomAnchor.constraint(equalTo: name.topAnchor, constant: -5),
            image.leadingAnchor.constraint(equalTo: matte.leadingAnchor, constant: 2), image.trailingAnchor.constraint(equalTo: matte.trailingAnchor, constant: -2),
            image.topAnchor.constraint(equalTo: matte.topAnchor, constant: 2), image.bottomAnchor.constraint(equalTo: matte.bottomAnchor, constant: -2),
            name.leadingAnchor.constraint(equalTo: matte.leadingAnchor), name.trailingAnchor.constraint(equalTo: matte.trailingAnchor),
            name.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -5)
        ])
        imageView = image
        textField = name
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        request?.cancel()
        request = nil
        imageView?.image = nil
    }
}

final class DeskBrowser: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    static let headerHeight: CGFloat = 40
    enum Mode: Int, CaseIterable { case grid, gridPreview, filmstrip, single, compare }
    private let modes = NSSegmentedControl()
    private let headerLine = ThemeHairline()
    private let counts = NSTextField(labelWithString: "")
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let open = NSButton()
    private let scroll = NSScrollView()
    private let grid = NSCollectionView()
    private let flow = NSCollectionViewFlowLayout()
    private let preview = CompareView()
    private let thumbs = OperationQueue()
    private let images = OperationQueue()
    private var previewGeneration = UUID()
    lazy var requestPreview: (DeskPhoto, CGFloat, @escaping (CGImage?) -> Void) -> Void = { [images] item, limit, deliver in
        images.addOperation {
            guard item.isCurrent else { return }
            let image = ImageLoader.decodedFull(url: item.url, maxPixel: limit)
            DispatchQueue.main.async { deliver(image) }
        }
    }
    private var shared: ZoomableImageView.ViewState?
    private var photos: [DeskPhoto] = []
    private var urls: [URL] = []
    private var positions: [URL: Int] = [:]
    private var applying = false
    private(set) var mode = Mode.grid
    private(set) var selection = DeskSelection()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        thumbs.maxConcurrentOperationCount = 2
        images.maxConcurrentOperationCount = 2
        let symbols = ["square.grid.2x2", "rectangle.split.2x1", "film", "photo", "rectangle.split.2x2"]
        let titles = [L10n.t("wb.view.grid", "网格"), L10n.t("wb.view.gridPreview", "网格与预览"),
                      L10n.t("wb.view.filmstrip", "胶片栏"), L10n.t("wb.view.single", "单张"), L10n.t("wb.view.compare", "对比")]
        modes.segmentCount = Mode.allCases.count
        for item in Mode.allCases {
            let title = titles[item.rawValue]
            modes.setImage(NSImage(systemSymbolName: symbols[item.rawValue], accessibilityDescription: title), forSegment: item.rawValue)
            modes.setToolTip(title, forSegment: item.rawValue)
            modes.setWidth(38, forSegment: item.rawValue)
        }
        modes.target = self
        modes.action = #selector(selectDeskMode)
        open.title = L10n.t("menu.open", "打开…")
        open.bezelStyle = .rounded
        open.target = self
        open.action = #selector(openSelection)
        notice.alignment = .center
        notice.textColor = .secondaryLabelColor
        counts.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        counts.alignment = .center
        counts.lineBreakMode = .byTruncatingTail
        flow.minimumInteritemSpacing = 6
        flow.minimumLineSpacing = 6
        flow.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        grid.collectionViewLayout = flow
        grid.backgroundColors = [.clear]
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = false
        grid.register(DeskTile.self, forItemWithIdentifier: DeskTile.reuse)
        grid.dataSource = self
        grid.delegate = self
        let click = NSClickGestureRecognizer(target: self, action: #selector(doubleClick(_:)))
        click.numberOfClicksRequired = 2
        grid.addGestureRecognizer(click)
        scroll.drawsBackground = false
        scroll.documentView = grid
        for child in [modes, open, headerLine, counts, scroll, preview, notice] as [NSView] { addSubview(child) }
        display([], selection: .init(), message: "")
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let header = Self.headerHeight
        let modesSize = modes.fittingSize
        let modesHeight = max(24, ceil(modesSize.height))
        let modesWidth = max(196, ceil(modesSize.width))
        let openSize = open.fittingSize
        let openHeight = max(24, ceil(openSize.height))
        let openWidth = max(88, ceil(openSize.width))
        modes.frame = NSRect(x: 16, y: floor(h - header + (header - modesHeight) / 2), width: modesWidth, height: modesHeight)
        open.frame = NSRect(x: w - 16 - openWidth, y: floor(h - header + (header - openHeight) / 2), width: openWidth, height: openHeight)
        headerLine.frame = NSRect(x: 0, y: h - header, width: w, height: 1)
        counts.frame = NSRect(x: 12, y: 8, width: max(0, w - 24), height: 20)
        let area = NSRect(x: 12, y: 34, width: max(0, w - 24), height: max(0, h - header - 42))
        notice.frame = NSRect(x: 28, y: area.midY - 50, width: max(0, area.width - 40), height: 100)
        switch mode {
        case .grid: scroll.frame = area
        case .gridPreview:
            let split = area.divided(atDistance: floor(area.width * 0.44), from: .minXEdge)
            scroll.frame = split.slice
            preview.frame = split.remainder
        case .filmstrip:
            let split = area.divided(atDistance: 144, from: .minYEdge)
            scroll.frame = split.slice
            preview.frame = split.remainder
        case .single, .compare: preview.frame = area
        }
    }

    func display(_ photos: [DeskPhoto], selection: DeskSelection, message: String) {
        thumbs.cancelAllOperations()
        images.cancelAllOperations()
        preview.setPaneCount(0)
        self.photos = photos
        urls = photos.map(\.url)
        positions = Dictionary(uniqueKeysWithValues: urls.enumerated().map { ($1, $0) })
        self.selection = selection
        self.selection.reconcile(urls)
        notice.stringValue = message
        notice.isHidden = !photos.isEmpty
        modes.isEnabled = !photos.isEmpty
        open.isEnabled = !photos.isEmpty
        modes.setEnabled(photos.count >= 2, forSegment: Mode.compare.rawValue)
        let histogram = Dictionary(grouping: photos, by: \.stars).mapValues(\.count)
        counts.stringValue = photos.isEmpty ? "" : (0...5).map { "\($0)★  \(histogram[$0, default: 0])" }.joined(separator: "     ")
        counts.toolTip = counts.stringValue
        applying = true
        grid.reloadData()
        applying = false
        show(mode == .compare && photos.count < 2 ? .grid : mode)
    }

    @objc private func selectDeskMode() { show(Mode(rawValue: modes.selectedSegment) ?? .grid) }

    func show(_ newMode: Mode) {
        if newMode == .compare && selection.selected.count > 9 {
            modes.selectedSegment = mode.rawValue
            let alert = NSAlert()
            alert.messageText = L10n.f("wb.compareMaxHint", "最多可对比 %d 张照片", 9)
            alert.runModal()
            return
        }
        mode = newMode
        modes.selectedSegment = mode.rawValue
        let strip = mode == .filmstrip
        scroll.isHidden = photos.isEmpty || mode == .single || mode == .compare
        preview.isHidden = photos.isEmpty || mode == .grid
        scroll.hasVerticalScroller = !strip
        scroll.hasHorizontalScroller = strip
        flow.scrollDirection = strip ? .horizontal : .vertical
        flow.itemSize = strip ? CGSize(width: 132, height: 112) : CGSize(width: 148, height: 144)
        grid.autoresizingMask = strip ? [.height] : [.width]
        needsLayout = true
        layoutSubtreeIfNeeded()
        flow.invalidateLayout()
        syncSelection()
        updatePreview()
    }

    private func syncSelection() {
        applying = true
        defer { applying = false }
        grid.selectionIndexPaths = Set(selection.selected.compactMap { positions[$0].map { IndexPath(item: $0, section: 0) } })
        if !scroll.isHidden, let focus = selection.focus, let index = positions[focus] {
            grid.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: mode == .filmstrip ? .centeredHorizontally : .nearestVerticalEdge)
        }
    }

    private func updatePreview() {
        let generation = UUID()
        previewGeneration = generation
        images.cancelAllOperations()
        shared = nil
        preview.setPaneCount(0)
        guard !preview.isHidden, let focus = selection.focus else { return }
        let targets = mode == .compare ? selection.comparison(in: urls) : [focus]
        preview.setPaneCount(targets.count)
        for (pane, url) in zip(preview.panes, targets) {
            guard let index = positions[url] else { continue }
            let item = photos[index]
            pane.url = url
            pane.isActive = mode == .compare && url == focus
            pane.setInfo(position: index + 1, total: photos.count, name: url.lastPathComponent, rating: item.stars, marked: item.marked, status: nil)
            pane.imageView.onNavigate = { [weak self] in self?.navigate($0) }
            pane.imageView.onEscape = { [weak self] in self?.show(.grid) }
            pane.imageView.onMouseDown = { [weak self] in self?.activate(url) }
            pane.imageView.onViewChange = { [weak self, weak pane] state, animated in
                guard let self, let pane, self.mode == .compare,
                      self.accepts(pane, url: url, generation: generation) else { return }
                self.preview.synchronize(from: pane, state: state, animated: animated, shared: &self.shared, adjustOnly: NSEvent.modifierFlags.contains(.option))
            }
            let limit: CGFloat = targets.count > 2 ? 1600 : 3072
            let total = photos.count
            requestPreview(item, limit) { [weak pane, weak self] image in
                guard let pane, let self, self.accepts(pane, url: url, generation: generation), item.isCurrent else { return }
                pane.imageView.set(image: image, resetToFit: true, isNew: true)
                if let shared = self.shared { pane.imageView.applyViewState(pane.placed(shared)) }
                if image == nil {
                    pane.setInfo(position: index + 1, total: total, name: url.lastPathComponent, rating: item.stars, marked: item.marked, status: "⚠︎")
                }
            }
        }
        if scroll.isHidden { window?.makeFirstResponder(preview.panes.first?.imageView) }
    }

    private func accepts(_ pane: ComparePane, url: URL, generation: UUID) -> Bool {
        previewGeneration == generation && pane.url == url && preview.panes.contains(pane)
    }

    private func activate(_ url: URL) {
        guard mode == .compare else { return }
        selection.selected = Set(preview.panes.compactMap(\.url))
        selection.focus = url
        for pane in preview.panes { pane.isActive = pane.url == url }
    }

    func navigate(_ delta: Int) {
        guard let focus = selection.focus, let index = positions[focus] else { return }
        if mode == .compare {
            let targets = preview.panes.compactMap(\.url)
            guard let active = targets.firstIndex(of: focus) else { return }
            activate(targets[min(max(0, active + delta), targets.count - 1)])
        } else {
            let next = urls[min(max(0, index + delta), urls.count - 1)]
            selection = DeskSelection(selected: [next], focus: next)
            syncSelection()
            updatePreview()
        }
    }

    @objc private func doubleClick(_ sender: NSClickGestureRecognizer) {
        guard let path = grid.indexPathForItem(at: sender.location(in: grid)), urls.indices.contains(path.item) else { return }
        selection = DeskSelection(selected: [urls[path.item]], focus: urls[path.item])
        show(.single)
    }

    @objc private func openSelection() {
        guard let focus = selection.focus else { return }
        let files = [focus] + urls.filter { selection.selected.contains($0) && $0 != focus }
        guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) && !ViewerWindowController.isPhotosPackage($0) }) else {
            NSAlert(error: CocoaError(.fileReadNoSuchFile)).runModal(); return
        }
        (NSApp.delegate as? AppDelegate)?.newViewerWindow().open(urls: files)
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { photos.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let tile = collectionView.makeItem(withIdentifier: DeskTile.reuse, for: indexPath) as! DeskTile
        let photo = photos[indexPath.item]
        _ = tile.view
        tile.textField?.stringValue = (photo.marked ? "✓ " : "") + photo.url.lastPathComponent + "  " + String(repeating: "★", count: photo.stars)
        tile.view.toolTip = photo.url.path
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak tile, weak operation] in
            guard photo.isCurrent, let image = ImageLoader.renderThumbnail(url: photo.url, maxPixel: 320, allowEmbedded: true),
                  photo.isCurrent else { return }
            DispatchQueue.main.async {
                guard let tile, let operation, tile.request === operation, !operation.isCancelled else { return }
                tile.imageView?.image = NSImage(cgImage: image, size: .zero)
            }
        }
        tile.request = operation
        thumbs.addOperation(operation)
        return tile
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { changed(added: indexPaths) }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { changed(added: []) }

    private func changed(added: Set<IndexPath>) {
        guard !applying, !scroll.isHidden else { return }
        let selected = Set(grid.selectionIndexPaths.compactMap { urls.indices.contains($0.item) ? urls[$0.item] : nil })
        guard !selected.isEmpty else { return }
        selection.selected = selected
        if let item = added.sorted().last?.item, urls.indices.contains(item) { selection.focus = urls[item] }
        selection.reconcile(urls)
        updatePreview()
    }
}
#endif
