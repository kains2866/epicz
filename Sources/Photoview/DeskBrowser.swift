#if !FLIPIC_PRO
import AppKit
import Photos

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
    var phRequestID: PHImageRequestID = PHInvalidImageRequestID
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

    func configure(name: String, marked: Bool, favorite: Bool, stars: Int, toolTip: String) {
        nameLabel.stringValue = name
        var metaParts: [String] = []
        if marked { metaParts.append("✓") }
        if favorite { metaParts.append("♥") }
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
        if phRequestID != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(phRequestID)
            phRequestID = PHInvalidImageRequestID
        }
        imageView?.image = nil
        metaLabel.stringValue = ""
        badgeBox.isHidden = true
    }
}

private final class DeskCollectionView: NSCollectionView {
    var onKeyAction: ((NSEvent) -> Bool)?
    var onContextMenu: (() -> NSMenu?)?

    override func keyDown(with event: NSEvent) {
        if onKeyAction?(event) == true { return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let indexPath = indexPathForItem(at: point), !selectionIndexPaths.contains(indexPath) {
            selectionIndexPaths = [indexPath]
            delegate?.collectionView?(self, didSelectItemsAt: [indexPath])
        }
        return onContextMenu?() ?? super.menu(for: event)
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
    private let markButton = ToolbarButton()
    private let favoriteButton = ToolbarButton()
    private let ratingPopup = NSPopUpButton()
    private let workflowButton = NSButton()
    private let runWorkflowButton = ToolbarButton()
    private let headerLine = ThemeHairline()
    private let footerLine = ThemeHairline()
    private let splitLine = ThemeCardView(background: Theme.hairline, border: nil, cornerRadius: 0)
    private let counts = NSTextField(labelWithString: "")
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let open = NSButton()
    private let scroll = NSScrollView()
    private let grid = DeskCollectionView()
    private let flow = NSCollectionViewFlowLayout()
    private let preview = CompareView()
    private let thumbs = OperationQueue()
    private let images = OperationQueue()
    private var previewGeneration = UUID()
    private var displayGeneration = UUID()

    var onPhotosChanged: (([DeskPhoto]) -> Void)?
    var onOpenWorkflowMenu: ((NSView) -> Void)?
    var onRunWorkflow: (() -> Void)?

    lazy var requestPreview: (DeskPhoto, CGFloat, @escaping (CGImage?) -> Void) -> Void = { [images] item, limit, deliver in
        if let assetID = item.assetIdentifier {
            Self.loadPhotoKitImage(assetIdentifier: assetID, maxPixel: limit, deliver: deliver)
            return
        }
        images.addOperation {
            guard item.isCurrent else { return }
            let image = ImageLoader.decodedFull(url: item.url, maxPixel: limit)
            DispatchQueue.main.async { deliver(image) }
        }
    }
    private var shared: ZoomableImageView.ViewState?
    private(set) var photos: [DeskPhoto] = []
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

        configureCullControls()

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
        grid.onKeyAction = { [weak self] event in self?.handleCullKey(event) ?? false }
        grid.onContextMenu = { [weak self] in self?.buildContextMenu() }
        let click = NSClickGestureRecognizer(target: self, action: #selector(doubleClick(_:)))
        click.numberOfClicksRequired = 2
        grid.addGestureRecognizer(click)
        scroll.drawsBackground = false
        scroll.documentView = grid
        splitLine.isHidden = true
        for child in [modes, markButton, favoriteButton, ratingPopup, workflowButton, runWorkflowButton,
                      open, headerLine, footerLine, counts, scroll, preview, splitLine, notice] as [NSView] {
            addSubview(child)
        }
        display([], selection: .init(), message: "")
    }

    required init?(coder: NSCoder) { nil }

    private func configureCullControls() {
        markButton.isBordered = false
        markButton.imagePosition = .imageOnly
        markButton.layer?.cornerRadius = 6
        markButton.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: L10n.t("menu.mark", "标记这张"))?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        markButton.toolTip = L10n.t("wb.cull.markTip", "标记 / 取消标记 (P)")
        markButton.target = self
        markButton.action = #selector(toggleMarkAction(_:))

        favoriteButton.isBordered = false
        favoriteButton.imagePosition = .imageOnly
        favoriteButton.layer?.cornerRadius = 6
        favoriteButton.image = NSImage(systemSymbolName: "heart", accessibilityDescription: L10n.t("menu.favorite", "收藏"))?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        favoriteButton.toolTip = L10n.t("wb.cull.favoriteTip", "收藏 / 取消收藏 (F)")
        favoriteButton.target = self
        favoriteButton.action = #selector(toggleFavoriteAction(_:))

        ratingPopup.controlSize = .small
        ratingPopup.font = .systemFont(ofSize: 11.5)
        ratingPopup.addItems(withTitles: ["☆", "★", "★★", "★★★", "★★★★", "★★★★★"])
        ratingPopup.toolTip = L10n.t("wb.cull.ratingTip", "设置星级 (0–5)")
        ratingPopup.target = self
        ratingPopup.action = #selector(ratingPopupChanged(_:))

        workflowButton.title = L10n.t("wf.button", "工作流 ▾")
        workflowButton.bezelStyle = .rounded
        workflowButton.controlSize = .small
        workflowButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        workflowButton.target = self
        workflowButton.action = #selector(workflowButtonClicked(_:))

        runWorkflowButton.isBordered = false
        runWorkflowButton.imagePosition = .imageOnly
        runWorkflowButton.layer?.cornerRadius = 6
        runWorkflowButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: L10n.t("wf.run", "运行工作流"))?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        runWorkflowButton.contentTintColor = .controlAccentColor
        runWorkflowButton.toolTip = L10n.t("wf.runTip", "运行当前项目绑定的工作流预设")
        runWorkflowButton.target = self
        runWorkflowButton.action = #selector(runWorkflowClicked(_:))
    }

    func setWorkflowTitle(_ title: String?) {
        if let title, !title.isEmpty {
            let short = title.count > 12 ? String(title.prefix(11)) + "…" : title
            workflowButton.title = short + " ▾"
            workflowButton.toolTip = title
        } else {
            workflowButton.title = L10n.t("wf.button", "工作流 ▾")
            workflowButton.toolTip = L10n.t("wf.selectTip", "选择或管理工作流预设")
        }
        needsLayout = true
    }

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

        // Compact culling & workflow tools centered between mode switch and Open button
        let cy = floor(h - header / 2)
        var x = modes.frame.maxX + 12
        markButton.frame = NSRect(x: x, y: cy - 12, width: 24, height: 24)
        x += 26
        favoriteButton.frame = NSRect(x: x, y: cy - 12, width: 24, height: 24)
        x += 28
        let ratingW: CGFloat = 64
        ratingPopup.frame = NSRect(x: x, y: cy - 11, width: ratingW, height: 22)

        let runW: CGFloat = 24
        let runX = open.frame.minX - 10 - runW
        runWorkflowButton.frame = NSRect(x: runX, y: cy - 12, width: runW, height: 24)
        let wfFit = ceil(workflowButton.fittingSize.width) + 6
        let maxWfW = max(72, runX - (ratingPopup.frame.maxX + 14))
        let wfW = min(max(72, wfFit), min(150, maxWfW))
        workflowButton.frame = NSRect(x: runX - 4 - wfW, y: cy - 11, width: wfW, height: 22)
        let tight = workflowButton.frame.minX < ratingPopup.frame.maxX + 6
        workflowButton.isHidden = tight
        runWorkflowButton.isHidden = tight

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
        displayGeneration = UUID()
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
        updateFooterCounts()
        updateCullControlStates()
        applying = true
        grid.reloadData()
        applying = false
        show(mode == .compare && photos.count < 2 ? .grid : mode)
    }

    private func updateFooterCounts() {
        let histogram = Dictionary(grouping: photos, by: \.stars).mapValues(\.count)
        let favCount = photos.filter(\.favorite).count
        let markCount = photos.filter(\.marked).count
        if photos.isEmpty {
            counts.stringValue = ""
        } else {
            let starParts = (0...5).map { "\($0)★ \(histogram[$0, default: 0])" }
            counts.stringValue = (["✓ \(markCount)", "♥ \(favCount)"] + starParts).joined(separator: "  ·  ")
        }
        counts.toolTip = counts.stringValue
    }

    private func selectedPhotos() -> [DeskPhoto] {
        let ordered = urls.filter(selection.selected.contains)
        if !ordered.isEmpty {
            return ordered.compactMap { positions[$0].map { photos[$0] } }
        }
        if let focus = selection.focus, let idx = positions[focus] {
            return [photos[idx]]
        }
        return []
    }

    private func updateCullControlStates() {
        let targets = selectedPhotos()
        let enabled = !targets.isEmpty
        markButton.isEnabled = enabled
        favoriteButton.isEnabled = enabled
        ratingPopup.isEnabled = enabled
        workflowButton.isEnabled = !photos.isEmpty
        runWorkflowButton.isEnabled = !photos.isEmpty

        let allMarked = enabled && targets.allSatisfy(\.marked)
        markButton.image = NSImage(systemSymbolName: allMarked ? "checkmark.circle.fill" : "checkmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        markButton.contentTintColor = allMarked ? ViewerViewController.markColor : .secondaryLabelColor

        let allFav = enabled && targets.allSatisfy(\.favorite)
        favoriteButton.image = NSImage(systemSymbolName: allFav ? "heart.fill" : "heart", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        favoriteButton.contentTintColor = allFav ? .systemRed : .secondaryLabelColor

        let focusStars = selection.focus.flatMap { positions[$0] }.map { photos[$0].stars } ?? 0
        ratingPopup.selectItem(at: min(max(focusStars, 0), 5))
    }

    // MARK: - Direct Culling Actions

    override func keyDown(with event: NSEvent) {
        if handleCullKey(event) { return }
        super.keyDown(with: event)
    }

    private func handleCullKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        guard mods.isEmpty, let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else { return false }
        switch chars {
        case "p":
            toggleMarkAction(nil)
            return true
        case "f":
            toggleFavoriteAction(nil)
            return true
        case "0", "1", "2", "3", "4", "5":
            if let value = Int(chars) { applyStars(value) }
            return true
        default:
            return false
        }
    }

    @objc private func toggleMarkAction(_ sender: Any?) {
        let targets = selectedPhotos()
        guard !targets.isEmpty else { return }
        let next = !targets.allSatisfy(\.marked)
        let gen = displayGeneration
        DeskPhotoMutation.setMarked(next, photos: targets) { [weak self] ok in
            guard let self, self.displayGeneration == gen else { return }
            self.applyPhotoUpdates(for: ok) { $0.marked = next }
        }
    }

    @objc private func toggleFavoriteAction(_ sender: Any?) {
        let targets = selectedPhotos()
        guard !targets.isEmpty else { return }
        let next = !targets.allSatisfy(\.favorite)
        let gen = displayGeneration
        DeskPhotoMutation.setFavorite(next, photos: targets) { [weak self] ok in
            guard let self, self.displayGeneration == gen else { return }
            self.applyPhotoUpdates(for: ok) { $0.favorite = next }
        }
    }

    @objc private func ratingPopupChanged(_ sender: NSPopUpButton) {
        applyStars(sender.indexOfSelectedItem)
    }

    @objc private func setRatingMenuItem(_ sender: NSMenuItem) {
        applyStars(sender.tag)
    }

    private func applyStars(_ rating: Int) {
        let targets = selectedPhotos()
        guard !targets.isEmpty else { return }
        let clamped = min(max(rating, 0), 5)
        let gen = displayGeneration
        DeskPhotoMutation.setStars(clamped, photos: targets) { [weak self] ok in
            guard let self, self.displayGeneration == gen else { return }
            self.applyPhotoUpdates(for: ok) { $0.stars = clamped }
        }
    }

    private func applyPhotoUpdates(for urls: Set<URL>, mutate: (inout DeskPhoto) -> Void) {
        guard !urls.isEmpty else { return }
        var changedIndices = Set<IndexPath>()
        for url in urls {
            guard let idx = positions[url] else { continue }
            mutate(&photos[idx])
            changedIndices.insert(IndexPath(item: idx, section: 0))
        }
        guard !changedIndices.isEmpty else { return }
        for path in changedIndices {
            if let tile = grid.item(at: path) as? DeskTile {
                let p = photos[path.item]
                tile.configure(name: p.displayName, marked: p.marked, favorite: p.favorite, stars: p.stars, toolTip: p.isPhotosAsset ? p.displayName : p.url.path)
            }
        }
        for pane in preview.panes {
            guard let u = pane.url, let idx = positions[u] else { continue }
            let item = photos[idx]
            pane.setInfo(position: idx + 1, total: photos.count, name: item.displayName, rating: item.stars, marked: item.marked, status: item.favorite ? "♥" : nil)
        }
        updateFooterCounts()
        updateCullControlStates()
        onPhotosChanged?(photos)
    }

    private func buildContextMenu() -> NSMenu? {
        let targets = selectedPhotos()
        guard !targets.isEmpty else { return nil }
        let menu = NSMenu()
        let allMarked = targets.allSatisfy(\.marked)
        let markItem = NSMenuItem(
            title: allMarked ? L10n.t("wb.cull.unmark", "取消标记 (P)") : L10n.t("wb.cull.mark", "标记选中照片 (P)"),
            action: #selector(toggleMarkAction(_:)), keyEquivalent: ""
        )
        markItem.target = self
        menu.addItem(markItem)

        let allFav = targets.allSatisfy(\.favorite)
        let favItem = NSMenuItem(
            title: allFav ? L10n.t("wb.cull.unfavorite", "取消收藏 (F)") : L10n.t("wb.cull.favorite", "收藏选中照片 (F)"),
            action: #selector(toggleFavoriteAction(_:)), keyEquivalent: ""
        )
        favItem.target = self
        menu.addItem(favItem)

        menu.addItem(.separator())
        let ratingSub = NSMenu()
        for s in stride(from: 5, through: 1, by: -1) {
            let item = NSMenuItem(title: Rating.stars(s), action: #selector(setRatingMenuItem(_:)), keyEquivalent: "")
            item.tag = s
            item.target = self
            ratingSub.addItem(item)
        }
        ratingSub.addItem(.separator())
        let clear = NSMenuItem(title: L10n.t("rating.none", "未评分"), action: #selector(setRatingMenuItem(_:)), keyEquivalent: "")
        clear.tag = 0
        clear.target = self
        ratingSub.addItem(clear)
        let ratingRoot = NSMenuItem(title: L10n.t("menu.rating", "评分"), action: nil, keyEquivalent: "")
        ratingRoot.submenu = ratingSub
        menu.addItem(ratingRoot)

        menu.addItem(.separator())
        let openItem = NSMenuItem(title: L10n.t("menu.open", "打开…"), action: #selector(openSelection), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        return menu
    }

    @objc private func workflowButtonClicked(_ sender: NSButton) {
        onOpenWorkflowMenu?(sender)
    }

    @objc private func runWorkflowClicked(_ sender: Any?) {
        onRunWorkflow?()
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
        updateCullControlStates()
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
            pane.setInfo(position: index + 1, total: photos.count, name: item.displayName, rating: item.stars, marked: item.marked, status: item.favorite ? "♥" : nil)
            pane.imageView.onNavigate = { [weak self] in self?.navigate($0) }
            pane.imageView.onEscape = { [weak self] in self?.show(.grid) }
            pane.imageView.onMouseDown = { [weak self] in self?.activate(url) }
            pane.imageView.onCommand = { [weak self] action in
                guard let self else { return }
                switch action {
                case .mark: self.toggleMarkAction(nil)
                case .rate0: self.applyStars(0)
                case .rate1: self.applyStars(1)
                case .rate2: self.applyStars(2)
                case .rate3: self.applyStars(3)
                case .rate4: self.applyStars(4)
                case .rate5: self.applyStars(5)
                default: break
                }
            }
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
                    pane.setInfo(position: index + 1, total: total, name: item.displayName, rating: item.stars, marked: item.marked, status: "⚠︎")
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
        updateCullControlStates()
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
        if let idx = positions[focus], photos[idx].isPhotosAsset {
            (NSApp.delegate as? AppDelegate)?.openSystemPhotoLibrary(nil)
            return
        }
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
        tile.configure(name: photo.displayName, marked: photo.marked, favorite: photo.favorite, stars: photo.stars,
                       toolTip: photo.isPhotosAsset ? photo.displayName : photo.url.path)

        if let assetID = photo.assetIdentifier {
            tile.phRequestID = Self.loadPhotoKitThumbnail(assetIdentifier: assetID, maxPixel: 320) { [weak tile] image in
                guard let tile, let image else { return }
                tile.imageView?.image = image
            }
            return tile
        }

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
        updateCullControlStates()
        updatePreview()
    }

    // MARK: - PhotoKit Helpers

    private static func loadPhotoKitThumbnail(assetIdentifier: String, maxPixel: CGFloat, deliver: @escaping @MainActor (NSImage?) -> Void) -> PHImageRequestID {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject else {
            return PHInvalidImageRequestID
        }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .opportunistic
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = false
        return PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: maxPixel, height: maxPixel),
            contentMode: .aspectFill,
            options: opts
        ) { image, _ in
            DispatchQueue.main.async { deliver(image) }
        }
    }

    private static func loadPhotoKitImage(assetIdentifier: String, maxPixel: CGFloat, deliver: @escaping @MainActor (CGImage?) -> Void) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject else {
            DispatchQueue.main.async { deliver(nil) }
            return
        }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = false
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: maxPixel, height: maxPixel),
            contentMode: .aspectFit,
            options: opts
        ) { image, _ in
            let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            DispatchQueue.main.async { deliver(cg) }
        }
    }
}
#endif
