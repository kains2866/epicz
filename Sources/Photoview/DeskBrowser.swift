#if !FLIPIC_PRO
import AppKit

private final class DeskTileView: NSView {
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

private final class DeskTile: NSCollectionViewItem {
    static let reuse = NSUserInterfaceItemIdentifier("deskTile")
    var request: Operation?
    private let matte = ThemeCardView(background: Theme.matteSurface, border: nil, cornerRadius: 7)
    private let preview = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let badgeBox = NSView()
    private let metaLabel = NSTextField(labelWithString: "")

    override var isSelected: Bool {
        didSet { updateSelection() }
    }

    private func updateSelection() {
        view.layer?.borderWidth = isSelected ? 2 : 0
        Theme.paint(view,
                    background: isSelected ? Theme.overlay(0.065) : .clear,
                    border: isSelected ? .controlAccentColor : .clear)
    }

    override func loadView() {
        let cell = DeskTileView()
        cell.wantsLayer = true
        cell.layer?.cornerRadius = 9
        cell.layer?.cornerCurve = .continuous
        cell.onLayout = { [weak self] in self?.layoutContents() }
        view = cell

        matte.layer?.cornerCurve = .continuous
        matte.layer?.masksToBounds = true
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.cornerRadius = 4
        preview.layer?.masksToBounds = true

        nameLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.alignment = .left
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.usesSingleLineMode = true

        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 5
        badgeBox.layer?.cornerCurve = .continuous
        badgeBox.layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.62).cgColor
        badgeBox.isHidden = true

        metaLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        metaLabel.textColor = .white
        metaLabel.alignment = .center
        metaLabel.lineBreakMode = .byClipping
        metaLabel.usesSingleLineMode = true
        badgeBox.addSubview(metaLabel)

        matte.addSubview(preview)
        matte.addSubview(badgeBox)
        for child in [matte, nameLabel] as [NSView] { view.addSubview(child) }
        imageView = preview
        textField = nameLabel
        updateSelection()
        layoutContents()
    }

    func configure(name: String, marked: Bool, stars: Int, toolTip: String) {
        nameLabel.stringValue = name
        var metaParts: [String] = []
        if marked { metaParts.append("✓") }
        if stars > 0 { metaParts.append(String(repeating: "★", count: stars)) }
        metaLabel.stringValue = metaParts.joined(separator: " ")
        badgeBox.isHidden = metaParts.isEmpty
        view.toolTip = toolTip
        layoutContents()
    }

    private func layoutContents() {
        let b = view.bounds
        let pad: CGFloat = 6
        let captionHeight: CGFloat = 16
        let captionGap: CGFloat = 6
        let matteY = pad + captionHeight + captionGap
        let matteHeight = max(24, b.height - matteY - pad)
        matte.frame = NSRect(x: pad, y: matteY, width: max(24, b.width - pad * 2), height: matteHeight)
        preview.frame = matte.bounds

        if !badgeBox.isHidden {
            let textSize = metaLabel.intrinsicContentSize
            let bw = min(matte.bounds.width - 12, ceil(textSize.width) + 10)
            let bh: CGFloat = 17
            badgeBox.frame = NSRect(x: matte.bounds.width - bw - 6, y: matte.bounds.height - bh - 6, width: bw, height: bh)
            metaLabel.frame = NSRect(x: 5, y: floor((bh - ceil(textSize.height)) / 2), width: max(0, bw - 10), height: ceil(textSize.height))
        }

        nameLabel.frame = NSRect(x: pad + 2, y: pad, width: max(0, b.width - pad * 2 - 4), height: captionHeight)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        request?.cancel()
        request = nil
        imageView?.image = nil
        metaLabel.stringValue = ""
        badgeBox.isHidden = true
    }
}

final class DeskBrowser: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    static let headerHeight: CGFloat = 40
    static let footerHeight: CGFloat = 36
    enum Mode: Int, CaseIterable { case grid, gridPreview, filmstrip, single, compare }
    private static let modeOptions: [(symbol: String, title: String)] = [
        ("square.grid.2x2", L10n.t("wb.view.grid", "网格")),
        ("rectangle.split.2x1", L10n.t("wb.view.gridPreview", "网格与预览")),
        ("film", L10n.t("wb.view.filmstrip", "胶片栏")),
        ("photo", L10n.t("wb.view.single", "单张")),
        ("rectangle.split.2x2", L10n.t("wb.view.compare", "对比")),
    ]
    private lazy var modes = GalleryModeSwitch(target: self, action: #selector(selectDeskMode(_:)),
                                               options: Self.modeOptions.map { ($0.symbol, $0.title) })
    private let headerLine = ThemeHairline()
    private let footerLine = ThemeHairline()
    private let splitLine = ThemeCardView(background: Theme.hairline, border: nil, cornerRadius: 0)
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
        Theme.paint(self, background: Theme.windowSurface)
        thumbs.maxConcurrentOperationCount = 2
        images.maxConcurrentOperationCount = 2
        modes.select(index: mode.rawValue, animated: false)
        open.title = L10n.t("menu.open", "打开…")
        open.bezelStyle = .rounded
        open.target = self
        open.action = #selector(openSelection)
        notice.alignment = .center
        notice.textColor = .secondaryLabelColor
        counts.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        counts.textColor = .secondaryLabelColor
        counts.alignment = .center
        counts.lineBreakMode = .byTruncatingTail
        flow.minimumInteritemSpacing = 12
        flow.minimumLineSpacing = 14
        flow.sectionInset = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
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
        splitLine.isHidden = true
        for child in [modes, open, headerLine, footerLine, counts, scroll, preview, splitLine, notice] as [NSView] { addSubview(child) }
        display([], selection: .init(), message: "")
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let header = Self.headerHeight
        let footer = Self.footerHeight
        let modesSize = modes.intrinsicContentSize
        let openSize = open.fittingSize
        let openHeight = max(24, ceil(openSize.height))
        let openWidth = max(68, ceil(openSize.width) + 10)
        modes.frame = NSRect(x: 16, y: floor(h - header + (header - modesSize.height) / 2), width: modesSize.width, height: modesSize.height)
        open.frame = NSRect(x: w - 16 - openWidth, y: floor(h - header + (header - openHeight) / 2), width: openWidth, height: openHeight)
        headerLine.frame = NSRect(x: 0, y: h - header, width: w, height: 1)
        footerLine.frame = NSRect(x: 0, y: footer, width: w, height: 1)
        counts.frame = NSRect(x: 16, y: floor((footer - 16) / 2), width: max(0, w - 32), height: 16)
        let area = NSRect(x: 0, y: footer + 1, width: w, height: max(0, h - header - footer - 1))
        notice.frame = NSRect(x: 28, y: area.midY - 50, width: max(0, area.width - 56), height: 100)
        splitLine.isHidden = true
        switch mode {
        case .grid:
            scroll.frame = area
            updateGridItemSize(for: area.width, compact: false)
        case .gridPreview:
            let leftWidth = floor(area.width * 0.44)
            scroll.frame = NSRect(x: area.minX, y: area.minY, width: leftWidth, height: area.height)
            splitLine.frame = NSRect(x: area.minX + leftWidth, y: area.minY, width: 1, height: area.height)
            splitLine.isHidden = photos.isEmpty
            preview.frame = NSRect(x: area.minX + leftWidth + 1, y: area.minY, width: max(0, area.width - leftWidth - 1), height: area.height)
            updateGridItemSize(for: leftWidth, compact: true)
        case .filmstrip:
            let stripHeight: CGFloat = 136
            scroll.frame = NSRect(x: area.minX, y: area.minY, width: area.width, height: stripHeight)
            splitLine.frame = NSRect(x: area.minX, y: area.minY + stripHeight, width: area.width, height: 1)
            splitLine.isHidden = photos.isEmpty
            preview.frame = NSRect(x: area.minX, y: area.minY + stripHeight + 1, width: area.width, height: max(0, area.height - stripHeight - 1))
        case .single, .compare:
            preview.frame = area
        }
    }

    private func updateGridItemSize(for width: CGFloat, compact: Bool) {
        let insetX: CGFloat = 16
        let spacing: CGFloat = 12
        let avail = max(140, width - insetX * 2)
        let target: CGFloat = compact ? 136 : 168
        let columns = max(2, Int(floor((avail + spacing) / (target + spacing))))
        let tileW = floor((avail - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        let tileH = floor(tileW * 0.85) + 28
        let next = CGSize(width: tileW, height: tileH)
        if flow.itemSize != next {
            flow.itemSize = next
            flow.invalidateLayout()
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
        open.isEnabled = !photos.isEmpty
        for item in Mode.allCases {
            let enabled = !photos.isEmpty && (item != .compare || photos.count >= 2)
            modes.setEnabled(enabled, at: item.rawValue, tip: Self.modeOptions[item.rawValue].title)
        }
        let histogram = Dictionary(grouping: photos, by: \.stars).mapValues(\.count)
        counts.stringValue = photos.isEmpty ? "" : (0...5).map { "\($0)★ \(histogram[$0, default: 0])" }.joined(separator: "   ·   ")
        counts.toolTip = counts.stringValue
        applying = true
        grid.reloadData()
        applying = false
        show(mode == .compare && photos.count < 2 ? .grid : mode)
    }

    @objc private func selectDeskMode(_ sender: NSButton) { show(Mode(rawValue: sender.tag) ?? .grid) }

    func show(_ newMode: Mode) {
        if newMode == .compare && selection.selected.count > 9 {
            modes.select(index: mode.rawValue, animated: false)
            let alert = NSAlert()
            alert.messageText = L10n.f("wb.compareMaxHint", "最多可对比 %d 张照片", 9)
            alert.runModal()
            return
        }
        mode = newMode
        modes.select(index: mode.rawValue, animated: !isHidden && window != nil)
        let strip = mode == .filmstrip
        scroll.isHidden = photos.isEmpty || mode == .single || mode == .compare
        preview.isHidden = photos.isEmpty || mode == .grid
        scroll.hasVerticalScroller = !strip
        scroll.hasHorizontalScroller = strip
        flow.scrollDirection = strip ? .horizontal : .vertical
        if strip {
            flow.sectionInset = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
            flow.minimumInteritemSpacing = 10
            flow.minimumLineSpacing = 10
            flow.itemSize = CGSize(width: 132, height: 112)
        } else {
            flow.sectionInset = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
            flow.minimumInteritemSpacing = 12
            flow.minimumLineSpacing = 14
        }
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
        tile.configure(name: photo.url.lastPathComponent, marked: photo.marked, stars: photo.stars, toolTip: photo.url.path)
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
