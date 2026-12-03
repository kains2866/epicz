import AppKit
import Photos

final class SystemPhotoLibraryViewController: NSViewController, NSMenuItemValidation {
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onAccessLost: ((LibraryPermission) -> Void)?

    private let editing: LibraryEditingProviding
    let details: LibraryDetailsProviding
    lazy var clipboard = LibraryPhotoClipboard(canvas: canvas)
    private lazy var tools = SystemPhotoLibraryToolsView(target: self)
    private let detailsLabel = NSTextField(wrappingLabelWithString: "")
    private var sort = LibrarySortOrder()
    private let nameSortProgress = NSProgressIndicator()
    private var showsInfo = false
    private var detailsGeneration = 0
    private var flashGeneration = 0
    private var cancelDetails: (() -> Void)?
    private var shareGeneration = 0
    private var shareBusy = false
    private var cancelShare: (() -> Void)?
    var presentShare: (URL, NSView, @escaping () -> Void) -> () -> Void = LibrarySharePresentation.present
    private let browser = NSView()
    private let editButton = NSButton()
    private var editor: SystemPhotoLibraryEditView?
    var isEditingLibraryPhoto: Bool { editor != nil }
    var protectsEditDraft: Bool { editor?.protectsDraft == true }
    let source: SystemLibraryProviding
    private let canvas = ZoomableImageView()
    private let strip = FilmstripView()
    private let albums = NSPopUpButton()
    private let position = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let notice = NSStackView()
    private lazy var thumbnails = SystemPhotoLibraryFilmstrip(strip: strip, source: source)
    private var stripHeight: NSLayoutConstraint!

    lazy var searchController = LibrarySearchController(
        engine: LibrarySearchEngine(analyzer: { [weak self] item, mode in
            await self?.searchAnalysis(item, mode: mode) ?? nil
        }),
        onResults: { [weak self] in self?.applySearchResults($0) },
        onClear: { [weak self] in self?.restoreSearchScope() },
        onNoResults: { },
        onError: { [weak self] _ in
            self?.flashMessage(L10n.t("photoSearch.error", "无法搜索照片"))
        }
    )
    private struct SearchRestore {
        let assets: LibraryAssets
        let selection: LibraryFilmstripSelection
        let selected: LibraryImageItem?
        let index: Int
        let paused: Status?
        let viewState: ZoomableImageView.ViewState
    }
    private var searchRemembered: SearchRestore?
    private var pendingViewState: (item: LibraryImageItem, state: ZoomableImageView.ViewState)?

    private var albumID: String?
    private var assets: LibraryAssets?
    private var selected: LibraryImageItem?
    private var selection = LibraryFilmstripSelection()
    private(set) var filmstripMenuTarget: LibraryMenuTarget? {
        didSet { clipboard.invalidate(oldValue) }
    }
    var contextAsset: LibraryImageItem? { selectionAvailable ? filmstripMenuTarget?.item : nil }
    // Consumers capture these IDs before beginning work, then revalidate the asset when reading it.
    var orderedSelectionIDs: [String] { selectionAvailable ? selection.orderedIDs : [] }
    var displayedAsset: LibraryImageItem? { selectionAvailable ? selected : nil }
    private var selectionAvailable: Bool { libraryToolsAvailable && !validatingCopySelection && assets != nil }
    private var index = 0
    private var restoreSelection: (id: String, index: Int, paused: Status?, localOnly: Bool)?
    private var loadGeneration = 0
    private var scopeLoadPending = false
    private var imageGeneration = 0
    private var request: Int32?
    private var keepsDisplayLocal = false
    private var stopped = false
    private var validatingCopySelection = false {
        didSet { clipboard.liveText?.suspendSelection(validatingCopySelection) }
    }

    private enum Status {
        case ready, loading, empty, cloud, downloading(Int), failure(network: Bool)

        var awaitingAction: Status? {
            switch self {
            case .cloud, .failure: return self
            default: return nil
            }
        }
    }
    private var status = Status.loading

    convenience init(source: SystemLibraryProviding) {
        self.init(source: source, editing: SystemPhotoLibraryEditing(), details: SystemPhotoLibraryDetails())
    }

    convenience init(source: SystemLibraryProviding, editing: LibraryEditingProviding) {
        self.init(source: source, editing: editing, details: SystemPhotoLibraryDetails())
    }

    convenience init(source: SystemLibraryProviding, details: LibraryDetailsProviding) {
        self.init(source: source, editing: SystemPhotoLibraryEditing(), details: details)
    }

    init(source: SystemLibraryProviding, editing: LibraryEditingProviding, details: LibraryDetailsProviding) {
        self.details = details
        self.editing = editing
        self.source = source
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 850, height: 600))
        browser.frame = view.bounds
        browser.autoresizingMask = [.width, .height]
        view.addSubview(browser)
        editButton.identifier = NSUserInterfaceItemIdentifier("menu.edit")
        editButton.title = L10n.t("menu.edit", "编辑")
        editButton.bezelStyle = .rounded
        editButton.target = self
        editButton.action = #selector(beginEdit)
        editButton.isEnabled = false
        albums.target = self
        albums.action = #selector(changeAlbum(_:))
        albums.setAccessibilityLabel(L10n.t("photoLibrary.albums", "相簿"))
        albums.cell?.lineBreakMode = .byTruncatingTail
        nameSortProgress.identifier = NSUserInterfaceItemIdentifier("photoLibrary.nameSortProgress")
        nameSortProgress.style = .spinning
        nameSortProgress.controlSize = .small
        nameSortProgress.isIndeterminate = true
        nameSortProgress.isHidden = true
        nameSortProgress.setAccessibilityLabel(SortKey.name.title + " · " + L10n.t("photoLibrary.loading", "正在载入…"))
        tools.insertArrangedSubview(nameSortProgress, at: 0)
        position.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        position.textColor = .secondaryLabelColor
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        message.textColor = .white
        message.alignment = .center
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(statusAction(_:))
        notice.orientation = .vertical
        notice.alignment = .centerX
        notice.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        notice.wantsLayer = true
        notice.layer?.cornerRadius = 6
        notice.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        notice.addArrangedSubview(message)
        notice.addArrangedSubview(button)
        detailsLabel.identifier = NSUserInterfaceItemIdentifier("photoLibrary.details")
        detailsLabel.textColor = .white
        detailsLabel.drawsBackground = true
        detailsLabel.backgroundColor = NSColor.black.withAlphaComponent(0.82)
        detailsLabel.lineBreakMode = .byTruncatingTail
        detailsLabel.isHidden = true
        albums.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [canvas, strip, albums, position, tools, editButton, detailsLabel, notice] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            browser.addSubview(child)
        }
        stripHeight = strip.heightAnchor.constraint(equalToConstant: FilmstripView.stripHeight)
        NSLayoutConstraint.activate([
            albums.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            albums.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            albums.trailingAnchor.constraint(lessThanOrEqualTo: position.leadingAnchor, constant: -8),
            position.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            position.trailingAnchor.constraint(equalTo: tools.leadingAnchor, constant: -8),
            tools.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: -8),
            tools.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            detailsLabel.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 8),
            detailsLabel.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 8),
            detailsLabel.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -16),
            editButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            editButton.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            canvas.topAnchor.constraint(equalTo: albums.bottomAnchor, constant: 6),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: strip.topAnchor),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stripHeight,
            notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            notice.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -16),
        ])
        updateToolButtons()
        populateMenu([])
        show(.loading)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard !stopped else { return }
        configureInput()
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        guard hasAccess() else { return }
        source.observe { [weak self] in
            guard let self else { return }
            self.filmstripMenuTarget = nil
            self.validatingCopySelection = true
            self.clipboard.cancel()
            self.reload()
        }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateToolButtons()
        focusCanvas()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        clipboard.cancel()
        cancelSharing()
    }

    private func focusCanvas() {
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard editor == nil, let selected, hasAccess() else { return }
        closeReview()
        let draft = SystemPhotoLibraryEditView(item: selected, provider: editing)
        editor = draft
        filmstripMenuTarget = nil
        showsInfo = false
        resetToolRequests()
        draft.checkAccess = { [weak self] in self?.hasAccess() == true }
        let paused = status.awaitingAction
        draft.onFinish = { [weak self] in
            guard let self else { return }
            self.dismissEdit()
            self.refreshScope(restoring: (selected.id, paused))
        }
        cancelImage()
        canvas.set(image: nil, resetToFit: true, isNew: true)
        browser.isHidden = true
        draft.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(draft)
        NSLayoutConstraint.activate([
            draft.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            draft.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            draft.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            draft.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        draft.prepare()
    }

    private func dismissEdit() {
        guard let draft = editor else { return }
        editor = nil
        draft.stop()
        draft.removeFromSuperview()
        browser.isHidden = false
        focusCanvas()
    }

    private func configureInput() {
        canvas.onNavigate = { [weak self] in self?.navigate($0, bounce: true) }
        canvas.onMouseWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        canvas.onFirst = { [weak self] in self?.goFirst(nil) }
        canvas.onLast = { [weak self] in self?.goLast(nil) }
        canvas.onToggleFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        canvas.onToggleFullscreen = { [weak self] in self?.view.window?.toggleFullScreen(nil) }
        clipboard.configure()
        canvas.onMouseDown = { [weak self] in
            self?.clipboard.liveText?.clearSelection()
            self?.focusCanvas()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(copyWindowResigned(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        canvas.onToggleInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        canvas.onEscape = { [weak self] in
            guard let self else { return }
            if self.reviewView != nil { self.closeReview(); return }
            if self.searchController.isMounted {
                if !self.searchController.handleEscape() { self.searchController.close() }
                return
            }
            if self.selection.members.count > 1 { self.select(self.index) }
            else if self.showsInfo { self.toggleInfoPanel(nil) }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .copyText: self?.copyAllText(nil)
            case .photoSearch: self?.showLibraryPhotoSearch(nil)
            default: break
            }
        }
        canvas.onKeyIntercept = { event in
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share, .copyText, .photoSearch:
                return false
            default:
                return true
            }
        }
        thumbnails.onNativeSelection = { [weak self] paths, preferred in
            guard let self, self.selectionAvailable, let assets = self.assets else { return }
            self.filmstripMenuTarget = nil
            let next = self.selection.adopt(paths, preferred: preferred, displayed: self.index, in: assets)
            self.display(next, in: assets)
        }
        thumbnails.onPermissionChanged = { [weak self] in _ = self?.hasAccess() }
        strip.onWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        strip.collectionView.onClick = { [weak self] index, modifiers in
            self?.select(index, modifiers: modifiers)
            self?.focusCanvas()
        }
        strip.collectionView.onBlankClick = { [weak self] in
            guard let self else { return }
            self.filmstripMenuTarget = nil
            if self.selection.members.count > 1 { self.select(self.index) }
            self.focusCanvas()
        }
        strip.collectionView.onSelectAll = { [weak self] in self?.selectAll(nil) }
        strip.collectionView.onContextMenu = { [weak self] index in
            guard let self, self.selectionAvailable, let assets = self.assets, (0..<assets.count).contains(index) else { return nil }
            if self.selection.members[index] == nil { self.select(index) }
            self.focusCanvas()
            let target = LibraryMenuTarget(assets.item(at: index))
            self.filmstripMenuTarget = target
            return self.copyMenu(for: target.item, target: target)
        }
    }

    @objc private func didBecomeActive() { refreshScope() }

    private func refreshScope(restoring pause: (id: String, status: Status?)? = nil) {
        guard hasAccess() else { return }
        // PhotoKit can narrow the accessible set without changing the mapped permission.
        clearSnapshot(rememberSelection: true)
        if let pause, restoreSelection?.id == pause.id { restoreSelection?.paused = pause.status }
        populateMenu([])
        show(.loading)
        reload()
    }

    private func hasAccess() -> Bool {
        guard !stopped else { return false }
        let permission = source.permission
        guard permission == .allowed else {
            stop()
            onAccessLost?(permission)
            return false
        }
        return true
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        closeReview()
        searchController.close()
        dismissEdit()
        NotificationCenter.default.removeObserver(self)
        if isViewLoaded {
            showNameSortProgress(false)
            clearSnapshot()
            albums.removeAllItems()
            show(.ready)
        }
        source.stop()
    }

    @objc func openFolderPanel(_ sender: Any?) { if editor == nil { onOpen?() } }

    @objc func closePhotosOrWindow(_ sender: Any?) { if !protectsEditDraft { onClose?() } }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let available = libraryToolsAvailable
        switch menuItem.action {
        case #selector(showPhotoReview(_:)):
            return libraryToolsAvailable && !scopeLoadPending && (assets?.count ?? 0) > 0
        case #selector(showLibraryPhotoSearch(_:)): return libraryToolsAvailable
        case #selector(selectAll(_:)): return canSelectAll
        case #selector(setSortKey(_:)):
            let key = sortKey(tag: menuItem.tag)
            menuItem.state = key == sort.key ? .on : .off
            return available && key != nil
        case #selector(toggleSortReversed(_:)):
            menuItem.state = sort.reversed ? .on : .off
            return available
        case #selector(toggleInfoPanel(_:)):
            menuItem.state = showsInfo ? .on : .off
            return available && selected != nil
        case #selector(togglePinned(_:)):
            menuItem.state = view.window?.level == .floating ? .on : .off
            return available && view.window != nil
        case #selector(shareCurrent(_:)): return available && selected != nil && !shareBusy
        case #selector(copy(_:)), #selector(copyImage(_:)), #selector(copyFileNames(_:)), #selector(copyAllText(_:)):
            return canCopy(menuItem.action, sender: menuItem)
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && !protectsEditDraft
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor == nil
        case #selector(toggleFilmstrip(_:)): return !stopped && editor == nil
        default: return selected != nil && editor == nil
        }
    }

    private func populateMenu(_ available: [LibraryAlbum]) {
        let menu = NSMenu()
        menu.addItem(withTitle: L10n.t("photoLibrary.allPhotos", "所有照片"), action: nil, keyEquivalent: "")
        for album in available {
            let item = NSMenuItem(title: album.title, action: nil, keyEquivalent: "")
            item.representedObject = album.id
            menu.addItem(item)
        }
        albums.menu = menu
        let selectedIndex = albumID.flatMap { id in available.firstIndex { $0.id == id } }
        albums.selectItem(at: selectedIndex.map { $0 + 1 } ?? 0)
    }

    @objc private func changeAlbum(_ sender: NSPopUpButton) {
        let next = sender.selectedItem?.representedObject as? String
        guard editor == nil, !stopped, next != albumID else { return }
        albumID = next
        clearSnapshot()
        show(.loading)
        focusCanvas()
        reload()
    }

    private func clearSnapshot(rememberSelection: Bool = false) {
        let original = searchRemembered
        searchRemembered = nil
        let previous = original.flatMap { saved in saved.selected.map { ($0.id, saved.index, saved.paused, true) } }
            ?? selected.map { ($0.id, index, status.awaitingAction, keepsDisplayLocal) } ?? restoreSelection
        if rememberSelection, let original { selection = original.selection }
        pendingViewState = nil
        searchController.setScope(nil, scopeID: albumID ?? "", generation: UInt(loadGeneration))
        if !rememberSelection { selection = LibraryFilmstripSelection() }
        filmstripMenuTarget = nil
        cancelImage()
        selected = nil
        resetToolRequests()
        editButton.isEnabled = false
        restoreSelection = rememberSelection ? previous : nil
        assets = nil
        closeReview()
        index = 0
        position.stringValue = ""
        thumbnails.replace(with: nil)
        canvas.set(image: nil, resetToFit: true, isNew: false)
    }

    private func showNameSortProgress(_ pending: Bool) {
        nameSortProgress.isHidden = !pending
        if pending { nameSortProgress.startAnimation(nil) } else { nameSortProgress.stopAnimation(nil) }
    }

    private func reload() {
        guard hasAccess() else { return }
        editor?.setValidating(true)
        closeReview()
        scopeLoadPending = true
        loadGeneration += 1
        searchController.setScope(nil, scopeID: albumID ?? "", generation: UInt(loadGeneration))
        let generation = loadGeneration
        showNameSortProgress(sort.key == .name)
        source.load(albumID: albumID, sort: sort) { [weak self] available, snapshot in
            guard let self, self.loadGeneration == generation, self.hasAccess() else { return }
            self.showNameSortProgress(false)
            self.scopeLoadPending = false
            if let id = self.albumID, !available.contains(where: { $0.id == id }) {
                self.albumID = nil
                self.populateMenu(available)
                self.clearSnapshot(rememberSelection: true)
                self.show(.loading)
                self.reload()
                return
            }
            defer { self.validatingCopySelection = false }
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map { snapshot.item(at: $0) }
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            let id = self.selected?.id ?? self.restoreSelection?.id
            let previousIndex = self.restoreSelection?.index ?? self.index
            self.populateMenu(available)
            if snapshot.count == 0 {
                self.clearSnapshot()
                self.syncSearchScope()
                self.show(.empty)
            } else {
                self.selection.reconcile(in: snapshot)
                if let target = self.filmstripMenuTarget,
                   snapshot.index(of: target.item.id).map(snapshot.item(at:)) != target.item {
                    self.filmstripMenuTarget = nil
                }
                let next = id.flatMap(snapshot.index(of:)) ?? self.selection.nearest(to: previousIndex) ?? min(previousIndex, snapshot.count - 1)
                if self.selection.members.isEmpty { _ = self.selection.pick(next, modifiers: [], displayed: next, in: snapshot) }
                self.closeReview()
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
                self.syncSearchScope()
                self.display(next, in: snapshot)
            }
        }
    }

    private func select(_ clicked: Int, modifiers: NSEvent.ModifierFlags = []) {
        guard selectionAvailable, let assets, (0..<assets.count).contains(clicked) else { return }
        filmstripMenuTarget = nil
        let next = selection.pick(clicked, modifiers: modifiers, displayed: index, in: assets)
        display(next, in: assets)
    }

    private var canSelectAll: Bool {
        selectionAvailable && selected != nil && view.window != nil && view.window === NSApp.keyWindow
    }

    @objc override func selectAll(_ sender: Any?) {
        guard canSelectAll, let assets else { return }
        if let text = view.window?.firstResponder as? NSText { text.selectAll(sender); return }
        if let text = clipboard.liveText, text.hasTextSelection, let view = text.selectionView {
            _ = view.tryToPerform(#selector(NSText.selectAll(_:)), with: sender)
            return
        }
        filmstripMenuTarget = nil
        selection.selectAll(in: assets, displayed: index)
        syncSelection()
    }

    private func syncSelection() {
        strip.collectionView.selectionIndexPaths = Set(selection.members.keys.map { IndexPath(item: $0, section: 0) })
    }

    private func display(_ next: Int, in assets: LibraryAssets, selectionChanged: Bool = true, localOnly: Bool = false) {
        let item = assets.item(at: next)
        if pendingViewState?.item != item { pendingViewState = nil }
        let same = selected?.id == item.id
        let sameVersion = selected == item
        let restored = restoreSelection?.id == item.id ? restoreSelection : nil
        let paused = same ? status.awaitingAction : restored?.paused
        restoreSelection = nil
        selected = item
        editButton.isEnabled = true
        index = next
        if !sameVersion {
            resetToolRequests()
            canvas.menu = copyMenu(for: item)
            if showsInfo && editor == nil { fetchDetails(item) }
        }
        updateToolButtons()
        if !sameVersion { canvas.set(image: nil, resetToFit: true, isNew: false) }
        position.stringValue = L10n.f("photoLibrary.position", "%d / %d", next + 1, assets.count)
        if selectionChanged { syncSelection() }
        strip.scrollTo(index: next)
        // Reordering the same version preserves its current rendition and request.
        let keepLocal = localOnly || restored?.localOnly == true || (same && keepsDisplayLocal)
            || searchRemembered != nil || reviewView != nil
        if sameVersion, keepLocal { keepsDisplayLocal = true }
        guard editor == nil, !sameVersion else { return }
        requestImage(network: false, restoring: paused, localOnly: keepLocal)
    }

    private func navigate(_ delta: Int, bounce: Bool) {
        guard selectionAvailable, let assets, delta != 0 else { return }
        let count = assets.count
        if selection.members.count > 1 {
            let picked = selection.members.keys
            var next = delta > 0 ? picked.filter { $0 > index }.min() : picked.filter { $0 < index }.max()
            if next == nil, ViewerViewController.wrapAround { next = delta > 0 ? picked.min() : picked.max() }
            if let next {
                filmstripMenuTarget = nil
                display(next, in: assets, selectionChanged: false)
            } else if bounce { canvas.bounce(direction: delta) }
            return
        }
        let next = index + delta
        if (0..<count).contains(next) { select(next) }
        else if ViewerViewController.wrapAround { select(delta < 0 ? count - 1 : 0) }
        else if bounce { canvas.bounce(direction: delta) }
    }

    private func flashMessage(_ text: String) {
        flashGeneration += 1
        let generation = flashGeneration
        message.stringValue = text
        button.isHidden = true
        notice.isHidden = false
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.flashGeneration == generation else { return }
            if case .ready = self.status { self.show(.ready) }
        }
    }

    // MARK: - Search

    @objc func showLibraryPhotoSearch(_ sender: Any?) {
        guard libraryToolsAvailable else { return }
        searchController.mount(in: browser)
    }

    var searchIsMounted: Bool { searchController.isMounted }

    private func searchAnalysis(
        _ item: LibraryImageItem, mode: EpiczPhotoSearch.Mode
    ) async -> LibrarySearchAnalysis? {
        guard hasAccess() else { return nil }
        let name: String? = await withCheckedContinuation { continuation in
            source.filename(for: item) { continuation.resume(returning: $0) }
        }
        guard !Task.isCancelled else { return nil }
        guard let pixel = await LibraryLocalImageRead().read(item, maxPixel: 1024, from: source) else {
            if let name { return LibrarySearchAnalysis(filename: name) }
            return nil
        }
        let vision = try? await PhotoSearchVision.analyze(pixel, mode: mode)
        return LibrarySearchAnalysis(categories: vision?.categories, text: vision?.text, filename: name)
    }

    private func applySearchResults(_ results: [LibraryImageItem]) {
        guard let assets, searchController.isMounted, editor == nil, hasAccess() else { return }
        closeReview()
        if searchRemembered == nil {
            searchRemembered = SearchRestore(assets: assets, selection: selection, selected: selected,
                                             index: index, paused: status.awaitingAction, viewState: canvas.viewState)
        }
        let filter = LibrarySearchFilter(results)
        self.assets = filter
        filmstripMenuTarget = nil
        thumbnails.replace(with: filter)
        selection.reconcile(in: filter)
        guard filter.count > 0 else {
            cancelImage()
            selected = nil
            resetToolRequests()
            editButton.isEnabled = false
            position.stringValue = ""
            canvas.set(image: nil, resetToFit: true, isNew: false)
            show(.empty)
            return
        }
        let next = selected.flatMap { filter.index(of: $0.id) } ?? selection.nearest(to: index) ?? 0
        if selection.members.isEmpty { _ = selection.pick(next, modifiers: [], displayed: next, in: filter) }
        display(next, in: filter)
    }

    private func restoreSearchScope() {
        guard let remembered = searchRemembered else { return }
        searchRemembered = nil
        guard !stopped, source.permission == .allowed else { return }
        closeReview()
        let base = remembered.assets
        assets = base
        selection = remembered.selection
        filmstripMenuTarget = nil
        thumbnails.replace(with: base)
        let target = remembered.index
        // Reuse the current rendition when possible. Otherwise apply the saved view
        // state when the original asset's first frame returns.
        if let item = remembered.selected {
            if selected == item {
                canvas.applyViewState(remembered.viewState)
            } else {
                pendingViewState = (item, remembered.viewState)
                restoreSelection = (item.id, target, remembered.paused, true)
            }
        }
        if base.count > target { display(target, in: base, localOnly: true) }
    }

    /// Keeps the search aligned with the loaded scope. The snapshot stays lazy:
    /// its items are only enumerated when a search is actually submitted. A
    /// change of album, order or snapshot generation invalidates a running
    /// search.
    private func syncSearchScope() {
        searchController.setScope(assets, scopeID: albumID ?? "", generation: UInt(loadGeneration))
    }

    // MARK: - Review

    private lazy var reviewScan = LibraryCleanupScan()
    private let reviewPermits = PhotoSearchPermits(limit: 1)
    private(set) var reviewView: SystemPhotoLibraryReviewView?

    /// Read-only review of what the gallery currently shows: the album, or the
    /// active search results. Only the first `windowLimit` photos are inspected
    /// and only local renditions are read; nothing is written or downloaded.
    @objc func showPhotoReview(_ sender: Any?) {
        guard libraryToolsAvailable, !scopeLoadPending, let scope = assets, scope.count > 0 else { return }
        closeReview()
        let window = min(scope.count, LibraryCleanupScan.windowLimit)
        var items: [LibraryImageItem] = []
        items.reserveCapacity(window)
        for offset in 0..<window { items.append(scope.item(at: offset)) }
        let review = SystemPhotoLibraryReviewView(scopeTitle: reviewScopeTitle, total: scope.count)
        review.onCancel = { [weak self] in self?.cancelReview() }
        review.onSelect = { [weak self] item in self?.displayReviewCandidate(item) }
        review.onClose = { [weak self] in self?.closeReview(); self?.focusCanvas() }
        review.translatesAutoresizingMaskIntoConstraints = false
        browser.addSubview(review, positioned: .above, relativeTo: canvas)
        NSLayoutConstraint.activate([
            review.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            review.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -8),
            review.leadingAnchor.constraint(greaterThanOrEqualTo: canvas.leadingAnchor, constant: 8),
            review.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -8),
        ])
        reviewView = review
        reviewScan.run(
            items: items,
            sample: { [weak self] item in await self?.reviewSample(item) },
            identity: { [weak self] item in await self?.source.reviewIdentity(for: item) }
        ) { [weak self, weak review] event in
            guard let self, let review, self.reviewView === review, self.hasAccess() else { return }
            switch event {
            case let .progress(progress): review.update(progress)
            case let .finished(results):
                review.finish(results, limitedTo: LibraryCleanupScan.windowLimit)
            }
        }
    }

    private var reviewScopeTitle: String {
        guard searchRemembered == nil, let title = albums.titleOfSelectedItem, !title.isEmpty else {
            return L10n.t("photoLibrary.review.searchScope", "搜索结果")
        }
        return title
    }

    private func reviewSample(_ item: LibraryImageItem) async -> LibraryQualitySample? {
        guard await reviewPermits.acquire() else { return nil }
        let sample = await analyzeReviewItem(item)
        await reviewPermits.release()
        return sample
    }

    private func analyzeReviewItem(_ item: LibraryImageItem) async -> LibraryQualitySample? {
        guard let pixel = await LibraryLocalImageRead().read(item, maxPixel: CleanupScanner.analysisMaxPixel, from: source)
        else { return nil }
        let name = await withCheckedContinuation { continuation in
            source.filename(for: item) { continuation.resume(returning: $0) }
        }
        guard !Task.isCancelled, source.permission == .allowed else { return nil }
        return await LibraryQualitySample.analyze(pixel, filename: name)
    }

    private func displayReviewCandidate(_ item: LibraryImageItem) {
        guard reviewView != nil, hasAccess(), let scope = assets, let index = scope.index(of: item.id),
              scope.item(at: index) == item, source.isCurrent(item) else { return }
        focusCanvas()
        select(index)
    }

    /// Cancelling keeps the bar so the user sees that the review stopped; the
    /// in-flight local reads are cancelled and no late result can arrive.
    private func cancelReview() {
        reviewScan.cancel()
        reviewView?.showCancelled()
    }

    private func closeReview() {
        reviewScan.cancel()
        reviewView?.removeFromSuperview()
        reviewView = nil
    }

    @objc func navigateBackward(_ sender: Any?) { navigate(-1, bounce: true) }
    @objc func navigateForward(_ sender: Any?) { navigate(1, bounce: true) }
    @objc func goFirst(_ sender: Any?) { select(0) }
    @objc func goLast(_ sender: Any?) { select((assets?.count ?? 0) - 1) }
    @objc func zoomIn(_ sender: Any?) { canvas.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { canvas.zoomOut() }
    @objc func zoomFit(_ sender: Any?) { canvas.fit(animate: true) }
    @objc func zoomActual(_ sender: Any?) { canvas.actualSize() }
    @objc func toggleFilmstrip(_ sender: Any?) {
        guard editor == nil else { return }
        strip.isHidden.toggle()
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        if !strip.isHidden { strip.scrollTo(index: index) }
    }

    private func cancelImage() {
        imageGeneration += 1
        if let request { source.cancel(request) }
        request = nil
    }

    private func requestImage(network: Bool, restoring paused: Status? = nil, localOnly: Bool = false) {
        guard let item = selected, hasAccess() else { return }
        cancelImage()
        keepsDisplayLocal = !network && (localOnly || searchRemembered != nil || reviewView != nil)
        let generation = imageGeneration
        show(paused ?? (network ? .downloading(0) : .loading))
        request = source.request(item: item, size: PHImageManagerMaximumSize, network: network, progress: { [weak self] value in
            guard let self, self.imageGeneration == generation, self.request != nil, network, value.isFinite, self.hasAccess() else { return }
            self.show(.downloading(Int((min(1, max(0, value)) * 100).rounded())))
        }) { [weak self] result in
            guard let self, self.imageGeneration == generation, self.request != nil, self.hasAccess() else { return }
            switch result {
            case let .image(image, final):
                if final {
                    self.request = nil
                    self.show(.ready)
                }
                let first = self.canvas.pixelSize == .zero
                self.canvas.set(image: image, logicalSize: item.pixelSize, resetToFit: first, isNew: first, draft: !final)
                if let pendingViewState = self.pendingViewState, pendingViewState.item == item {
                    self.pendingViewState = nil
                    self.canvas.applyViewState(pendingViewState.state)
                }
                if final { self.clipboard.scheduleAnalysis() }
            case .cloud:
                self.request = nil
                if let paused {
                    self.show(paused)
                } else if !network && (self.keepsDisplayLocal || self.searchRemembered != nil || self.reviewView != nil) {
                    self.keepsDisplayLocal = true
                    self.show(.cloud)
                } else if network {
                    self.show(.failure(network: true))
                } else {
                    self.requestImage(network: true)
                }
            case .failure:
                self.request = nil
                self.keepsDisplayLocal = self.keepsDisplayLocal || (!network && (self.searchRemembered != nil || self.reviewView != nil))
                self.show(paused ?? .failure(network: network))
            }
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        switch status {
        case .cloud: requestImage(network: true)
        case .failure(let network): requestImage(network: network && !keepsDisplayLocal, localOnly: keepsDisplayLocal)
        case .downloading:
            cancelImage()
            show(.cloud)
        default: return
        }
        focusCanvas()
    }

    private func show(_ next: Status) {
        status = next
        let text: String
        var action: String?
        switch next {
        case .ready: text = ""
        case .loading: text = L10n.t("photoLibrary.loading", "正在载入…")
        case .empty: text = L10n.t("photoLibrary.empty", "没有照片")
        case .cloud:
            text = L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")
            action = L10n.t("photoLibrary.download", "下载以查看")
        case let .downloading(percent):
            text = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent)
            action = L10n.t("alert.cancel", "取消")
        case .failure:
            text = L10n.t("photoLibrary.failure", "无法载入此照片。")
            action = L10n.t("photoLibrary.retry", "重试")
        }
        message.stringValue = text
        button.title = action ?? ""
        button.isHidden = action == nil
        notice.isHidden = text.isEmpty
    }
}

extension SystemPhotoLibraryViewController {
    private var libraryToolsAvailable: Bool {
        !stopped && editor == nil && source.permission == .allowed
    }

    private func updateToolButtons() {
        let available = libraryToolsAvailable
        tools.sort.isEnabled = available
        tools.search.isEnabled = available
        let sortDescription = [L10n.t("menu.sort", "排序方式"), sortTitle(sort.key),
                               sort.reversed ? reverseTitle : nil].compactMap { $0 }.joined(separator: " · ")
        tools.sort.toolTip = sortDescription
        tools.sort.setAccessibilityLabel(sortDescription)
        tools.info.isEnabled = available && selected != nil
        tools.info.state = showsInfo ? .on : .off
        tools.info.contentTintColor = showsInfo ? .controlAccentColor : nil
        tools.share.isEnabled = available && selected != nil && !shareBusy
        tools.pin.isEnabled = available && view.window != nil
        let pinned = view.window?.level == .floating
        tools.pin.state = pinned ? .on : .off
        tools.pin.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        tools.pin.contentTintColor = pinned ? .controlAccentColor : nil
    }

    private func sortKey(tag: Int) -> LibrarySortKey? {
        switch tag {
        case -1: return .libraryOrder
        case SortKey.captureDate.rawValue: return .captureDate
        case SortKey.name.rawValue: return .name
        default: return nil
        }
    }

    private var reverseTitle: String { L10n.t("photoLibrary.reverseOrder", "反向排序") }

    private func sortTitle(_ key: LibrarySortKey) -> String {
        switch key {
        case .libraryOrder: return L10n.t("photoLibrary.sortOrder", "图库顺序")
        case .captureDate: return SortKey.captureDate.title
        case .name: return SortKey.name.title
        }
    }

    func buildSortMenu() -> NSMenu {
        let menu = NSMenu()
        let choices = [(-1, sortTitle(.libraryOrder)), (SortKey.captureDate.rawValue, sortTitle(.captureDate)),
                       (SortKey.name.rawValue, sortTitle(.name))]
        for (tag, title) in choices {
            let item = menu.addItem(withTitle: title, action: #selector(setSortKey(_:)), keyEquivalent: "")
            item.tag = tag
            item.target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: reverseTitle, action: #selector(toggleSortReversed(_:)),
                     keyEquivalent: "").target = self
        menu.update()
        return menu
    }

    @objc func showSortMenu(_ sender: NSButton) {
        guard editor == nil, hasAccess() else { return }
        buildSortMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    }

    @objc func setSortKey(_ sender: NSMenuItem) {
        guard editor == nil, hasAccess(), let key = sortKey(tag: sender.tag), key != sort.key else { return }
        sort.key = key
        updateToolButtons()
        reload()
    }

    @objc func toggleSortReversed(_ sender: Any?) {
        guard editor == nil, hasAccess() else { return }
        sort.reversed.toggle()
        updateToolButtons()
        reload()
    }

    @objc func togglePinned(_ sender: Any?) {
        guard editor == nil, hasAccess(), let window = view.window else { return }
        if window.level == .floating {
            window.level = .normal
            window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        } else {
            window.level = .floating
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
        updateToolButtons()
    }

    @objc func toggleInfoPanel(_ sender: Any?) {
        guard editor == nil, hasAccess(), let selected else { return }
        showsInfo.toggle()
        clearDetails()
        if showsInfo { fetchDetails(selected) }
        updateToolButtons()
    }

    private func clearDetails() {
        detailsGeneration += 1
        let cancel = cancelDetails
        cancelDetails = nil
        cancel?()
        detailsLabel.isHidden = true
        detailsLabel.stringValue = ""
    }

    private func fetchDetails(_ item: LibraryImageItem) {
        detailsGeneration += 1
        let generation = detailsGeneration
        detailsLabel.stringValue = L10n.t("photoLibrary.loading", "正在载入…")
        detailsLabel.isHidden = false
        let cancel = details.details(item: item) { [weak self] details in
            guard let self, self.detailsGeneration == generation, self.showsInfo,
                  self.selected == item, self.editor == nil, self.hasAccess() else { return }
            self.detailsGeneration += 1
            self.cancelDetails = nil
            guard let details else {
                self.detailsLabel.stringValue = L10n.t("photoLibrary.failure", "无法载入此照片。")
                return
            }
            var lines: [String] = []
            if let name = details.filename, !name.isEmpty {
                lines.append(L10n.t("exif.fileName", "名称") + "  " + name)
            }
            lines.append(L10n.t("exif.size", "尺寸") + "  " + "\(Int(details.pixelSize.width)) × \(Int(details.pixelSize.height))")
            for (title, date) in [(L10n.t("exif.date", "拍摄时间"), details.captureDate),
                                  (L10n.t("sort.modified", "修改时间"), details.modificationDate)] {
                if let date { lines.append(title + "  " + date.formatted(date: .abbreviated, time: .shortened)) }
            }
            self.detailsLabel.stringValue = lines.joined(separator: "\n")
        }
        if detailsGeneration == generation { cancelDetails = cancel }
    }

    var copyItem: LibraryImageItem? {
        guard libraryToolsAvailable, !validatingCopySelection, let window = view.window,
              window === NSApp.keyWindow, !(window.firstResponder is NSText) else { return nil }
        return selected
    }

    @objc private func copyWindowResigned(_ note: Notification) {
        if note.object as? NSWindow === view.window {
            filmstripMenuTarget = nil
            clipboard.cancel()
        }
    }

    private func resetToolRequests() {
        canvas.menu = nil
        clipboard.reset()
        clearDetails()
        cancelSharing()
    }

    private func cancelSharing() {
        shareGeneration += 1
        shareBusy = false
        let cancel = cancelShare
        cancelShare = nil
        cancel?()
        updateToolButtons()
    }

    @objc func shareCurrent(_ sender: Any?) {
        guard editor == nil, hasAccess(), let item = selected, !shareBusy, view.window != nil else { return }
        shareBusy = true
        updateToolButtons()
        shareGeneration += 1
        let generation = shareGeneration
        var deliveredURL: URL?
        let cancel = details.share(item: item) { [weak self] result in
            guard let self, self.shareGeneration == generation, self.selected == item,
                  self.editor == nil, self.hasAccess(), self.view.window != nil else {
                if case let .success(url) = result, url != deliveredURL { Self.removeShareDirectory(for: url) }
                return
            }
            self.cancelShare = nil
            self.shareGeneration += 1
            let presentation = self.shareGeneration
            switch result {
            case let .success(url):
                deliveredURL = url
                let dismiss = self.presentShare(url, self.tools.share) { [weak self] in
                    Self.removeShareDirectory(for: url)
                    guard let self, self.shareGeneration == presentation else { return }
                    self.finishShare()
                }
                if self.shareGeneration == presentation { self.cancelShare = dismiss } else { dismiss() }
            case let .failure(error):
                self.finishShare()
                if let window = self.view.window, window.attachedSheet == nil {
                    NSAlert(error: error).beginSheetModal(for: window)
                }
            }
        }
        if shareGeneration == generation { cancelShare = cancel }
    }

    private func finishShare() {
        shareGeneration += 1
        shareBusy = false
        cancelShare = nil
        updateToolButtons()
    }

    private static func removeShareDirectory(for url: URL) {
        // Each successful provider result transfers ownership of its own temporary directory.
        do { try FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        catch { NSLog("Library share cleanup failed: %@", error.localizedDescription) }
    }
}
