import AppKit
import Photos

final class SystemPhotoLibraryViewController: NSViewController, NSMenuItemValidation {
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onAccessLost: ((LibraryPermission) -> Void)?

    private let editing: LibraryEditingProviding
    let originals = LibraryOriginalPanel()
    let details: LibraryDetailsProviding
    lazy var clipboard = LibraryPhotoClipboard(canvas: canvas)
    private(set) lazy var tools = SystemPhotoLibraryToolsView(target: self)
    private var detailsPanel: InfoPanelView?
    private var sort = LibrarySortOrder()
    private let nameSortProgress = NSProgressIndicator()
    private var showsInfo = false
    private var suspendsOverlays = false
    private var detailsGeneration = 0
    private var cancelDetails: (() -> Void)?
    var handoffEndpoints = LibraryHandoffEndpoints()
    private var handoff: LibraryPhotoHandoff?
    private var exportBusy: Bool { photoExport != nil || handoff != nil }
    private var focusGeneration = 0
    private var cancelFocusFile: (() -> Void)?
    private var focusItem: LibraryImageItem?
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
    let editButton = NSButton()
    private var editor: SystemPhotoLibraryEditView?
    var isEditingLibraryPhoto: Bool { editor != nil }
    var protectsEditDraft: Bool { editor?.protectsDraft == true }
    let preferences: UserDefaults
    let source: SystemLibraryProviding
    let canvas = ZoomableImageView()
    private let lutPreview = EpiczLUTRendering.Preview()
    private var lutPanel: EpiczLUTPanel?
    private var lutSelection: EpiczLUTPanel.Selection?
    private var lutPreviewFailure: (itemID: String, reason: String)?
    let inspect = ViewerInspectState()
    let strip = FilmstripView()
    let albums = NSPopUpButton()
    let position = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let notice = NSStackView()
    private var centeredNotice: NSLayoutConstraint!
    private var noticeBesideDetails: [NSLayoutConstraint] = []
    private lazy var thumbnails = SystemPhotoLibraryFilmstrip(strip: strip, source: source)
    private(set) var stripHeight: NSLayoutConstraint!

    private static let recentAlbumKey = "systemLibraryRecentAlbum"
    static let pagingZoomKey = "systemLibraryKeepPagingZoom"
    private var albumID: String?
    var toolbarVisible = true
    private(set) var stripVisible = true
    private(set) var toolbarBottom: NSLayoutConstraint!
    private(set) var canvasTop: NSLayoutConstraint!
    var peek: (frame: NSRect, minimum: NSSize, item: String, zoom: ZoomableImageView.ViewState)?
    var peekKey: (code: UInt16, time: TimeInterval)?
    var pendingZoom: ZoomableImageView.ViewState?
    var restoredPeekZoom: (id: String, zoom: ZoomableImageView.ViewState)?
    var isPeeking: Bool { peek != nil }
    var presentation: LibraryPresentationWindow?
    let slideshow = LibrarySlideshow()

    private(set) var assets: LibraryAssets?
    var comparison: LibraryPhotoComparison?
    var beforeAfterSubject: LibraryImageItem?
    private var pausedCanvas: (item: LibraryImageItem, status: Status)?
    private var returningViewport: (item: LibraryImageItem, state: ZoomableImageView.ViewState)?
    private var resumeOnAppearance = false
    private(set) var selected: LibraryImageItem?
    private var selection = LibraryFilmstripSelection()
    private var scopeGeneration = 0
    private(set) var filmstripMenuTarget: LibraryMenuTarget? {
        didSet { clipboard.invalidate(oldValue) }
    }
    var contextAsset: LibraryImageItem? { selectionAvailable ? filmstripMenuTarget?.item : nil }
    // Consumers capture these IDs before beginning work, then revalidate the asset when reading it.
    var orderedSelectionIDs: [String] { selectionAvailable ? selection.orderedIDs : [] }
    var displayedAsset: LibraryImageItem? { selectionAvailable ? selected : nil }
    private var selectionAvailable: Bool { libraryToolsAvailable && !validatingSelection && assets != nil }
    private(set) var index = 0
    var restoreSelection: (id: String, index: Int, paused: Status?)?
    private var loadGeneration = 0
    private var imageGeneration = 0
    private(set) var request: Int32?
    private(set) var stopped = false
    private var validatingSelection = false {
        didSet { clipboard.liveText?.suspendSelection(validatingSelection) }
    }

    enum Status {
        case ready, loading, empty, cloud, downloading(Int), failure(network: Bool)

        var awaitingAction: Status? {
            switch self {
            case .cloud, .failure: return self
            default: return nil
            }
        }
    }
    private(set) var status = Status.loading

    convenience init(source: SystemLibraryProviding, preferences: UserDefaults = .standard) {
        self.init(source: source, editing: SystemPhotoLibraryEditing(), details: SystemPhotoLibraryDetails(), preferences: preferences)
    }

    convenience init(source: SystemLibraryProviding, editing: LibraryEditingProviding) {
        self.init(source: source, editing: editing, details: SystemPhotoLibraryDetails())
    }

    convenience init(source: SystemLibraryProviding, details: LibraryDetailsProviding) {
        self.init(source: source, editing: SystemPhotoLibraryEditing(), details: details)
    }

    init(source: SystemLibraryProviding, editing: LibraryEditingProviding, details: LibraryDetailsProviding, preferences: UserDefaults = .standard) {
        self.preferences = preferences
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
        toolbarBottom = canvas.topAnchor.constraint(equalTo: albums.bottomAnchor, constant: 6)
        canvasTop = canvas.topAnchor.constraint(equalTo: view.topAnchor)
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
            toolbarBottom,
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
        albumID = preferences.string(forKey: Self.recentAlbumKey)
        source.observe { [weak self] in self?.revalidateSnapshot() }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if resumeOnAppearance {
            resumeOnAppearance = false
            if displayedAsset != nil { resumeCanvas() }
        }
        suspendsOverlays = false
        if showsInfo, !validatingSelection, detailsPanel?.isHidden != false, let selected { fetchDetails(selected) }
        refreshInspection()
        updateToolButtons()
        focusCanvas()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        suspendsOverlays = true
        finishTemporaryPreview()
        stopSlideshow()
        originals.cancel()
        resumeOnAppearance = comparison != nil
        endComparison(resume: false)
        clearDetails()
        refreshInspection()
        clipboard.cancel()
        cancelBatch()
        cancelExport()
        cancelSharing()
    }

    func focusCanvas() {
        if let comparison { comparison.focus(); return }
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard !isPeeking, let selected = displayedAsset, view.window?.attachedSheet == nil, hasAccess() else { return }
        stopSlideshow()
        endComparison(resume: false)
        let draft = SystemPhotoLibraryEditView(item: selected, albumID: albumID, provider: editing, details: details)
        draft.exportDirectory = exportDirectory
        editor = draft
        lutPanel?.close()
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
        canvas.onPeekBegin = { [weak self] in self?.beginPeek() ?? false }
        canvas.onPeekEnd = { [weak self] in self?.endPeek() }
        canvas.onSlideshow = { [weak self] in self?.toggleSlideshow(nil) }
        canvas.onEscape = { [weak self] in
            guard let self else { return }
            if self.isPeeking { self.canvas.endPeek(); return }
            if self.slideshow.active { self.stopSlideshow(); return }
            if let batch = self.batch { batch.stop(); return }
            if self.exportBusy { self.cancelExport(preservingPublishedResult: true); return }
            if self.originals.isBusy { self.originals.cancel(); return }
            if self.selection.members.count > 1 { self.select(self.index) }
            else if self.showsInfo { self.toggleInfoPanel(nil) }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            case .lutPanel: self?.toggleLUTPanel(nil)
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .edit: self?.openInEditor(nil)
            case .reveal: self?.revealInFinder(nil)
            case .wallpaper: self?.setWallpaper(nil)
            case .exportAs: self?.exportAs(nil)
            case .exportWatermarked: self?.exportWithWatermark(nil)
            case .exportPresets: self?.showExportPresets(nil)
            case .border: self?.addBorder(nil)
            case .copyText: self?.copyAllText(nil)
            default: break
            }
        }
        configurePresentationKeys()
        canvas.onImageSet = { [weak self] in self?.displayedImageChanged() }
        canvas.onLUTPreviewChange = canvas.onImageSet
        canvas.onKeyIntercept = { [weak self] event in
            if self?.handlePresentationKey(event) == true || self?.handleComparisonKey(event) == true { return true }
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .histogram: self?.toggleHistogram(nil); return true
            case .clipping: self?.toggleClipping(nil); return true
            case .focusPeaking: self?.toggleFocusPeaking(nil); return true
            case .afPoint: self?.toggleAFPoint(nil); return true
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share,
                 .exportAs, .exportWatermarked, .exportPresets, .border, .lutPanel, .copyText,
                 .edit, .reveal, .wallpaper, .peek, .slideshow:
                return false
            default:
                return true
            }
        }
        strip.collectionView.prepareDrag = { [weak self] index, ready in
            guard let self, self.selectionAvailable, let assets = self.assets, (0..<assets.count).contains(index) else { return {} }
            let item = assets.item(at: index)
            let albumID = self.albumID
            var cancelled = false
            let cancel = PreparedLibraryFile.request(item, from: self.details) { [weak self] result in
                guard !cancelled, let self, self.isInCurrentScope(item, albumID: albumID) else { return }
                do {
                    let file = try result.get()
                    ready(LibraryFilePromise(file: file, item: item, albumID: albumID, provider: self.details).makeProvider())
                } catch {
                    self.finishExport(.failure(error))
                    ready(nil)
                }
            }
            return { cancelled = true; cancel() }
        }
        thumbnails.onNativeSelection = { [weak self] paths, preferred in
            guard let self, self.selectionAvailable, let assets = self.assets else { return }
            self.filmstripMenuTarget = nil
            let next = self.selection.adopt(paths, preferred: preferred, displayed: self.index, in: assets)
            if self.comparison?.grid != nil { self.showComparisonItem(next, in: assets); return }
            self.endComparison(resume: self.selected == assets.item(at: next))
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
            return self.contextMenu(for: target.item, target: target)
        }
    }

    private var canInspect: Bool { !suspendsOverlays && displayedAsset != nil && canvas.currentImage != nil }

    private func displayedImageChanged() {
        inspect.histogramView.histogram = nil
        canvas.setInspectMask(nil)
        refreshInspection()
    }

    private func refreshInspection(notifyMissingFocus: Bool = false) {
        let image = canInspect ? canvas.inspectedImage : nil
        inspect.histogramView.isHidden = !inspect.showHistogram || image == nil
        inspect.refresh(on: canvas, image: image, preservesAF: true, canApply: { [weak self] in
            guard let self else { return false }
            return self.hasAccess() && self.canInspect
        })
        refreshFocusOverlay(notifyMissing: notifyMissingFocus)
    }

    /// Focus boxes come from a staged local copy of the rendition. Photos without a known
    /// coordinate mapping (edited versions, cloud-only files) draw nothing.
    private func refreshFocusOverlay(notifyMissing: Bool = false) {
        guard inspect.showAF, canInspect, !canvas.isShowingDraft, let item = displayedAsset, hasAccess() else {
            clearFocusOverlay()
            return
        }
        guard focusItem != item else { return }
        clearFocusOverlay()
        focusItem = item
        let generation = focusGeneration
        var replied = false
        let cancel = details.prepareFocusFile(item: item) { [weak self] file in
            replied = true
            let prepared = file.map { PreparedLibraryFile($0.url) }
            guard let self, self.focusGeneration == generation, self.hasAccess(), self.canInspect else { return }
            self.cancelFocusFile = nil
            guard let file, let prepared else {
                if notifyMissing { self.showFocusResult([]) }
                return
            }
            self.inspect.queue.async { [weak self] in
                let boxes = AFPointReader.read(url: prepared.url, orientation: file.orientation)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.focusGeneration == generation, self.hasAccess(), self.canInspect else { return }
                    self.canvas.setAFBoxes(boxes)
                    if notifyMissing { self.showFocusResult(boxes) }
                }
            }
        }
        if !replied, focusGeneration == generation { cancelFocusFile = cancel }
    }

    private func showFocusResult(_ boxes: [CGRect]) {
        guard !exportBusy, batch == nil else { return }
        showExportMessage(boxes.isEmpty ? L10n.t("inspect.afNone", "这张照片没有记录对焦框")
                                        : L10n.t("inspect.afOn", "已显示相机对焦框"))
    }

    private func clearFocusOverlay() {
        focusGeneration += 1
        let cancel = cancelFocusFile
        cancelFocusFile = nil
        focusItem = nil
        cancel?()
        canvas.setAFBoxes([])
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

    func revalidateSnapshot() {
        editButton.isEnabled = false
        comparison?.view.isHidden = true
        validatingSelection = true
        photoExport?.setSuspended(true)
        slideshow.cancelDeadline()
        filmstripMenuTarget = nil
        strip.collectionView.cancelPendingClick()
        // A presented share already holds URLs. Close the picker while the accessible scope is unknown.
        if batch?.validatingHandoff == true { batch?.stop() }
        if shareBusy { cancelSharing() }
        clipboard.cancel()
        clearDetails()
        refreshInspection()
        reload()
    }

    private func refreshScope(restoring pause: (id: String, status: Status?)? = nil) {
        guard hasAccess() else { return }
        // PhotoKit can narrow the accessible set without changing the mapped permission.
        if (exportBusy || batch != nil || originals.isBusy) && pause == nil {
            // Keep the selected version and sheet while the refreshed snapshot is checked by reload().
            revalidateSnapshot()
            return
        }
        if comparison != nil {
            comparison?.view.isHidden = true
            validatingSelection = true
        }
        clearSnapshot(rememberSelection: true, preservingComparison: comparison != nil)
        if let pause, restoreSelection?.id == pause.id { restoreSelection?.paused = pause.status }
        populateMenu([])
        show(.loading)
        reload()
    }

    func hasAccess() -> Bool {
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
        if isViewLoaded { finishTemporaryPreview(); stopSlideshow() }
        if presentation?.viewer === self { presentation?.viewer = nil }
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

    func acceptsContext(_ sender: Any?) -> Bool {
        guard let target = (sender as? NSMenuItem)?.representedObject as? LibraryContextTarget else { return true }
        guard target.viewer === self, libraryToolsAvailable, !validatingSelection else { return false }
        // A filmstrip right-click acts on its clicked member while that context is current.
        if target.batchScope != nil { return validCommandScope(sender) }
        if let menuTarget = target.menuTarget { return menuTarget === filmstripMenuTarget }
        return selected == target.asset
    }

    // A retained menu item's weak target may disappear. This selector exists only on library viewers.
    @objc func performLibraryContextCommand(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? LibraryContextTarget, acceptsContext(sender) else { return }
        NSApp.sendAction(target.action, to: self, from: sender)
    }

    @objc func rotateCW(_ sender: Any?) { if editCommandsAvailable { editor?.turnRight() } }
    @objc func rotateCCW(_ sender: Any?) { if editCommandsAvailable { editor?.turnLeft() } }
    @objc func straighten(_ sender: Any?) { if editCommandsAvailable { editor?.beginCrop() } }
    @objc func saveRotation(_ sender: Any?) { if editCommandsAvailable { editor?.saveEdit() } }
    @objc func exportDraftCopy(_ sender: Any?) { if editCommandsAvailable { editor?.exportDraftCopy() } }

    private var editCommandsAvailable: Bool {
        guard !stopped, source.permission == .allowed, let window = view.window else { return false }
        return window === NSApp.keyWindow && window.attachedSheet == nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard acceptsContext(menuItem) else { return false }
        if let valid = validateComparison(menuItem) { return valid }
        let available = libraryToolsAvailable
        let action = (menuItem.representedObject as? LibraryContextTarget)?.action ?? menuItem.action
        switch action {
        case #selector(selectAll(_:)): return canSelectAll
        case #selector(rotateCW(_:)), #selector(rotateCCW(_:)):
            return editCommandsAvailable && editor?.canAdjust == true
        case #selector(straighten(_:)):
            return editCommandsAvailable && editor?.canStartCrop == true
        case #selector(saveRotation(_:)), #selector(exportDraftCopy(_:)):
            return editCommandsAvailable && editor?.canSubmitDraft == true
        case #selector(setSortKey(_:)):
            let key = sortKey(tag: menuItem.tag)
            menuItem.state = key == sort.key ? .on : .off
            return available && key != nil
        case #selector(toggleSortReversed(_:)):
            menuItem.state = sort.reversed ? .on : .off
            return available
        case #selector(toggleInfoPanel(_:)):
            menuItem.state = showsInfo ? .on : .off
            return available && selected != nil && !isPeeking
        case #selector(togglePinned(_:)):
            menuItem.state = view.window?.level == .floating ? .on : .off
            return available && view.window != nil
        case #selector(revealInFinder(_:)), #selector(openInEditor(_:)), #selector(setWallpaper(_:)):
            menuItem.title = handoffTitle(for: action)
            return available && displayedAsset != nil && !exportBusy && batch == nil && !shareBusy && !originals.isBusy
        case #selector(openCopyWith(_:)):
            return available && displayedAsset != nil && !exportBusy && batch == nil && !shareBusy && !originals.isBusy
        case #selector(exportAs(_:)), #selector(resizeAs(_:)), #selector(exportWithWatermark(_:)),
             #selector(showExportPresets(_:)), #selector(addBorder(_:)):
            return canStartBatch(menuItem)
        case #selector(toggleLUTPanel(_:)): return available && (selected != nil || lutPanel?.window?.isVisible == true)
        case #selector(shareCurrent(_:)): return canStartBatch(menuItem)
        case #selector(copySelectedNames(_:)): return canStartBatch(menuItem) && copyItem != nil
        case #selector(copy(_:)), #selector(copyImage(_:)), #selector(copyFileNames(_:)), #selector(copyAllText(_:)):
            return canCopy(action, sender: menuItem)
        case #selector(exportOriginalResources(_:)): return canStartOriginals(menuItem)
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && !protectsEditDraft
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor == nil
        case #selector(toggleToolbar(_:)):
            menuItem.state = toolbarVisible ? .on : .off
            return available && !isPeeking
        case #selector(toggleLibraryPagingZoom(_:)):
            menuItem.state = preferences.bool(forKey: Self.pagingZoomKey) ? .on : .off
            return available
        case #selector(toggleSlideshow(_:)):
            menuItem.title = slideshow.active ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : L10n.t("menu.slideshow", "幻灯片放映")
            return available && (slideshow.active || (assets?.count ?? 0) > 1)
        case #selector(toggleFilmstrip(_:)):
            menuItem.state = stripVisible ? .on : .off
            return available && !isPeeking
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
        guard editor == nil, !isPeeking, next != albumID, hasAccess() else { return }
        stopSlideshow()
        albumID = next
        preferences.set(next, forKey: Self.recentAlbumKey)
        clearSnapshot()
        show(.loading)
        focusCanvas()
        reload()
    }

    private func clearSnapshot(rememberSelection: Bool = false, preservingComparison: Bool = false) {
        if !preservingComparison { endComparison(resume: false) }
        let previous = selected.map { ($0.id, index, status.awaitingAction) } ?? restoreSelection
        if !rememberSelection { selection = LibraryFilmstripSelection() }
        filmstripMenuTarget = nil
        cancelImage()
        selected = nil
        assets = nil
        pendingZoom = nil
        if !rememberSelection { restoredPeekZoom = nil }
        resetToolRequests(preservingOriginals: rememberSelection)
        editButton.isEnabled = false
        restoreSelection = rememberSelection ? previous : nil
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
                if let draft = self.editor, !draft.canContinue(with: nil) { self.dismissEdit() }
                self.originals.cancel()
                if self.preferences.string(forKey: Self.recentAlbumKey) == id {
                    self.preferences.removeObject(forKey: Self.recentAlbumKey)
                }
                self.albumID = nil
                self.clearSnapshot(rememberSelection: true)
                self.canvas.endPeek()
                self.stopSlideshow()
                self.populateMenu(available)
                self.show(.loading)
                self.reload()
                return
            }
            let wasValidating = self.validatingSelection
            defer { self.validatingSelection = false }
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map { snapshot.item(at: $0) }
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            let id = self.selected?.id ?? self.restoreSelection?.id
            let previousIndex = self.restoreSelection?.index ?? self.index
            self.populateMenu(available)
            if snapshot.count < 2 { self.stopSlideshow() }
            if snapshot.count == 0 {
                self.canvas.endPeek()
                self.clearSnapshot()
                self.show(.empty)
            } else {
                self.selection.reconcile(in: snapshot)
                if let target = self.filmstripMenuTarget,
                   snapshot.index(of: target.item.id).map(snapshot.item(at:)) != target.item {
                    self.filmstripMenuTarget = nil
                }
                let previewIndex = self.restoredPeekZoom.flatMap { snapshot.index(of: $0.id) }
                let next = previewIndex ?? id.flatMap(snapshot.index(of:))
                    ?? self.selection.nearest(to: previousIndex) ?? min(previousIndex, snapshot.count - 1)
                if self.selection.members.isEmpty || (previewIndex != nil && self.selection.members[next] == nil) {
                    _ = self.selection.pick(next, modifiers: [], displayed: next, in: snapshot)
                }
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
                let originalIsCurrent = self.originals.item.map { item in
                    snapshot.index(of: item.id).map(snapshot.item(at:)) == item
                } ?? false
                if !originalIsCurrent { self.originals.cancel() }
                self.display(next, in: snapshot, preservingOriginals: originalIsCurrent)
                if originalIsCurrent { self.originals.resumeConfirmedExport() }
                self.validatingSelection = false
                self.reconcileComparison(in: snapshot)
                if wasValidating {
                    self.photoExport?.setSuspended(false)
                    if self.showsInfo, let selected = self.selected { self.fetchDetails(selected) }
                    self.refreshInspection()
                    self.updateToolButtons()
                }
                self.updateSlideshow()
            }
        }
    }

    func select(_ clicked: Int, modifiers: NSEvent.ModifierFlags = []) {
        guard selectionAvailable, let assets, (0..<assets.count).contains(clicked) else { return }
        filmstripMenuTarget = nil
        if let comparison, comparison.grid != nil {
            showComparisonItem(clicked, in: assets); return
        }
        let wasComparing = comparison != nil
        endComparison(resume: false)
        let next = selection.pick(clicked, modifiers: modifiers, displayed: index, in: assets)
        let resume = wasComparing && selected == assets.item(at: next)
        display(next, in: assets)
        if resume { resumeCanvas() }
    }

    func restorePreviewItem(_ next: Int) {
        guard selectionAvailable, let assets else { return }
        if selection.members[next] != nil { display(next, in: assets, selectionChanged: false) }
        else { select(next) }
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

    private func display(_ next: Int, in assets: LibraryAssets, selectionChanged: Bool = true, preservingOriginals: Bool = false) {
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
            resetToolRequests(preservingOriginals: preservingOriginals)
            if !selectionChanged { refreshCommandMenu() }
            if showsInfo && editor == nil && !validatingSelection { fetchDetails(item) }
        }
        updateToolButtons()
        if !sameVersion {
            if !isPeeking && !slideshow.active && preferences.bool(forKey: Self.pagingZoomKey) {
                if canvas.debugHasImage { pendingZoom = canvas.viewState }
            } else { pendingZoom = nil }
            canvas.set(image: nil, resetToFit: true, isNew: false)
        }
        if let restored = restoredPeekZoom, restored.id == item.id {
            if canvas.debugHasImage { canvas.applyViewState(restored.zoom) } else { pendingZoom = restored.zoom }
        }
        restoredPeekZoom = nil
        position.stringValue = L10n.f("photoLibrary.position", "%d / %d", next + 1, assets.count)
        if selectionChanged { syncSelection() }
        strip.scrollTo(index: next)
        // Reordering the same version must preserve its request and any pending user action.
        guard editor == nil, comparison == nil, !sameVersion else { return }
        requestImage(network: false, restoring: paused)
    }

    func navigate(_ delta: Int, bounce: Bool) {
        guard selectionAvailable, let assets, delta != 0 else { return }
        if let comparison {
            if comparison.grid != nil { navigateComparison(delta, in: assets); return }
            endComparison(resume: true)
        }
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
    @objc func zoomIn(_ sender: Any?) { zoomTarget.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { zoomTarget.zoomOut() }
    @objc func zoomFit(_ sender: Any?) { zoomTarget.fit(animate: true) }
    @objc func zoomActual(_ sender: Any?) { zoomTarget.actualSize() }
    @objc func toggleFilmstrip(_ sender: Any?) {
        guard editor == nil else { return }
        guard !isPeeking else { return }
        stripVisible.toggle()
        updateLayout()
        if !strip.isHidden { strip.scrollTo(index: index) }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        comparison?.resize()
    }

    func suspendCanvas(preserveViewport: Bool) {
        if preserveViewport, let selected, canvas.currentImage != nil { returningViewport = (selected, canvas.viewState) }
        else { returningViewport = nil }
        if let selected, let pause = status.awaitingAction { pausedCanvas = (selected, pause) }
        cancelImage()
        clipboard.reset()
        canvas.set(image: nil, resetToFit: true, isNew: false)
        canvas.isHidden = true
        show(.ready)
    }

    func endComparison(resume: Bool) {
        guard let current = comparison else { return }
        comparison = nil
        beforeAfterSubject = nil
        current.stop()
        canvas.isHidden = false
        if resume, !stopped, !validatingSelection {
            focusCanvas()
            resumeCanvas()
        }
    }

    private func resumeCanvas() {
        let pause = pausedCanvas?.item == selected ? pausedCanvas?.status : nil
        pausedCanvas = nil
        requestImage(network: false, restoring: pause)
    }

    func displayComparisonItem(_ item: LibraryImageItem, preserveSelection: Bool = false) {
        guard let assets, let next = assets.index(of: item.id) else { return }
        filmstripMenuTarget = nil
        if !preserveSelection { _ = selection.pick(next, modifiers: [], displayed: index, in: assets) }
        display(next, in: assets)
    }

    private var zoomTarget: ZoomableImageView {
        guard let comparison, !comparison.renditions.isEmpty else { return canvas }
        return comparison.renditions[comparison.active].image
    }

    func cancelImage() {
        imageGeneration += 1
        if let request { source.cancel(request) }
        request = nil
    }

    func requestImage(network: Bool, restoring paused: Status? = nil, automaticDownload: Bool = true) {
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
                if first {
                    if self.isPeeking { self.fitPeekWindow() }
                    else if let zoom = self.pendingZoom { self.canvas.applyViewState(zoom) }
                    self.pendingZoom = nil
                }
                if let returning = self.returningViewport {
                    self.returningViewport = nil
                    if returning.item == item { self.canvas.applyViewState(returning.state) }
                }
                if final { self.clipboard.scheduleAnalysis() }
            case .cloud:
                self.request = nil
                if let paused {
                    self.show(paused)
                } else if network {
                    self.show(.failure(network: true))
                } else if automaticDownload || self.slideshow.active {
                    self.requestImage(network: true)
                } else { self.show(.cloud) }
            case .failure:
                self.request = nil
                self.show(paused ?? .failure(network: network))
            }
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        if let batch { batch.stop(); return }
        if exportBusy { cancelExport(preservingPublishedResult: true); return }
        switch status {
        case .cloud: requestImage(network: true)
        case .failure(let network): requestImage(network: network)
        case .downloading:
            if slideshow.active { stopSlideshow() }
            else { cancelImage(); show(.cloud) }
        default: return
        }
        focusCanvas()
    }

    func show(_ next: Status) {
        status = next
        updateSlideshow()
        let text: String
        var action: String?
        switch next {
        case .ready: text = slideshow.paused ? L10n.t("msg.slidePaused", "已暂停 · 单击继续") : ""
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
        if exportBusy || exportMessage != nil {
            message.stringValue = exportMessage ?? L10n.t("msg.exporting", "导出中…")
            button.title = L10n.t("alert.cancel", "取消")
            button.isHidden = !exportBusy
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
    var libraryToolsAvailable: Bool {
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

    func updateToolButtons() {
        let available = libraryToolsAvailable
        tools.slideshow.isEnabled = available && (slideshow.active || (assets?.count ?? 0) > 1)
        let slideTitle = slideshow.active ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : L10n.t("menu.slideshow", "幻灯片放映")
        tools.slideshow.image = NSImage(systemSymbolName: slideshow.active ? "stop.fill" : "play.fill", accessibilityDescription: slideTitle)
        tools.slideshow.setAccessibilityLabel(slideTitle)
        tools.slideshow.toolTip = slideshow.active ? slideTitle + " · " + L10n.t("video.playTip", "播放 / 暂停（回车）") : slideTitle
        tools.sort.isEnabled = available
        let sortDescription = [L10n.t("menu.sort", "排序方式"), sortTitle(sort.key),
                               sort.reversed ? reverseTitle : nil].compactMap { $0 }.joined(separator: " · ")
        tools.sort.toolTip = sortDescription
        tools.sort.setAccessibilityLabel(sortDescription)
        tools.info.isEnabled = available && selected != nil
        tools.info.state = showsInfo ? .on : .off
        tools.info.contentTintColor = showsInfo ? .controlAccentColor : nil
        tools.share.isEnabled = canStartBatch(nil)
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
        guard editor == nil, !isPeeking, hasAccess(), let selected else { return }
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
            setDetailsVisible(false, panel: panel)
            panel.clear(isVideo: false)
            panel.emptyMessage = nil
        }
    }

    func updateDetailsPresentation() {
        guard let panel = detailsPanel else { return }
        setDetailsVisible(showsInfo && selected != nil && !validatingSelection && !suspendsOverlays
                          && !isPeeking && editor == nil, panel: panel)
    }

    private func setDetailsVisible(_ visible: Bool, panel: InfoPanelView) {
        panel.isHidden = !visible
        if visible {
            centeredNotice.isActive = false
            NSLayoutConstraint.activate(noticeBesideDetails)
        } else {
            NSLayoutConstraint.deactivate(noticeBesideDetails)
            centeredNotice.isActive = true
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
        guard !suspendsOverlays, displayedAsset == item, hasAccess() else { return }
        detailsGeneration += 1
        let generation = detailsGeneration
        let panel = detailsPanel ?? makeDetailsPanel()
        panel.emptyMessage = L10n.t("photoLibrary.loading", "正在载入…")
        updateDetailsPresentation()
        let cancel = details.details(item: item) { [weak self, weak panel] details in
            guard let self, let panel, self.detailsGeneration == generation, self.showsInfo,
                  self.displayedAsset == item, self.hasAccess() else { return }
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

    private func canStartOriginals(_ sender: Any?) -> Bool {
        !originals.isBusy && !exportBusy && batch == nil && !shareBusy && commandAsset(sender) != nil
    }

    @objc func exportOriginalResources(_ sender: Any?) {
        guard canStartOriginals(sender), let item = commandAsset(sender), let window = view.window else { return }
        originals.choose(item: item, in: window) { [weak self] in
            guard let self, self.libraryToolsAvailable else { return false }
            if self.validatingSelection { return nil }
            return self.source.isCurrent(item)
        }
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
        if note.object as? NSWindow === view.window {
            filmstripMenuTarget = nil
            clipboard.cancel()
        }
    }

    private func resetToolRequests(preservingOriginals: Bool = false) {
        if !preservingOriginals { originals.cancel() }
        canvas.menu = nil
        cancelBatch()
        clipboard.reset()
        cancelExport()
        clearDetails()
        cancelSharing()
        clearFocusOverlay()
    }

    private var shareAnchor: NSView { tools.share.isHiddenOrHasHiddenAncestor ? canvas : tools.share }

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
        let albumID = self.albumID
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
                guard self.displayedAsset == item, self.albumID == albumID,
                      (try? self.details.validateCurrent(item, albumID: albumID)) != nil else {
                    Self.removeShareDirectory(for: url)
                    self.finishShare()
                    return
                }
                let dismiss = self.presentShare([url], self.shareAnchor) { [weak self] in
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
        if let selected { canvas.menu = contextMenu(for: selected) }
    }

    func batchScope(target: LibraryMenuTarget? = nil) -> LibraryBatchScope? {
        guard let assets, !selection.members.isEmpty else { return nil }
        return LibraryBatchScope(assets: assets, members: selection.members, generation: scopeGeneration, albumID: albumID, target: target,
                                 title: albums.titleOfSelectedItem ?? L10n.t("photoLibrary.allPhotos", "所有照片"))
    }

    private func canStartBatch(_ sender: Any?) -> Bool {
        displayedAsset != nil && batch == nil && !exportBusy && !shareBusy && !originals.isBusy && acceptsContext(sender) && validCommandScope(sender)
    }

    private func commandScope(_ sender: Any?) -> LibraryBatchScope? {
        let origin = (sender as? NSMenuItem)?.representedObject
        return (origin as? LibraryContextTarget)?.batchScope ?? (origin as? LibraryBatchScope)
    }

    private func validCommandScope(_ sender: Any?) -> Bool {
        guard let scope = commandScope(sender) else { return true }
        guard scope.albumID == albumID else { return false }
        if scope.members.count == 1, let context = (sender as? NSMenuItem)?.representedObject as? LibraryContextTarget {
            return selection.members.count == 1 && selected == context.asset
        }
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
        guard copyItem != nil, acceptsContext(sender) else { return }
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
              let scope = commandScope(sender) ?? batchScope() else { return true }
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
                let result = await operation.run(choice, items: items, albumID: currentAlbum, provider: self.details) { index in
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
                guard !stopped, self.hasAccess(), self.selectionAvailable, self.albumID == currentAlbum,
                      self.view.window === window else { return }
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
                    let dismiss = self.presentShare(result.files.map(\.1), self.shareAnchor) { [weak self, files] in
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

    private func cancelExport(preservingPublishedResult: Bool = false) {
        let previous = photoExport
        photoExport = nil
        if let previous, !previous.cancel(), preservingPublishedResult {
            photoExport = previous
            return
        }
        exportMessage = nil
        let previousHandoff = handoff
        handoff = nil
        previousHandoff?.cancel()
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

    func beginExport(_ mode: SinglePhotoExportPanel.Mode, sender: Any?) {
        guard canStartBatch(sender), let item = displayedAsset,
              let window = view.window, window.attachedSheet == nil else { return }
        if beginBatch(.export(mode), sender: sender) { return }
        batchMessage = nil
        do { _ = try validatedExportLUT() }
        catch {
            showExportMessage(error.localizedDescription)
            return
        }
        let operation = LibraryPhotoExport()
        photoExport = operation
        exportMessage = nil
        show(status)
        operation.begin(item: item, albumID: albumID, provider: details, mode: mode, in: window, directory: exportDirectory,
                        initialLUT: { [weak self] in try self?.validatedExportLUT() }, isCurrent: { [weak self, weak operation] in
            guard let self, let operation else { return false }
            return self.photoExport === operation && self.selected == item && self.editor == nil && self.hasAccess()
        }) { [weak self] result in
            guard let self else { return }
            self.photoExport = nil
            self.finishExport(result)
        }
    }

    private func finishExport(_ result: Result<String?, Error>) {
        do { showExportMessage(try result.get()) }
        catch { showExportMessage(error.localizedDescription) }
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

    func commandAsset(_ sender: Any?) -> LibraryImageItem? {
        guard acceptsContext(sender), let displayedAsset else { return nil }
        return ((sender as? NSMenuItem)?.representedObject as? LibraryContextTarget)?.asset ?? displayedAsset
    }

    func chooseHandoffApp(remember: Bool, sender: Any?) {
        guard !exportBusy, batch == nil, !shareBusy, !originals.isBusy, let item = commandAsset(sender), let window = view.window,
              window.attachedSheet == nil else { return }
        ViewerViewController.pickApplication(in: window) { [weak self] app in
            guard let self, self.commandAsset(sender) == item else { return }
            if remember { ViewerViewController.storedEditorAppURL = app }
            self.beginHandoff(.open(app), sender: sender)
        }
    }

    private func isInCurrentScope(_ item: LibraryImageItem, albumID: String?) -> Bool {
        guard selectionAvailable, self.albumID == albumID, let assets, let index = assets.index(of: item.id) else { return false }
        return assets.item(at: index) == item && source.isCurrent(item)
    }

    func beginHandoff(_ action: LibraryHandoffEndpoints.Action, sender: Any? = nil) {
        guard !exportBusy, batch == nil, !shareBusy, !originals.isBusy, let item = commandAsset(sender), let window = view.window,
              window.attachedSheet == nil else { return }
        let albumID = self.albumID
        let operation = LibraryPhotoHandoff()
        handoff = operation
        exportMessage = nil
        operation.dismissPanel = handoffEndpoints.chooseFolder(window) { [weak self, weak window, weak operation] folder in
            guard let self, let operation, self.handoff === operation else { return }
            operation.dismissPanel = nil
            guard let folder, let window, self.isInCurrentScope(item, albumID: albumID) else { self.cancelExport(); return }
            self.show(self.status)
            let access = LibraryPhotoHandoff.FolderAccess(folder)
            operation.write(item: item, albumID: albumID, provider: self.details, folder: folder) { [weak self, weak window, weak operation] result in
                guard let self, let operation, self.handoff === operation else { return }
                do {
                    let file = try result.get()
                    guard let window, self.isInCurrentScope(item, albumID: albumID) else { self.cancelExport(); return }
                    self.handoffEndpoints.deliver(action, file, window) { [weak self, weak operation] error in
                        defer { withExtendedLifetime(access) {} }
                        guard let self, let operation, self.handoff === operation else { return }
                        self.handoff = nil
                        self.finishExport(error.map { .failure($0) } ?? .success(nil))
                    }
                } catch {
                    self.handoff = nil
                    self.finishExport(.failure(error))
                }
            }
        }
    }
}
