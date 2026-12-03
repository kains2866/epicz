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
    private var detailsPanel: InfoPanelView?
    private var sort = LibrarySortOrder()
    private let nameSortProgress = NSProgressIndicator()
    private var showsInfo = false
    private var suspendsDetails = false
    private var detailsGeneration = 0
    private var cancelDetails: (() -> Void)?
    private var focusGeneration = 0
    private var cancelFocusFile: (() -> Void)?
    private var focusFile: URL?
    var exportDirectory: URL?
    private(set) var photoExport: LibraryPhotoExport?
    private var exportMessage: String?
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
    private let canvas = ZoomableImageView()
    private let lutPreview = EpiczLUTRendering.Preview()
    private var lutPanel: EpiczLUTPanel?
    private var lutSelection: EpiczLUTPanel.Selection?
    private var lutPreviewFailure: (itemID: String, reason: String)?
    let inspect = ViewerInspectState()
    private let strip = FilmstripView()
    private let albums = NSPopUpButton()
    private let position = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let notice = NSStackView()
    private var centeredNotice: NSLayoutConstraint!
    private var noticeBesideDetails: [NSLayoutConstraint] = []
    private lazy var thumbnails = SystemPhotoLibraryFilmstrip(strip: strip, source: source)
    private var stripHeight: NSLayoutConstraint!

    private var albumID: String?
    private var assets: LibraryAssets?
    private var selected: LibraryImageItem?
    private var index = 0
    private var restoreSelection: (id: String, index: Int, paused: Status?)?
    private var loadGeneration = 0
    private var imageGeneration = 0
    private var request: Int32?
    private var stopped = false
    private var validatingSelection = false {
        didSet { clipboard.liveText?.suspendSelection(validatingSelection) }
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
        albums.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for child in [canvas, inspect.histogramView, strip, albums, position, tools, editButton, notice] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            browser.addSubview(child)
        }
        stripHeight = strip.heightAnchor.constraint(equalToConstant: FilmstripView.stripHeight)
        centeredNotice = notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor)
        NSLayoutConstraint.activate([
            albums.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            albums.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            albums.trailingAnchor.constraint(lessThanOrEqualTo: position.leadingAnchor, constant: -8),
            position.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            position.trailingAnchor.constraint(equalTo: tools.leadingAnchor, constant: -8),
            tools.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: -8),
            tools.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            editButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            editButton.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            canvas.topAnchor.constraint(equalTo: albums.bottomAnchor, constant: 6),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: strip.topAnchor),
            inspect.histogramView.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 16),
            inspect.histogramView.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stripHeight,
            centeredNotice,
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
        source.observe { [weak self] in self?.revalidateSelection() }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        suspendsDetails = false
        if showsInfo, !validatingSelection, detailsPanel?.isHidden != false, let selected { fetchDetails(selected) }
        updateToolButtons()
        focusCanvas()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        suspendsDetails = true
        clearDetails()
        cancelExport()
        clipboard.cancel()
        cancelSharing()
    }

    private func focusCanvas() {
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard editor == nil, let selected, hasAccess() else { return }
        let draft = SystemPhotoLibraryEditView(item: selected, provider: editing)
        editor = draft
        lutPanel?.close()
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
        canvas.onLUTSourceChange = { [weak self] in self?.refreshLUTPreview() }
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
            if self?.photoExport != nil { self?.cancelExport(); return }
            if self?.showsInfo == true { self?.toggleInfoPanel(nil) }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            case .lutPanel: self?.toggleLUTPanel(nil)
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .exportAs: self?.exportAs(nil)
            case .exportWatermarked: self?.exportWithWatermark(nil)
            case .exportPresets: self?.showExportPresets(nil)
            case .border: self?.addBorder(nil)
            case .copyText: self?.copyAllText(nil)
            default: break
            }
        }
        canvas.onImageSet = { [weak self] in self?.displayedImageChanged() }
        canvas.onLUTPreviewChange = canvas.onImageSet
        canvas.onKeyIntercept = { [weak self] event in
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .histogram: self?.toggleHistogram(nil); return true
            case .clipping: self?.toggleClipping(nil); return true
            case .focusPeaking: self?.toggleFocusPeaking(nil); return true
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share,
                 .exportAs, .exportWatermarked, .exportPresets, .border, .lutPanel, .copyText:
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
            return self.canvas.menu?.copy() as? NSMenu
        }
    }

    private func contextMenu(for item: LibraryImageItem) -> NSMenu {
        let menu = exportMenu(for: item)
        addCopyCommands(to: menu, for: item)
        for (command, selector) in [(ShortcutAction.histogram, #selector(toggleHistogram(_:))),
                                    (.clipping, #selector(toggleClipping(_:))),
                                    (.focusPeaking, #selector(toggleFocusPeaking(_:))),
                                    (.afPoint, #selector(toggleAFPoint(_:)))] {
            menu.addItem(withTitle: command.title, action: selector, keyEquivalent: "").target = self
        }
        return menu
    }

    private var canInspect: Bool { !stopped && editor == nil && canvas.currentImage != nil }

    private func displayedImageChanged() {
        inspect.histogramView.histogram = nil
        canvas.setInspectMask(nil)
        refreshInspection()
    }

    private func refreshInspection(notifyMissingFocus: Bool = false) {
        let image = canInspect ? canvas.inspectedImage : nil
        inspect.histogramView.isHidden = !inspect.showHistogram || image == nil
        inspect.refresh(on: canvas, image: image, canApply: { [weak self] in self?.hasAccess() == true })
        refreshFocusOverlay(notifyMissing: notifyMissingFocus)
    }

    /// Focus boxes come from a staged local copy of the rendition. Photos without a known
    /// coordinate mapping (edited versions, cloud-only files) draw nothing.
    private func refreshFocusOverlay(notifyMissing: Bool = false) {
        focusGeneration += 1
        let generation = focusGeneration
        cancelFocusFile?()
        cancelFocusFile = nil
        removeFocusFile()
        canvas.setAFBoxes([])
        guard inspect.showAF, canInspect, let item = selected, hasAccess() else { return }
        cancelFocusFile = details.prepareFocusFile(item: item) { [weak self] url in
            guard let self, self.focusGeneration == generation, self.selected == item,
                  self.editor == nil, self.hasAccess(), self.inspect.showAF else {
                if let url { Self.removeTemporaryDirectory(url) }
                return
            }
            self.cancelFocusFile = nil
            self.removeFocusFile()
            self.focusFile = url
            guard url != nil else {
                // No mapping and no local copy: say so instead of drawing nothing silently.
                if notifyMissing, self.photoExport == nil { self.showExportMessage(L10n.t("inspect.afNone", "这张照片没有记录对焦框")) }
                return
            }
            self.inspect.refresh(on: self.canvas, image: self.canvas.inspectedImage, afURL: url,
                                 canApply: { [weak self] in self?.hasAccess() == true }) {
                if notifyMissing, self.photoExport == nil {
                    self.showExportMessage($0.isEmpty ? L10n.t("inspect.afNone", "这张照片没有记录对焦框")
                                                      : L10n.t("inspect.afOn", "已显示相机对焦框"))
                }
            }
        }
    }

    private func removeFocusFile() {
        if let url = focusFile { Self.removeTemporaryDirectory(url) }
        focusFile = nil
    }

    private static func removeTemporaryDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @objc func toggleAFPoint(_ sender: Any?) {
        guard canInspect, hasAccess(), view.window != nil else { return }
        inspect.showAF.toggle()
        refreshInspection(notifyMissingFocus: inspect.showAF)
    }

    private func toggleInspection(_ flag: ReferenceWritableKeyPath<ViewerInspectState, Bool>) {
        guard canInspect, hasAccess() else { return }
        inspect[keyPath: flag].toggle()
        refreshInspection()
    }

    @objc func toggleHistogram(_ sender: Any?) { toggleInspection(\.showHistogram) }
    @objc func toggleClipping(_ sender: Any?) { toggleInspection(\.showClipping) }
    @objc func toggleFocusPeaking(_ sender: Any?) { toggleInspection(\.showPeaking) }

    @objc private func didBecomeActive() { refreshScope() }

    private func revalidateSelection() {
        validatingSelection = true
        clipboard.cancel()
        clearDetails()
        reload()
    }

    private func refreshScope(restoring pause: (id: String, status: Status?)? = nil) {
        guard hasAccess() else { return }
        // PhotoKit can narrow the accessible set without changing the mapped permission.
        if photoExport != nil && pause == nil {
            // Keep the selected version and sheet while the refreshed snapshot is checked by select(_:refresh:).
            revalidateSelection()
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
        lutPanel?.close()
        lutPanel = nil
        lutSelection = nil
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
            return available && selected != nil
        case #selector(togglePinned(_:)):
            menuItem.state = view.window?.level == .floating ? .on : .off
            return available && view.window != nil
        case #selector(exportAs(_:)), #selector(resizeAs(_:)), #selector(exportWithWatermark(_:)),
             #selector(showExportPresets(_:)), #selector(addBorder(_:)):
            return available && exportItem(for: menuItem) != nil && photoExport == nil
        case #selector(toggleLUTPanel(_:)): return available && (selected != nil || lutPanel?.window?.isVisible == true)
        case #selector(shareCurrent(_:)): return available && selected != nil && !shareBusy
        case #selector(copy(_:)), #selector(copyImage(_:)), #selector(copyFileNames(_:)), #selector(copyAllText(_:)):
            return canCopy(menuItem.action, sender: menuItem)
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && !protectsEditDraft
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor == nil
        case #selector(toggleFilmstrip(_:)): return !stopped && editor == nil
        case #selector(toggleHistogram(_:)): menuItem.state = inspect.showHistogram ? .on : .off
        case #selector(toggleClipping(_:)): menuItem.state = inspect.showClipping ? .on : .off
        case #selector(toggleFocusPeaking(_:)): menuItem.state = inspect.showPeaking ? .on : .off
        case #selector(toggleAFPoint(_:)): menuItem.state = inspect.showAF ? .on : .off
        default: return selected != nil && editor == nil
        }
        return canInspect && source.permission == .allowed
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
            defer {
                let needsDetails = self.validatingSelection && self.showsInfo && self.editor == nil
                self.validatingSelection = false
                if needsDetails, let selected = self.selected { self.fetchDetails(selected) }
            }
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map { snapshot.item(at: $0) }
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            let id = self.selected?.id ?? self.restoreSelection?.id
            let previousIndex = self.restoreSelection?.index ?? self.index
            let next = id.flatMap { snapshot.index(of: $0) } ?? min(previousIndex, snapshot.count - 1)
            self.populateMenu(available)
            if snapshot.count == 0 {
                self.clearSnapshot()
                self.show(.empty)
            } else {
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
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
        let restoredPause = restoreSelection?.id == item.id ? restoreSelection?.paused : nil
        let paused = same ? status.awaitingAction : restoredPause
        restoreSelection = nil
        selected = item
        editButton.isEnabled = true
        index = next
        if !sameVersion {
            resetToolRequests()
            canvas.menu = contextMenu(for: item)
            if showsInfo && editor == nil && !validatingSelection { fetchDetails(item) }
        }
        updateToolButtons()
        if !sameVersion { canvas.set(image: nil, resetToFit: true, isNew: false) }
        position.stringValue = L10n.f("photoLibrary.position", "%d / %d", next + 1, assets.count)
        let collection = strip.collectionView
        collection.selectionIndexPaths = [IndexPath(item: next, section: 0)]
        strip.scrollTo(index: next)
        // Reordering the same version must preserve its request and any pending user action.
        guard editor == nil, !sameVersion else { return }
        requestImage(network: false, restoring: paused)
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

    @objc func toggleLUTPanel(_ sender: Any?) {
        guard editor == nil, hasAccess(), let parent = view.window, parent.attachedSheet == nil else { return }
        if let panel = lutPanel, panel.window?.isVisible == true {
            panel.close()
            return
        }
        guard selected != nil else { return }
        let panel = lutPanel ?? EpiczLUTPanel()
        panel.onChange = { [weak self] selection in
            guard let self, self.hasAccess() else { return }
            self.lutSelection = selection
            self.refreshLUTPreview()
        }
        lutPanel = panel
        panel.show(attachedTo: parent, sender: sender)
    }

    private func refreshLUTPreview() {
        guard let original = canvas.unfilteredDisplayImage, let selection = lutSelection,
              libraryToolsAvailable, let item = selected else {
            lutPreview.cancel()
            if lutSelection == nil { clearLUTPreviewFailure() }
            if let original = canvas.unfilteredDisplayImage { canvas.setLUTPreview(nil, for: original) }
            return
        }
        lutPreview.request(image: original, selection: selection) { [weak self] result in
            guard let self, self.hasAccess(), self.editor == nil, self.selected == item,
                  self.canvas.unfilteredDisplayImage === original else { return }
            switch result {
            case .success(let image):
                self.clearLUTPreviewFailure()
                self.canvas.setLUTPreview(image, for: original)
            case .failure:
                self.canvas.setLUTPreview(nil, for: original)
                let reason = L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") + " · " + selection.asset.name
                self.lutPreviewFailure = (item.id, reason)
                if self.photoExport == nil { self.showExportMessage(reason) }
            }
        }
    }

    private func clearLUTPreviewFailure() {
        guard let reason = lutPreviewFailure?.reason else { return }
        lutPreviewFailure = nil
        if exportMessage == reason { showExportMessage(nil) }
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
        case SortKey.modified.rawValue: return .modificationDate
        case SortKey.name.rawValue: return .name
        default: return nil
        }
    }

    private var reverseTitle: String { L10n.t("photoLibrary.reverseOrder", "反向排序") }

    private func sortTitle(_ key: LibrarySortKey) -> String {
        switch key {
        case .libraryOrder: return L10n.t("photoLibrary.sortOrder", "图库顺序")
        case .captureDate: return SortKey.captureDate.title
        case .modificationDate: return SortKey.modified.title
        case .name: return SortKey.name.title
        }
    }

    func buildSortMenu() -> NSMenu {
        let menu = NSMenu()
        let choices = [(-1, sortTitle(.libraryOrder)), (SortKey.captureDate.rawValue, sortTitle(.captureDate)),
                       (SortKey.modified.rawValue, sortTitle(.modificationDate)),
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
        if showsInfo && !validatingSelection { fetchDetails(selected) }
        updateToolButtons()
    }

    private func clearDetails() {
        detailsGeneration += 1
        let cancel = cancelDetails
        cancelDetails = nil
        cancel?()
        if let panel = detailsPanel {
            panel.isHidden = true
            NSLayoutConstraint.deactivate(noticeBesideDetails)
            centeredNotice.isActive = true
            panel.clear(isVideo: false)
            panel.emptyMessage = nil
        }
    }

    private func makeDetailsPanel() -> InfoPanelView {
        let panel = InfoPanelView(frame: .zero)
        panel.identifier = NSUserInterfaceItemIdentifier("photoLibrary.details")
        panel.onReleaseFocus = { [weak self] in self?.focusCanvas() }
        browser.addSubview(panel, positioned: .below, relativeTo: notice)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 8),
            panel.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -8),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: canvas.bottomAnchor, constant: -8),
        ])
        let visibleCanvas = NSLayoutGuide()
        browser.addLayoutGuide(visibleCanvas)
        NSLayoutConstraint.activate([
            visibleCanvas.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 8),
            visibleCanvas.trailingAnchor.constraint(equalTo: panel.leadingAnchor, constant: -8),
            visibleCanvas.topAnchor.constraint(equalTo: canvas.topAnchor),
            visibleCanvas.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
        ])
        noticeBesideDetails = [notice.centerXAnchor.constraint(equalTo: visibleCanvas.centerXAnchor),
                               notice.widthAnchor.constraint(lessThanOrEqualTo: visibleCanvas.widthAnchor)]
        detailsPanel = panel
        return panel
    }

    private func fetchDetails(_ item: LibraryImageItem) {
        guard !suspendsDetails, hasAccess() else { return }
        detailsGeneration += 1
        let generation = detailsGeneration
        let panel = detailsPanel ?? makeDetailsPanel()
        panel.emptyMessage = L10n.t("photoLibrary.loading", "正在载入…")
        centeredNotice.isActive = false
        NSLayoutConstraint.activate(noticeBesideDetails)
        panel.isHidden = false
        let cancel = details.details(item: item) { [weak self, weak panel] details in
            guard let self, let panel, self.detailsGeneration == generation, self.showsInfo,
                  self.selected == item, self.editor == nil, self.hasAccess() else { return }
            self.detailsGeneration += 1
            self.cancelDetails = nil
            guard let details else {
                panel.emptyMessage = L10n.t("photoLibrary.failure", "无法载入此照片。")
                return
            }
            panel.showLibraryInfo(Self.photoInfo(for: details))
        }
        if detailsGeneration == generation { cancelDetails = cancel }
    }

    private static func photoInfo(for details: LibraryPhotoDetails) -> PhotoInfo {
        var info = PhotoInfo()
        info.title = details.title
        info.caption = details.caption
        info.captionIsBoilerplate = details.captionIsBoilerplate
        info.isFlat = true
        info.common = LibraryDetailsText.rows(for: details).map { ExifEntry(label: $0.label, value: $0.value) }
        if let location = details.location {
            let lat = location.latitude, lon = location.longitude
            let value = String(format: "%.4f° %@, %.4f° %@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W")
            info.common.append(ExifEntry(label: L10n.t("exif.location", "拍摄地点"), value: value,
                                         link: ChinaCoordinate.mapsURL(latitude: lat, longitude: lon), coordinate: (lat, lon)))
        }
        return info
    }

    var copyItem: LibraryImageItem? {
        guard libraryToolsAvailable, !validatingSelection, let window = view.window,
              window === NSApp.keyWindow, !(window.firstResponder is NSText) else { return nil }
        return selected
    }

    @objc private func copyWindowResigned(_ note: Notification) {
        if note.object as? NSWindow === view.window { clipboard.cancel() }
    }

    private func resetToolRequests() {
        cancelExport()
        canvas.menu = nil
        clipboard.reset()
        clearDetails()
        cancelSharing()
        focusGeneration += 1
        cancelFocusFile?()
        cancelFocusFile = nil
        removeFocusFile()
        canvas.setAFBoxes([])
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

extension SystemPhotoLibraryViewController {
    private func cancelExport() {
        let previous = photoExport
        photoExport = nil
        exportMessage = nil
        previous?.cancel()
        show(status)
    }

    private struct LUTUnavailable: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private func validatedExportLUT() throws -> EpiczLUTReference? {
        if let reason = lutPanel?.exportBlockReason { throw LUTUnavailable(reason: reason) }
        if let failure = lutPreviewFailure, failure.itemID == selected?.id { throw LUTUnavailable(reason: failure.reason) }
        return lutSelection?.exportReference
    }

    private func exportItem(for sender: Any?) -> LibraryImageItem? {
        if let origin = (sender as? NSMenuItem)?.representedObject as? LibraryImageItem {
            guard !validatingSelection, origin == selected else { return nil }
        }
        return selected
    }

    func beginExport(_ mode: SinglePhotoExportPanel.Mode, sender: Any?) {
        guard editor == nil, hasAccess(), let item = exportItem(for: sender), photoExport == nil,
              let window = view.window, window.attachedSheet == nil else { return }
        do { _ = try validatedExportLUT() }
        catch {
            showExportMessage(error.localizedDescription)
            return
        }
        let operation = LibraryPhotoExport()
        photoExport = operation
        exportMessage = nil
        show(status)
        operation.begin(item: item, provider: details, mode: mode, in: window, directory: exportDirectory,
                        initialLUT: { [weak self] in try self?.validatedExportLUT() }, isCurrent: { [weak self, weak operation] in
            guard let self, let operation else { return false }
            return self.photoExport === operation && self.selected == item && self.editor == nil && self.hasAccess()
        }) { [weak self] result in
            guard let self else { return }
            self.photoExport = nil
            do { self.showExportMessage(try result.get()) }
            catch { self.showExportMessage(error.localizedDescription) }
        }
    }

    private func showExportMessage(_ text: String?) {
        exportMessage = text
        show(status)
        guard let text else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.exportMessage == text else { return }
            self.exportMessage = nil
            self.show(self.status)
        }
    }
}
