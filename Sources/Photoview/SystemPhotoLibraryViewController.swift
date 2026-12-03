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
    private var cancelDetails: (() -> Void)?
    var exportDirectory: URL?
    private(set) var photoExport: LibraryPhotoExport?
    private var exportMessage: String?
    private(set) var batch: LibrarySelectionBatch?
    private var batchMessage: String?
    private var batchRunning = false
    private var shareGeneration = 0
    private var shareBusy = false
    private var cancelShare: (() -> Void)?
    var presentShare: ([URL], NSView, @escaping () -> Void) -> () -> Void = LibrarySharePresentation.present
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

    private var albumID: String?
    private var assets: LibraryAssets?
    private var selected: LibraryImageItem?
    private var selection = LibraryFilmstripSelection()
    private var scopeGeneration = 0
    private(set) var filmstripMenuTarget: LibraryMenuTarget? {
        didSet { clipboard.invalidate(oldValue) }
    }
    var contextAsset: LibraryImageItem? { selectionAvailable ? filmstripMenuTarget?.item : nil }
    // Consumers capture these IDs before beginning work, then revalidate the asset when reading it.
    var orderedSelectionIDs: [String] { selectionAvailable ? selection.orderedIDs : [] }
    var displayedAsset: LibraryImageItem? { selectionAvailable ? selected : nil }
    private var selectionAvailable: Bool { libraryToolsAvailable && !validatingCopySelection && assets != nil }
    private var index = 0
    private var restoreSelection: (id: String, index: Int, paused: Status?)?
    private var loadGeneration = 0
    private var imageGeneration = 0
    private var request: Int32?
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
            // The picker has already received URLs. Close it before the new access scope is known.
            // Its delegate keeps files alive for a service which has already taken ownership.
            if self.batch?.validatingHandoff == true { self.batch?.stop() }
            if self.shareBusy { self.cancelSharing() }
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
        cancelBatch()
        cancelExport()
        cancelSharing()
    }

    private func focusCanvas() {
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard editor == nil, let selected, hasAccess() else { return }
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
            if let batch = self.batch { batch.stop(); return }
            if self.photoExport != nil { self.cancelExport(); return }
            if self.selection.members.count > 1 { self.select(self.index) }
            else if self.showsInfo { self.toggleInfoPanel(nil) }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .copyText: self?.copyAllText(nil)
            case .exportAs: self?.exportAs(nil)
            case .exportWatermarked: self?.exportWithWatermark(nil)
            case .exportPresets: self?.showExportPresets(nil)
            case .border: self?.addBorder(nil)
            default: break
            }
        }
        canvas.onKeyIntercept = { event in
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share, .copyText,
                 .exportAs, .exportWatermarked, .exportPresets, .border:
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
        if (photoExport != nil || batch != nil) && pause == nil {
            // Keep the selected version and sheet while the refreshed snapshot is checked by select(_:refresh:).
            reload()
            return
        }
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
        case #selector(exportAs(_:)), #selector(resizeAs(_:)), #selector(exportWithWatermark(_:)),
             #selector(showExportPresets(_:)), #selector(addBorder(_:)):
            return canStartBatch(menuItem) && photoExport == nil
        case #selector(shareCurrent(_:)): return canStartBatch(menuItem) && !shareBusy
        case #selector(copySelectedNames(_:)): return canStartBatch(menuItem) && copyItem != nil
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
        let previous = selected.map { ($0.id, index, status.awaitingAction) } ?? restoreSelection
        if !rememberSelection { selection = LibraryFilmstripSelection() }
        filmstripMenuTarget = nil
        cancelImage()
        selected = nil
        resetToolRequests()
        editButton.isEnabled = false
        restoreSelection = rememberSelection ? previous : nil
        assets = nil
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
        loadGeneration += 1
        let generation = loadGeneration
        showNameSortProgress(sort.key == .name)
        source.load(albumID: albumID, sort: sort) { [weak self] available, snapshot in
            guard let self, self.loadGeneration == generation, self.hasAccess() else { return }
            self.showNameSortProgress(false)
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
                self.show(.empty)
            } else {
                self.selection.reconcile(in: snapshot)
                if let target = self.filmstripMenuTarget,
                   snapshot.index(of: target.item.id).map(snapshot.item(at:)) != target.item {
                    self.filmstripMenuTarget = nil
                }
                let next = id.flatMap(snapshot.index(of:)) ?? self.selection.nearest(to: previousIndex) ?? min(previousIndex, snapshot.count - 1)
                if self.selection.members.isEmpty { _ = self.selection.pick(next, modifiers: [], displayed: next, in: snapshot) }
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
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
        refreshCommandMenu()
        strip.collectionView.selectionIndexPaths = Set(selection.members.keys.map { IndexPath(item: $0, section: 0) })
    }

    private func display(_ next: Int, in assets: LibraryAssets, selectionChanged: Bool = true) {
        let item = assets.item(at: next)
        let same = selected?.id == item.id
        let sameVersion = selected == item
        let restoredPause = restoreSelection?.id == item.id ? restoreSelection?.paused : nil
        let paused = same ? status.awaitingAction : restoredPause
        restoreSelection = nil
        selected = item
        editButton.isEnabled = true
        index = next
        if !sameVersion {
            resetToolRequests()
            if !selectionChanged { refreshCommandMenu() }
            if showsInfo && editor == nil { fetchDetails(item) }
        }
        updateToolButtons()
        if !sameVersion { canvas.set(image: nil, resetToFit: true, isNew: false) }
        position.stringValue = L10n.f("photoLibrary.position", "%d / %d", next + 1, assets.count)
        if selectionChanged { syncSelection() }
        strip.scrollTo(index: next)
        // Reordering the same version must preserve its request and any pending user action.
        guard editor == nil, !sameVersion else { return }
        requestImage(network: false, restoring: paused)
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

    private func requestImage(network: Bool, restoring paused: Status? = nil) {
        guard let item = selected, hasAccess() else { return }
        cancelImage()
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
                if final { self.clipboard.scheduleAnalysis() }
            case .cloud:
                self.request = nil
                if let paused {
                    self.show(paused)
                } else if network {
                    self.show(.failure(network: true))
                } else {
                    self.requestImage(network: true)
                }
            case .failure:
                self.request = nil
                self.show(paused ?? .failure(network: network))
            }
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        if let batch { batch.stop(); return }
        if photoExport != nil { cancelExport(); return }
        switch status {
        case .cloud: requestImage(network: true)
        case .failure(let network): requestImage(network: network)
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
        if let batchMessage {
            message.stringValue = batchMessage
            button.title = L10n.t("alert.cancel", "取消")
            button.isHidden = !batchRunning
            notice.isHidden = false
            return
        }
        if photoExport != nil || exportMessage != nil {
            message.stringValue = exportMessage ?? L10n.t("msg.exporting", "导出中…")
            button.title = L10n.t("alert.cancel", "取消")
            button.isHidden = photoExport == nil
            notice.isHidden = false
            return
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
        let sortDescription = [L10n.t("menu.sort", "排序方式"), sortTitle(sort.key),
                               sort.reversed ? reverseTitle : nil].compactMap { $0 }.joined(separator: " · ")
        tools.sort.toolTip = sortDescription
        tools.sort.setAccessibilityLabel(sortDescription)
        tools.info.isEnabled = available && selected != nil
        tools.info.state = showsInfo ? .on : .off
        tools.info.contentTintColor = showsInfo ? .controlAccentColor : nil
        tools.share.isEnabled = available && selected != nil && !shareBusy && batch == nil && photoExport == nil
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
        cancelBatch()
        clipboard.reset()
        cancelExport()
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
        guard canStartBatch(sender), let item = displayedAsset, view.window != nil else { return }
        if beginBatch(.share, sender: sender) { return }
        shareBusy = true
        updateToolButtons()
        shareGeneration += 1
        let generation = shareGeneration
        var deliveredURL: URL?
        let cancel = details.prepareCurrentFile(item: item) { [weak self] result in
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
                let dismiss = self.presentShare([url], self.tools.share) { [weak self] in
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

extension SystemPhotoLibraryViewController {
    private func refreshCommandMenu() {
        scopeGeneration += 1
        if let selected { canvas.menu = copyMenu(for: selected) }
    }

    func batchScope(target: LibraryMenuTarget? = nil) -> LibraryBatchScope? {
        guard let assets, !selection.members.isEmpty else { return nil }
        return LibraryBatchScope(assets: assets, members: selection.members, generation: scopeGeneration, target: target,
                                 title: albums.titleOfSelectedItem ?? L10n.t("photoLibrary.allPhotos", "所有照片"))
    }

    private func canStartBatch(_ sender: Any?) -> Bool {
        displayedAsset != nil && batch == nil && photoExport == nil && !shareBusy && validCommandScope(sender)
    }

    private func validCommandScope(_ sender: Any?) -> Bool {
        guard let scope = (sender as? NSMenuItem)?.representedObject as? LibraryBatchScope else { return true }
        return scope.generation == scopeGeneration && (scope.target == nil || scope.target === filmstripMenuTarget)
    }

    private func cancelBatch() {
        let previous = batch
        batch = nil
        batchMessage = nil
        batchRunning = false
        previous?.stop()
    }

    @objc func copySelectedNames(_ sender: Any?) {
        guard copyItem != nil else { return }
        _ = beginBatch(.names, sender: sender)
    }

    /// Single-photo commands retain their native flows. Only explicit multi-selection enters this branch.
    func beginBatch(_ action: LibraryBatchAction, sender: Any?) -> Bool {
        guard validCommandScope(sender) else { return true }
        if case .names = action, batch?.copyingNames == true {
            cancelBatch()
            updateToolButtons()
            show(status)
        }
        guard selection.members.count > 1 else { return false }
        guard canStartBatch(sender) else { return true }
        guard let window = view.window, window.attachedSheet == nil,
              let scope = (sender as? NSMenuItem)?.representedObject as? LibraryBatchScope ?? batchScope() else { return true }
        let currentAlbum = albumID
        let operation = LibrarySelectionBatch()
        batch = operation
        batchMessage = nil
        exportMessage = nil
        updateToolButtons()
        let board = clipboard.pasteboard, change = board.changeCount
        if case .names = action { clipboard.cancel() }
        operation.confirm(action, scope: scope, directory: exportDirectory, window: window) { [weak self] choice in
            guard let self, self.batch === operation else { return }
            guard let choice, !operation.flag.isSet, self.selectionAvailable, self.albumID == currentAlbum,
                  let items = scope.items, scope.generation == self.scopeGeneration || self.batchScope()?.items == items else {
                self.cancelBatch(); self.updateToolButtons(); self.show(self.status); return
            }
            self.batchRunning = true
            let copyToken: Int?
            if case .names = choice { copyToken = self.clipboard.trackBatch(operation) } else { copyToken = nil }
            Task { @MainActor [self] in
                let result = await operation.run(choice, items: items, provider: self.details) { index in
                    self.batchMessage = L10n.f("msg.batchProgress", "正在处理… %1$d / %2$d", index, items.count)
                    self.show(self.status)
                }
                let copyOwnsBoard = copyToken.map(self.clipboard.finishBatch) ?? false
                guard self.batch === operation else { return }
                self.batch = nil
                self.batchRunning = false
                let stopped = operation.flag.isSet
                var summary = L10n.f("photoLibrary.batch.result", "已完成 %1$d / %2$d，失败 %3$d", result.completed, items.count, result.failed)
                if stopped { summary += " · " + L10n.t("bc.sum.cancelled", "已取消，后面的没有处理") }
                if result.directoryChanged { summary += " · " + L10n.t("bc.sum.outputDirectoryChanged", "输出文件夹发生变化，无法核实输出位置。") }
                if result.overLimit > 0 { summary += " · " + L10n.f("photoLibrary.batch.overLimit", "%d 张超过大小限制", result.overLimit) }
                self.batchMessage = summary
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.batch == nil, self.batchMessage == summary else { return }
                    self.batchMessage = nil
                    self.show(self.status)
                }
                self.show(self.status)
                self.updateToolButtons()
                guard !stopped, self.hasAccess(), self.view.window === window else { return }
                switch choice {
                case .names:
                    guard copyOwnsBoard, self.copyItem != nil, board.changeCount == change, !result.names.isEmpty else { return }
                    board.clearContents()
                    board.setString(result.names.map(\.1).joined(separator: "\n"), forType: .string)
                case .share(let files):
                    guard !result.files.isEmpty else { return }
                    self.shareBusy = true
                    self.updateToolButtons()
                    let generation = self.shareGeneration
                    let dismiss = self.presentShare(result.files.map(\.1), self.tools.share) { [weak self, files] in
                        withExtendedLifetime(files) {}
                        guard let self, self.shareGeneration == generation else { return }
                        self.finishShare()
                    }
                    if self.shareGeneration == generation { self.cancelShare = dismiss } else { dismiss() }
                case .export: break
                }
            }
        }
        return true
    }

    private func cancelExport() {
        let previous = photoExport
        photoExport = nil
        exportMessage = nil
        previous?.cancel()
        show(status)
    }

    func beginExport(_ mode: SinglePhotoExportPanel.Mode, sender: Any? = nil) {
        guard canStartBatch(sender), let item = displayedAsset,
              let window = view.window, window.attachedSheet == nil else { return }
        if beginBatch(.export(mode), sender: sender) { return }
        batchMessage = nil
        let operation = LibraryPhotoExport()
        photoExport = operation
        exportMessage = nil
        show(status)
        operation.begin(item: item, provider: details, mode: mode, in: window, directory: exportDirectory, initialLUT: nil, isCurrent: { [weak self, weak operation] in
            guard let self, let operation else { return false }
            return self.photoExport === operation && self.selected == item && self.editor == nil && self.hasAccess()
        }) { [weak self] result in
            guard let self else { return }
            self.photoExport = nil
            do { self.exportMessage = try result.get() }
            catch { self.exportMessage = error.localizedDescription }
            self.show(self.status)
            if let text = self.exportMessage {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.exportMessage == text else { return }
                    self.exportMessage = nil
                    self.show(self.status)
                }
            }
        }
    }
}
