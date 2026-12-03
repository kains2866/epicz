import AppKit
import Photos

final class SystemPhotoLibraryViewController: NSViewController, NSMenuItemValidation {
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onAccessLost: ((LibraryPermission) -> Void)?

    private let editing: LibraryEditingProviding
    let originals = LibraryOriginalPanel()
    private let details: LibraryDetailsProviding
    private lazy var tools = SystemPhotoLibraryToolsView(target: self)
    private let detailsLabel = NSTextField(wrappingLabelWithString: "")
    private var sort = LibrarySortOrder()
    private let nameSortProgress = NSProgressIndicator()
    private var showsInfo = false
    private var detailsGeneration = 0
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
    private let source: SystemLibraryProviding
    private lazy var preview = LibraryPairPreview(source: source)
    private let canvas = ZoomableImageView()
    private lazy var video = LibraryVideoPlayback(source: source, canvas: canvas)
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
    private var index = 0
    private var restoreSelection: (item: LibraryImageItem, index: Int, paused: LibraryImageStatus?)?
    private var loadGeneration = 0
    private var imageGeneration = 0
    private var request: Int32?
    private var stopped = false

    private var status = LibraryImageStatus.loading
    private var pausedRenditions: [LibraryResourcePair.Member?: LibraryImageStatus] = [:]
    private var mediaScopeReady = false
    private var liveStatus: LibraryImageStatus?
    private var liveRequest: Int32?
    private var liveGeneration = 0
    private var liveView: LibraryLivePhotoView?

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
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stopVideo),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        guard hasAccess() else { return }
        source.observe { [weak self] in self?.reload() }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateToolButtons()
        focusCanvas()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopLivePhoto()
        stopVideo()
        originals.cancel()
        cancelSharing()
    }

    private func focusCanvas() {
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard hasAccess(), libraryToolsAvailable, canUseSavedStill, let selected else { return }
        stopLivePhoto()
        let draft = SystemPhotoLibraryEditView(item: selected, provider: editing)
        editor = draft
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
        canvas.onMouseDown = { [weak self] in self?.focusCanvas() }
        canvas.onToggleInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        canvas.onEscape = { [weak self] in
            if self?.video.status != nil { self?.stopVideo() }
            else if self?.liveStatus != nil { self?.stopLivePhoto() }
            else if self?.showsInfo == true { self?.toggleInfoPanel(nil) }
            else if self?.preview.member != nil { self?.showSavedPhoto(nil) }
        }
        video.onChange = { [weak self] in self?.renderNotice() }
        video.onPlayerKey = { [weak self] event in
            guard let self, KeyCombo(event: event)?.isMenuCombo == false else { return false }
            if self.handleVideoKey(event) { return true }
            switch Shortcuts.action(for: event) {
            case .prev, .next, .first, .last, .info, .filmstrip, .fullscreen, .pinWindow:
                self.canvas.keyDown(with: event)
                return true
            default: return false
            }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .switchPair: self?.switchRawJPEGMember(nil)
            case .playLive: self?.playLivePhoto(nil)
            default: break
            }
        }
        canvas.onKeyIntercept = { [weak self] event in
            if self?.handleVideoKey(event) == true { return true }
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .playLive:
                return event.isARepeat
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share, .switchPair:
                return false
            default:
                return true
            }
        }
        thumbnails.onSelect = { [weak self] index in self?.select(index) }
        thumbnails.onPermissionChanged = { [weak self] in _ = self?.hasAccess() }
        strip.onWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        strip.collectionView.onClick = { [weak self] index, _ in
            self?.select(index)
            self?.focusCanvas()
        }
        strip.collectionView.onBlankClick = { [weak self] in self?.focusCanvas() }
        strip.collectionView.onContextMenu = { [weak self] index in
            guard let self, self.libraryToolsAvailable else { return nil }
            self.select(index)
            self.focusCanvas()
            return self.canvas.menu
        }
    }

    @objc func switchRawJPEGMember(_ sender: Any?) {
        guard hasAccess(), libraryToolsAvailable, selected?.isVideo == false, preview.pair != nil, matchesSelection(sender) else { return }
        stopLivePhoto()
        pausedRenditions[preview.member] = status.awaitingAction
        preview.switchMember()
        showsInfo = false
        clearDetails()
        cancelSharing()
        refreshDisplayedMember()
    }

    @objc func showSavedPhoto(_ sender: Any?) {
        guard hasAccess(), libraryToolsAvailable, selected?.isVideo == false, preview.member != nil, matchesSelection(sender) else { return }
        pausedRenditions[preview.member] = status.awaitingAction
        preview.showCurrent()
        refreshDisplayedMember()
    }

    private func matchesSelection(_ sender: Any?) -> Bool {
        guard let context = (sender as? NSMenuItem)?.representedObject as? LibraryImageItem else { return true }
        return context == selected
    }

    private func refreshDisplayedMember() {
        updateToolButtons()
        if let assets { position.stringValue = preview.position(index, of: assets.count) }
        canvas.set(image: nil, resetToFit: true, isNew: true)
        requestImage(network: false, restoring: pausedRenditions[preview.member])
    }

    @objc private func didBecomeActive() { refreshScope() }

    @objc private func windowResignedKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === view.window else { return }
        stopLivePhoto()
        stopVideo()
        updateToolButtons()
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === view.window { updateToolButtons() }
    }

    private func refreshScope(restoring pause: (id: String, status: LibraryImageStatus?)? = nil) {
        guard hasAccess() else { return }
        // PhotoKit can narrow the accessible set without changing the mapped permission.
        clearSnapshot(rememberSelection: true)
        if let pause, restoreSelection?.item.id == pause.id { restoreSelection?.paused = pause.status }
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
        case #selector(setSortKey(_:)):
            let key = sortKey(tag: menuItem.tag)
            menuItem.state = key == sort.key ? .on : .off
            return available && key != nil
        case #selector(toggleSortReversed(_:)):
            menuItem.state = sort.reversed ? .on : .off
            return available
        case #selector(toggleInfoPanel(_:)):
            menuItem.state = showsInfo ? .on : .off
            return available && canShowDetails
        case #selector(playLivePhoto(_:)): return available && livePhotoAvailable && matchesSelection(menuItem)
        case #selector(toggleVideoPlayback(_:)): return videoAvailable && matchesSelection(menuItem)
        case #selector(switchRawJPEGMember(_:)): return available && selected?.isVideo == false && preview.pair != nil && matchesSelection(menuItem)
        case #selector(showSavedPhoto(_:)): return available && selected?.isVideo == false && preview.member != nil && matchesSelection(menuItem)
        case #selector(togglePinned(_:)):
            menuItem.state = view.window?.level == .floating ? .on : .off
            return available && view.window != nil
        case #selector(exportOriginalResources(_:)): return available && selected?.isVideo == false && !originals.isBusy
        case #selector(shareCurrent(_:)): return available && canUseSavedStill && !shareBusy
        case #selector(beginEdit): return available && canUseSavedStill
        case #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(zoomFit(_:)), #selector(zoomActual(_:)):
            return available && selected?.isVideo == false
        case #selector(navigateBackward(_:)), #selector(navigateForward(_:)), #selector(goFirst(_:)), #selector(goLast(_:)):
            return available && selected != nil
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && !protectsEditDraft
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor == nil
        case #selector(toggleFilmstrip(_:)): return !stopped && editor == nil
        default: return false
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
        mediaScopeReady = false
        stopLivePhoto()
        stopVideo()
        if selected != nil { pausedRenditions[preview.member] = status.awaitingAction }
        let previous = selected.map { ($0, index, pausedRenditions[nil]) } ?? restoreSelection
        if !rememberSelection { pausedRenditions.removeAll() }
        cancelImage()
        preview.reset()
        canvas.menu = nil
        selected = nil
        resetToolRequests(preservingOriginals: rememberSelection)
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
        // Limited access can change the accessible assets without changing permission.
        mediaScopeReady = false
        stopLivePhoto()
        stopVideo()
        if selected?.isVideo == true {
            cancelImage()
            clearDetails()
            canvas.set(image: nil, resetToFit: true, isNew: false)
        }
        updateToolButtons()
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
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map { snapshot.item(at: $0) }
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            let id = self.selected?.id ?? self.restoreSelection?.item.id
            let previousIndex = self.restoreSelection?.index ?? self.index
            let next = id.flatMap { snapshot.index(of: $0) } ?? min(previousIndex, snapshot.count - 1)
            self.populateMenu(available)
            if snapshot.count == 0 {
                self.clearSnapshot()
                self.show(.empty)
            } else {
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
                self.mediaScopeReady = true
                self.select(next, refresh: true)
            }
        }
    }

    private func select(_ next: Int, refresh: Bool = false) {
        guard refresh || editor == nil else { return }
        guard let assets, (0..<assets.count).contains(next), refresh || selected == nil || next != index else { return }
        let item = assets.item(at: next)
        let same = selected?.id == item.id
        let sameVersion = selected == item
        if !sameVersion {
            stopLivePhoto()
            stopVideo()
        }
        let restoredVersion = restoreSelection?.item == item
        let restoredPause = restoredVersion ? restoreSelection?.paused : nil
        let paused = same && preview.member == nil ? status.awaitingAction : restoredPause
        restoreSelection = nil
        selected = item
        index = next
        if !sameVersion {
            if !restoredVersion { pausedRenditions.removeAll() }
            preview.reset()
            canvas.menu = photoMenu(for: item)
            canvas.allowsZoom = !item.isVideo
            resetToolRequests(preservingOriginals: originals.item == item)
            originals.resumeConfirmedExport()
        }
        if showsInfo, editor == nil, canShowDetails, (!sameVersion || (refresh && item.isVideo)) { fetchDetails(item) }
        preview.refresh(item) { [weak self] leftPreview in
            guard let self, self.selected == item, self.hasAccess() else { return }
            self.canvas.menu?.update()
            if leftPreview { self.refreshDisplayedMember() }
        }
        updateToolButtons()
        if !sameVersion { canvas.set(image: nil, resetToFit: true, isNew: false) }
        position.stringValue = preview.position(next, of: assets.count)
        let collection = strip.collectionView
        collection.selectionIndexPaths = [IndexPath(item: next, section: 0)]
        strip.scrollTo(index: next)
        guard editor == nil else { return }
        if item.isVideo {
            if !sameVersion || refresh { requestVideoPoster(for: item) }
        } else if !sameVersion {
            // Reordering the same photo preserves its rendition request and pending user action.
            requestImage(network: false, restoring: paused)
        }
    }

    private func requestVideoPoster(for item: LibraryImageItem) {
        cancelImage()
        show(.ready)
        guard mediaScopeReady else { return }
        let generation = imageGeneration
        let size = CGSize(width: 1280, height: 1280)
        let token = source.request(id: item.id, size: size, network: false, progress: { _ in }) { [weak self] result in
            guard let self, self.imageGeneration == generation, self.mediaScopeReady, self.selected == item, self.hasAccess() else { return }
            if case let .image(image, final) = result {
                self.canvas.set(image: image, logicalSize: item.pixelSize, resetToFit: true, isNew: true, draft: !final)
                if !final { return }
            }
            self.imageGeneration += 1
            self.request = nil
        }
        if imageGeneration == generation { request = token } else { source.cancel(token) }
    }

    private func navigate(_ delta: Int, bounce: Bool) {
        guard editor == nil, let count = assets?.count, count > 0 else { return }
        let next = index + delta
        if (0..<count).contains(next) { select(next) }
        else if ViewerViewController.wrapAround { select(delta < 0 ? count - 1 : 0) }
        else if bounce { canvas.bounce(direction: delta) }
    }

    @objc func navigateBackward(_ sender: Any?) { navigate(-1, bounce: true) }
    @objc func navigateForward(_ sender: Any?) { navigate(1, bounce: true) }
    @objc func goFirst(_ sender: Any?) { select(0) }
    @objc func goLast(_ sender: Any?) { select((assets?.count ?? 0) - 1) }
    @objc func zoomIn(_ sender: Any?) { if libraryToolsAvailable, selected?.isVideo == false { canvas.zoomIn() } }
    @objc func zoomOut(_ sender: Any?) { if libraryToolsAvailable, selected?.isVideo == false { canvas.zoomOut() } }
    @objc func zoomFit(_ sender: Any?) { if libraryToolsAvailable, selected?.isVideo == false { canvas.fit(animate: true) } }
    @objc func zoomActual(_ sender: Any?) { if libraryToolsAvailable, selected?.isVideo == false { canvas.actualSize() } }
    @objc func toggleFilmstrip(_ sender: Any?) {
        guard editor == nil else { return }
        strip.isHidden.toggle()
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        if !strip.isHidden { strip.scrollTo(index: index) }
    }

    private func cancelImage() {
        imageGeneration += 1
        preview.cancelTransfer()
        if let request { source.cancel(request) }
        request = nil
    }

    private func requestImage(network: Bool, restoring paused: LibraryImageStatus? = nil) {
        guard let item = selected, !item.isVideo, hasAccess() else { return }
        cancelImage()
        let generation = imageGeneration
        show(paused ?? (network ? .downloading(0) : .loading))
        let member = preview.member
        let progress: (Double) -> Void = { [weak self] value in
            guard let self, self.imageGeneration == generation, network, value.isFinite, self.hasAccess() else { return }
            self.show(.downloading(Int((min(1, max(0, value)) * 100).rounded())))
        }
        let finish: (LibraryImageResult) -> Void = { [weak self] result in
            guard let self, self.imageGeneration == generation, self.selected == item, self.hasAccess() else { return }
            switch result {
            case let .image(image, final):
                if final {
                    self.imageGeneration += 1
                    self.request = nil
                    self.show(.ready)
                }
                let first = self.canvas.pixelSize == .zero
                self.canvas.set(image: image, logicalSize: member == nil ? item.pixelSize : nil, resetToFit: first, isNew: first, draft: !final)
            case .cloud:
                self.imageGeneration += 1
                self.request = nil
                if let paused {
                    self.show(paused)
                } else if network {
                    self.show(.failure(network: true))
                } else {
                    self.requestImage(network: true)
                }
            case .failure:
                self.imageGeneration += 1
                self.request = nil
                self.show(paused ?? .failure(network: network))
            }
        }
        if member != nil {
            preview.request(item, network: network, progress: progress, completion: finish)
        } else {
            request = source.request(id: item.id, size: PHImageManagerMaximumSize, network: network, progress: progress, completion: finish)
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        if video.status != nil {
            guard hasAccess(), videoAvailable, let item = selected else { return }
            video.performStatusAction(for: item, isCurrent: videoValidator(for: item))
            focusCanvas()
            return
        }
        if let liveStatus {
            switch liveStatus {
            case .cloud: requestLivePhoto(network: true)
            case .failure(let network): requestLivePhoto(network: network)
            case .loading, .downloading: stopLivePhoto()
            default: return
            }
            focusCanvas()
            return
        }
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

    private func show(_ next: LibraryImageStatus) {
        status = next
        renderNotice()
    }

    private func renderNotice() {
        let isLive = liveStatus != nil
        let isVideo = video.status != nil
        let text: String
        var action: String?
        switch video.status ?? liveStatus ?? status {
        case .ready: text = ""
        case .loading:
            if isVideo { text = L10n.t("photoLibrary.videoLoading", "正在准备视频…") }
            else if isLive { text = L10n.t("photoLibrary.liveLoading", "正在准备实况照片…") }
            else { text = L10n.t("photoLibrary.loading", "正在载入…") }
            if isLive || isVideo { action = L10n.t("alert.cancel", "取消") }
        case .empty: text = L10n.t("photoLibrary.empty", "没有照片")
        case .cloud:
            if isVideo { text = L10n.t("photoLibrary.videoCloud", "此视频储存在 iCloud 中。") }
            else if isLive { text = L10n.t("photoLibrary.liveCloud", "实况照片的动态内容储存在 iCloud 中。") }
            else { text = L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。") }
            action = L10n.t("photoLibrary.download", "下载以查看")
        case let .downloading(percent):
            text = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent)
            action = L10n.t("alert.cancel", "取消")
        case .failure:
            if isVideo { text = L10n.t("photoLibrary.videoFailure", "无法播放此视频。") }
            else if isLive { text = L10n.t("photoLibrary.liveFailure", "无法载入实况照片的动态内容。") }
            else { text = L10n.t("photoLibrary.failure", "无法载入此照片。") }
            action = L10n.t("photoLibrary.retry", "重试")
        }
        message.stringValue = text
        button.title = action ?? ""
        button.isHidden = action == nil
        notice.isHidden = text.isEmpty
    }
}

extension SystemPhotoLibraryViewController {
    private var videoAvailable: Bool {
        libraryToolsAvailable && mediaScopeReady && selected?.isVideo == true && video.isSupported &&
            view.window != nil && view.window === NSApp.keyWindow
    }

    @objc func toggleVideoPlayback(_ sender: Any?) {
        guard hasAccess(), videoAvailable, matchesSelection(sender), let item = selected else { return }
        video.toggle(item, isCurrent: videoValidator(for: item))
        focusCanvas()
    }

    @objc private func stopVideo() { video.stop() }

    private func videoValidator(for item: LibraryImageItem) -> () -> Bool {
        { [weak self] in
            guard let self else { return false }
            return self.hasAccess() && self.videoAvailable && self.selected == item
        }
    }

    private func handleVideoKey(_ event: NSEvent) -> Bool {
        guard selected?.isVideo == true, let combo = KeyCombo(event: event) else { return false }
        if combo.modifiers.isEmpty, combo.keyCode == 53 {
            canvas.onEscape?()
            return true
        }
        if Shortcuts.action(for: event) == .playVideo || (combo.modifiers.isEmpty && [36, 76].contains(combo.keyCode)) {
            if !event.isARepeat { toggleVideoPlayback(nil) }
            return true
        }
        return false
    }

    private var livePhotoAvailable: Bool {
        mediaScopeReady && selected?.isLivePhoto == true && preview.member == nil && source is LibraryLivePhotoProviding
    }

    @objc func playLivePhoto(_ sender: Any?) {
        guard editor == nil, hasAccess(), livePhotoAvailable, matchesSelection(sender) else { return }
        if liveStatus != nil { stopLivePhoto() } else { requestLivePhoto(network: false) }
        focusCanvas()
    }

    private func requestLivePhoto(network: Bool) {
        guard editor == nil, hasAccess(), livePhotoAvailable, let item = selected,
              let provider = source as? LibraryLivePhotoProviding else { return }
        stopLivePhoto()
        let generation = liveGeneration
        liveStatus = network ? .downloading(0) : .loading
        renderNotice()
        let backing = canvas.convertToBacking(canvas.bounds).size
        let size = CGSize(width: max(1, backing.width.rounded(.up)), height: max(1, backing.height.rounded(.up)))
        let token = provider.requestLivePhoto(id: item.id, size: size, network: network) { [weak self] value in
            guard let self, self.isCurrentLiveRequest(generation, item), network, value.isFinite else { return }
            self.liveStatus = .downloading(Int((min(1, max(0, value)) * 100).rounded()))
            self.renderNotice()
        } completion: { [weak self] result in
            guard let self, self.isCurrentLiveRequest(generation, item) else { return }
            self.liveGeneration += 1
            self.liveRequest = nil
            switch result {
            case .photo(let photo): self.presentLivePhoto(photo)
            case .cloud: self.liveStatus = network ? .failure(network: true) : .cloud
            case .failure: self.liveStatus = .failure(network: network)
            }
            self.renderNotice()
        }
        if liveGeneration == generation { liveRequest = token } else { source.cancel(token) }
    }

    private func isCurrentLiveRequest(_ generation: Int, _ item: LibraryImageItem) -> Bool {
        liveGeneration == generation && selected == item && editor == nil && livePhotoAvailable && hasAccess()
    }

    private func presentLivePhoto(_ photo: PHLivePhoto) {
        let player = LibraryLivePhotoView(frame: .zero)
        player.translatesAutoresizingMaskIntoConstraints = false
        player.wantsLayer = true
        player.layer?.backgroundColor = NSColor.black.cgColor
        browser.addSubview(player, positioned: .above, relativeTo: canvas)
        NSLayoutConstraint.activate([
            player.topAnchor.constraint(equalTo: canvas.topAnchor),
            player.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            player.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            player.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
        ])
        browser.layoutSubtreeIfNeeded()
        liveView = player
        liveStatus = .ready
        player.play(photo) { [weak self, weak player] in
            guard let self, let player, self.liveView === player else { return }
            self.stopLivePhoto()
        }
    }

    private func stopLivePhoto() {
        liveGeneration += 1
        guard liveStatus != nil else { return }
        liveStatus = nil
        let request = liveRequest
        liveRequest = nil
        if let request { source.cancel(request) }
        let player = liveView
        liveView = nil
        player?.dismiss()
        renderNotice()
    }
}

extension SystemPhotoLibraryViewController {
    private var libraryToolsAvailable: Bool {
        !stopped && editor == nil && source.permission == .allowed
    }

    private var canShowDetails: Bool {
        guard let selected, preview.member == nil else { return false }
        return !selected.isVideo || mediaScopeReady
    }
    private var canUseSavedStill: Bool { selected?.isVideo == false && preview.member == nil }

    private func updateToolButtons() {
        let available = libraryToolsAvailable
        editButton.isEnabled = available && canUseSavedStill
        tools.playVideo.isHidden = selected?.isVideo != true || !video.isSupported
        tools.playVideo.isEnabled = videoAvailable
        tools.sort.isEnabled = available
        let sortDescription = [L10n.t("menu.sort", "排序方式"), sortTitle(sort.key),
                               sort.reversed ? reverseTitle : nil].compactMap { $0 }.joined(separator: " · ")
        tools.sort.toolTip = sortDescription
        tools.sort.setAccessibilityLabel(sortDescription)
        tools.info.isEnabled = available && canShowDetails
        tools.info.state = showsInfo ? .on : .off
        tools.info.contentTintColor = showsInfo ? .controlAccentColor : nil
        tools.share.isEnabled = available && canUseSavedStill && !shareBusy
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
        guard hasAccess(), libraryToolsAvailable, canShowDetails, let selected else { return }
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
            guard let self, self.detailsGeneration == generation, self.showsInfo, self.canShowDetails,
                  self.selected == item, self.editor == nil, self.hasAccess() else { return }
            self.detailsGeneration += 1
            self.cancelDetails = nil
            guard let details else {
                self.detailsLabel.stringValue = item.isVideo ? L10n.t("photoLibrary.detailsFailure", "无法载入信息。")
                    : L10n.t("photoLibrary.failure", "无法载入此照片。")
                return
            }
            var lines: [String] = []
            if let name = details.filename, !name.isEmpty {
                lines.append(L10n.t("exif.fileName", "名称") + "  " + name)
            }
            lines.append(L10n.t("exif.size", "尺寸") + "  " + "\(Int(details.pixelSize.width)) × \(Int(details.pixelSize.height))")
            if let duration = item.videoDuration, duration > 0 {
                lines.append(L10n.t("video.duration", "时长") + "  " + Video.timeText(duration))
            }
            for (title, date) in [(L10n.t("exif.date", "拍摄时间"), details.captureDate),
                                  (L10n.t("sort.modified", "修改时间"), details.modificationDate)] {
                if let date { lines.append(title + "  " + date.formatted(date: .abbreviated, time: .shortened)) }
            }
            self.detailsLabel.stringValue = lines.joined(separator: "\n")
        }
        if detailsGeneration == generation { cancelDetails = cancel }
    }

    @objc func exportOriginalResources(_ sender: Any?) {
        guard hasAccess(), libraryToolsAvailable, let item = selected, !item.isVideo, let window = view.window else { return }
        originals.choose(item: item, in: window) { [weak self] in
            guard let self, self.libraryToolsAvailable else { return false }
            return self.selected.map { $0 == item }
        }
    }

    private func resetToolRequests(preservingOriginals: Bool = false) {
        if !preservingOriginals { originals.cancel() }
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
        guard hasAccess(), libraryToolsAvailable, canUseSavedStill, let item = selected, !shareBusy, view.window != nil else { return }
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
