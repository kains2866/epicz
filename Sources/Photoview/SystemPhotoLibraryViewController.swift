import AppKit
import Photos

final class SystemPhotoLibraryViewController: NSViewController, NSMenuItemValidation, GalleryHost {
    let gallery = ThumbnailGalleryCoordinator()
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onAccessLost: ((LibraryPermission) -> Void)?

    private let editing: LibraryEditingProviding
    let originals = LibraryOriginalPanel()
    let details: LibraryDetailsProviding
    lazy var clipboard = LibraryPhotoClipboard(canvas: canvas, canAnalyze: { [weak self] in self?.canUseCanvasPhoto == true })
    private(set) lazy var tools = SystemPhotoLibraryToolsView(target: self)
    var helpContext: ContextHelp {
        if let comparison { return comparison.grid == nil ? .beforeAfter : .compare }
        if let draft = editorHost.current {
            guard draft.canAdjust else { return .edit([]) }
            if !draft.canStartCrop { return .crop }
            var actions: [ShortcutAction] = [.rotateCW, .rotateCCW, .straighten, .lutPanel]
            if draft.canSaveDraft { actions.append(.saveRotation) }
            if draft.canSubmitDraft { actions.append(.exportAs) }
            return .edit(actions)
        }
        if liveEditor != nil { return .edit([]) }
        if slideshow.active { return .slideshow(library: true) }
        if searchIsMounted, view.window?.firstResponder is NSTextView { return .search }
        guard let selected else { return .empty }
        func viewerHelp(_ context: ContextHelp) -> ContextHelp {
            guard reviewView != nil else { return context }
            var lines = context.lines + ContextHelp.keys([.cleanup])
            if video.status == nil, liveStatus == nil { lines.append(ContextHelp.closeCleanup) }
            return .commands(lines)
        }
        if selected.isVideo { return viewerHelp(.video(library: true, gallery: canEnterGallery)) }
        func available(_ action: Selector) -> Bool {
            validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
        }
        var actions: [ShortcutAction] = []
        if available(#selector(playLivePhoto(_:))) { actions.append(.playLive) }
        if available(#selector(toggleLUTPanel(_:))) { actions.append(.lutPanel) }
        if exportCommands(nil).isEnabled(.export) { actions.append(.exportAs) }
        if canZoomToEye { actions.append(.zoomEye) }
        if available(#selector(toggleCompare(_:))) { actions.append(.compare) }
        if available(#selector(toggleBeforeAfter(_:))) { actions.append(.beforeAfter) }
        return viewerHelp(.browse(actions, multiple: available(#selector(compareSelection(_:))),
                                  canRate: source.supportsNativeRatings && writableProperties(nil) != nil, gallery: canEnterGallery))
    }
    private var detailsPanel: InfoPanelView?
    private let detailsLayout = ViewerInfoPanelCoordinator()
    private var dockedDetailsTop: NSLayoutConstraint?
    private var detailsAboveVideoBar: NSLayoutConstraint?
    /// Flipic-local picks, color labels and fallback ratings (issue #39); tests inject an isolated store.
    var picksStore: LibraryPicksStore
    private(set) var browsingPicks = LibraryPicksState()
    private var filterSelection = LibraryPickFilterSelection()
    private var picksRevision = 0
    private var baseAssets: LibraryAssets?
    private var dateTimelineGeneration = 0
    private var dateTimelineWork: DispatchWorkItem?
    private var picksObserver: NSObjectProtocol?
    private(set) var lastWriteFailure: String?
    /// Production presents a sheet alert; tests inject a recorder instead of UI.
    var presentWriteFailure: ((String) -> Void)?
    private var sort = LibrarySortOrder()
    private var hasExplicitSort = false
    private var pendingSort: LibrarySortOrder?
    private var requestedHDR = false
    private var pendingHDRAsset: String?
    private let nameSortProgress = NSProgressIndicator()
    private var showsInfo = false
    private var suspendsOverlays = false
    /// The pending panel read. Only the request for the current asset may fill the panel.
    private let detailsRequest = InfoRequestSlot()
    private var flashGeneration = 0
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
    private var deletionOperation: UUID? {
        didSet { if isViewLoaded { updateToolButtons() } }
    }
    private weak var deletionSheet: NSWindow?
    var presentDeletionAlert: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { alert, window, finish in
        alert.beginSheetModal(for: window) { response in
            DispatchQueue.main.async { finish(response) }
        }
    }
    var presentShare: (LibraryShareFiles, NSView, @escaping () -> Void) -> () -> Void = LibrarySharePresentation.present
    private let browser = NSView()
    private static let playbackBarInset: CGFloat = 8
    private lazy var canvasTrailing = canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor)
    private var pagingControls: ViewerPagingControls!
    private let pagingHint = ViewerMessageHUD(interactive: false)
    private var hidePagingHint: DispatchWorkItem?
    private lazy var pagingHintBelowLive = pagingHint.topAnchor.constraint(greaterThanOrEqualTo: liveButton.bottomAnchor, constant: 6)
    private lazy var controlVisibility = ViewerControlVisibility(
        targets: { [weak self] in self?.browseHoverTargets($0) ?? [] },
        requiredZones: { [weak self] in self?.showsSearchChrome == true ? [.top] : [] },
        availableZones: { [weak self] in self?.browseZones ?? [] },
        livePointer: { [weak self] in
            guard let view = self?.browser, let window = view.window, window.isKeyWindow else { return nil }
            return view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        },
        targetFrame: { [weak self] in $0.convert($0.bounds, to: self?.browser) }
    ) { [weak self] _, _ in
        self?.syncBrowseVisibility(animated: true)
    }
    private lazy var browseBar = buildBrowseBar()
    private let ratingBadge = ViewerRatingBadge()
    private lazy var ratingAboveBar = ratingBadge.bottomAnchor.constraint(lessThanOrEqualTo: browseBar.topAnchor, constant: -8)
    private var detailsAboveBar: NSLayoutConstraint?
    private lazy var editorHost = LibraryEditHost(browser: browser)
    private var editor: SystemPhotoLibraryEditView? { editorHost.current }
    var leaveDecision: (() -> SystemPhotoLibraryEditView.LeaveDecision)?
    private var pendingEditTarget: String?
    private var createdPhotoID: String?
    private var locatingCopy = 0

    private func cancelCopyLookup() {
        guard locatingCopy > 0 else { return }
        createdPhotoID = nil
        locatingCopy = 0
    }
    private let writebackHint = ViewerMessageHUD(interactive: false)
    private var writebackAssetID: String?
    private var hideWritebackHint: DispatchWorkItem?
    var isEditingLibraryPhoto: Bool { liveEditor != nil || editorHost.isEditing }
    private(set) var liveEditor: LiveEditSheet?
    var protectsEditDraft: Bool { liveEditor != nil || editor?.protectsDraft == true }
    let preferences: UserDefaults
    let source: SystemLibraryProviding
    let canvas = ZoomableImageView()
    private let viewerLUT = ViewerLUTCoordinator()
    private var lutPreviewHUD: ViewerLUTPreviewHUD!
    private static let lutPreviewOffset: CGFloat = 48
    private lazy var lutPreviewTop = lutPreviewHUD.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: Self.lutPreviewOffset)
    private var lutPreviewFailure: (itemID: String, reason: String)?
    let inspect = ViewerInspectState()
    let strip = FilmstripView()
    let titleBar = LibraryChromeOverlay()
    let titleMetadata = LibraryChromeOverlay()
    static let titleBarHeight: CGFloat = 43
    let albums = NSPopUpButton()
    let filenameHUD = ViewerFilenameHUD()
    var filename: NSTextField { filenameHUD.label }
    lazy var albumLeading = albums.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor, constant: 78)
    lazy var titleCenter = albums.centerYAnchor.constraint(equalTo: titleBar.topAnchor, constant: 16)
    lazy var filenameLeading = filenameHUD.leadingAnchor.constraint(equalTo: positionHUD.trailingAnchor)
    lazy var filenameWidth = filenameHUD.widthAnchor.constraint(equalToConstant: 0)
    private var filenameGeneration = 0
    private var filenameLookup: Int?
    let positionHUD = ViewerFilenameHUD()
    var position: NSTextField { positionHUD.label }
    lazy var searchPositionWidth = position.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
    var searchPositionMinimumWidth: CGFloat {
        guard let scope = searchRemembered?.assets ?? assets, scope.count > 0 else { return 0 }
        return positionHUD.textWidth(for: preview.position(scope.count - 1, of: scope.count))
    }
    private lazy var preview = LibraryPairPreview(source: source)
    private lazy var video = LibraryVideoPlayback(source: source, canvas: canvas, titleBar: titleBar)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let notice = NSStackView()
    private var centeredNotice: NSLayoutConstraint!
    private var noticeBesideDetails: [NSLayoutConstraint] = []
    private var feedbackBesideDetails: [NSLayoutConstraint] = []
    private lazy var thumbnails = SystemPhotoLibraryFilmstrip(strip: strip, source: source)
    private(set) var stripHeight: NSLayoutConstraint!

    var recognizeSearchImage: @Sendable (CGImage, EpiczPhotoSearch.Mode) async throws -> EpiczPhotoSearch.Analysis = { image, mode in
        try await PhotoSearchVision.analyze(image, mode: mode)
    }

    private static let recentAlbumKey = "systemLibraryRecentAlbum"
    static let pagingZoomKey = "systemLibraryKeepPagingZoom"
    lazy var searchController: LibrarySearchController = {
        let controller = LibrarySearchController(
            engine: LibrarySearchEngine(source: source, analyzer: { [weak self] item, mode in
                await self?.searchAnalysis(item, mode: mode) ?? nil
            }),
            onResults: { [weak self] in self?.applySearchResults($0) },
            onClear: { [weak self] in self?.restoreSearchScope() },
            onNoResults: { },
            onError: { [weak self] _ in
                self?.flashMessage(L10n.t("photoSearch.error", "无法搜索照片"))
            }
        )
        controller.onUnmount = { [weak self] in
            guard let self else { return }
            self.updateSearchLayout()
            // Restore the pre-search selection before a deferred sort takes its snapshot.
            DispatchQueue.main.async { [weak self] in self?.applyPendingSort() }
            if !self.stopped { self.focusCanvas() }
        }
        return controller
    }()
    private struct SearchRestore {
        var assets: LibraryAssets
        let selection: LibraryFilmstripSelection
        let selected: LibraryImageItem?
        let index: Int
        let paused: Status?
        let viewport: ZoomableImageView.ImageViewport
        let member: LibraryResourcePair.Member?
    }
    private var searchRemembered: SearchRestore?
    private var searchRestorePending = false
    private var searchScopeGeneration: UInt = 0
    private struct SearchViewport {
        let item: LibraryImageItem
        let state: ZoomableImageView.ImageViewport
        let member: LibraryResourcePair.Member?
        let paused: Status?
    }
    private var pendingSearchViewport: SearchViewport?

    private var albumID: String?
    private(set) var stripVisible = true { didSet { updateBrowseBar() } }
    let overlayArea = NSLayoutGuide()
    lazy var overlaysBelowToolbar = overlayArea.topAnchor.constraint(greaterThanOrEqualTo: titleBar.bottomAnchor)
    var peek: (frame: NSRect, minimum: NSSize, item: String, zoom: ZoomableImageView.ViewState)? {
        didSet {
            lutPreviewHUD.usesPhotosPeekLayout = isPeeking
            lutPreviewTop.constant = isPeeking ? 6 : Self.lutPreviewOffset
            writebackHint.isHidden = isPeeking || hideWritebackHint == nil
            updateToolButtons()
        }
    }
    var restoresPeekItem = true
    var peekKey: (code: UInt16, time: TimeInterval)?
    var pendingZoom: ZoomableImageView.ViewState?
    var restoredPeekZoom: (id: String, zoom: ZoomableImageView.ViewState)?
    var isPeeking: Bool { peek != nil }
    var presentation: LibraryPresentationWindow?
    let slideshow = LibrarySlideshow()
    let slideHint = ViewerMessageHUD()
    var hideSlideHint: DispatchWorkItem?
    var pointerTracking: NSTrackingArea?
    var hideSlideControls: DispatchWorkItem?
    var slideControlsVisible = false
    lazy var canvasAboveStrip = canvas.bottomAnchor.constraint(equalTo: strip.topAnchor)
    lazy var canvasToBottom = canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor)

    private(set) var assets: LibraryAssets? {
        didSet { slideshowHasMultiplePhotos = nil }
    }
    var slideshowHasMultiplePhotos: Bool?
    var comparison: LibraryPhotoComparison? {
        didSet {
            if comparison != nil { pagingCadence.reset() }
            updateBrowseBar()
        }
    }
    var beforeAfterSubject: LibraryImageItem?
    private var pausedCanvas: (item: LibraryImageItem, status: Status)?
    private var returningViewport: (item: LibraryImageItem, state: ZoomableImageView.ImageViewport)?
    private var resumeOnAppearance = false
    private(set) var selected: LibraryImageItem? {
        didSet { if selected != oldValue { refreshFilename() } }
    }

    private var sharedSort: LibrarySortOrder? {
        let followsFinder = preferences.object(forKey: "sortFollowsFinder") as? Bool ?? (preferences.object(forKey: "sortKey") == nil)
        if followsFinder { return LibrarySortOrder() }
        guard let key = sortKey(tag: preferences.integer(forKey: "sortKey")) else { return nil }
        return LibrarySortOrder(key: key, reversed: preferences.bool(forKey: "sortReversed"))
    }

    private var prefersHDR: Bool {
        guard #available(macOS 14, *), ImageLoader.hdrActive, let screen = view.window?.screen else { return false }
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1
    }

    private func adoptPendingSort() -> Bool {
        guard !stopped, !hasExplicitSort, !isEditingLibraryPhoto, !searchController.isMounted,
              !slideshow.active, !isPeeking, let pendingSort else { return false }
        self.pendingSort = nil
        guard pendingSort != sort else { return false }
        sort = pendingSort
        return true
    }

    func applyPendingSort() {
        if adoptPendingSort() { reload() }
    }

    @objc private func settingsDidChange(_ note: Notification) {
        switch ViewerSettingsChange.read(note) {
        case .sort:
            guard !hasExplicitSort else { return }
            pendingSort = sharedSort
            applyPendingSort()
        case .backdrop:
            canvas.monoBackdrop = ZoomableImageView.backdropStyle == .glass
            canvas.refreshBackdrop()
        case .hdr:
            if isEditingLibraryPhoto {
                pendingHDRAsset = requestedHDR != prefersHDR ? selected?.id : nil
                return
            }
            guard requestedHDR != prefersHDR, libraryToolsAvailable, preview.member == nil, mediaScopeReady,
                  status == .ready || status == .loading else { return }
            requestImage(network: false, automaticDownload: false, localOnly: true)
        case .fileName: refreshFilename()
        case .toolbar: updateLayout()
        case .thumbs:
            let offset = strip.contentView.bounds.minX
            strip.cancelCentering()
            thumbnails.reloadThumbnails()
            strip.applyThumbSize(height: stripHeight)
            view.layoutSubtreeIfNeeded()
            strip.restoreViewport(offset, for: index)
        case .rating: updateRatingBadge()
        case .infoDock:
            updateDetailsLayout()
            view.layoutSubtreeIfNeeded()
        default: break
        }
    }

    private func refreshFilename() {
        filenameGeneration += 1
        let showsName = preferences.object(forKey: "showFileName") as? Bool ?? true
        guard let selected, showsName, !stopped, source.permission == .allowed else { setFilename(nil); return }
        if let member = preview.member { setFilename(member.filename); return }
        setFilename(nil)
        // Keep one title read outstanding per viewer. Its completion picks up the latest selection.
        guard filenameLookup == nil else { return }
        let generation = filenameGeneration
        filenameLookup = generation
        source.filename(for: selected) { [weak self] name in
            guard let self, self.filenameLookup == generation else { return }
            self.filenameLookup = nil
            guard !self.stopped, self.source.permission == .allowed else { return }
            if generation == self.filenameGeneration { self.setFilename(name) }
            else { self.refreshFilename() }
        }
    }

    private func setFilename(_ name: String?) {
        filenameHUD.setDisplayedName(name)
        if name != nil, view.window?.firstResponder === strip.collectionView {
            NSAccessibility.post(element: strip.collectionView, notification: .valueChanged)
        }
        view.needsLayout = true
    }
    private var membershipAlbums: [LibraryAlbum] = []
    private var membershipMenuSignature: [String]?
    private var membershipMenuLimited = false
    private var membershipSnapshotReady = false
    lazy var membershipCommands = LibraryMembershipCommands(provider: source.membershipProvider)
    private var selection = LibraryFilmstripSelection() {
        didSet { selectionContainsOnlyPhotos = nil }
    }
    private var scopeGeneration = 0
    private var selectionContainsOnlyPhotos: Bool?
    private(set) var filmstripMenuTarget: LibraryMenuTarget? {
        didSet { clipboard.invalidate(oldValue) }
    }
    var contextAsset: LibraryImageItem? { selectionAvailable ? filmstripMenuTarget?.item : nil }
    // Consumers capture these IDs before beginning work, then revalidate the asset when reading it.
    var orderedSelectionIDs: [String] { selectionAvailable ? selection.orderedIDs : [] }
    var displayedAsset: LibraryImageItem? { selectionAvailable ? selected : nil }
    private var selectionAvailable: Bool { libraryToolsAvailable && !validatingSelection && assets != nil }
    private(set) var index = 0
    private var restoreSelection: (item: LibraryImageItem, index: Int, paused: LibraryImageStatus?)?
    private var loadGeneration = 0
    private var scopeLoadPending = false
    /// A revalidation requested while a snapshot is already in flight; the
    /// arriving snapshot supersedes it, so only one reload runs at a time.
    private var pendingScopeReload = false
    private let canvasRequest = LibraryCanvasRequest()
    var pagingCadence = PagingCadence()
    #if DEBUG || PAGING_TRACE
    let pagingTrace = PagingTrace.make()
    private var navigationID = 0
    private var requestTrace: PagingTrace.Scope?
    #endif
    typealias PageFadeSource = (item: LibraryImageItem, frame: ZoomableImageView.FadeFrame)
    // Only the current local paging request may use this detached outgoing frame.
    private var pageFadeSource: PageFadeSource?
    // A skipped page can pass the candidate on, but never its permission to display it.
    private var pendingPageSource: PageFadeSource?
    private struct InterruptedRequest {
        let item: LibraryImageItem
        let network: Bool
        let paused: Status?
        let automaticDownload: Bool
    }
    private var restartAfterScopeCheck: InterruptedRequest?
    private var pageFadeValidation: DispatchWorkItem?
    private var posterValidation: DispatchWorkItem?
    private var posterValidationID: UUID?
    private var delayingPageNotice = false
    var request: Int32? { canvasRequest.token }
    private(set) var stopped = false
    /// The displayed frame stays local while search or review owns the canvas.
    private var keepsDisplayLocal = false
    private var validatingSelection = false {
        didSet { clipboard.liveText?.suspendSelection(validatingSelection) }
    }

    typealias Status = LibraryImageStatus
    private(set) var status = LibraryImageStatus.loading
    private var mediaScopeReady = false
    private lazy var liveButton: NSButton = {
        let button = NSButton(title: L10n.t("live.badge", "实况"),
                              image: NSImage(systemSymbolName: "livephoto", accessibilityDescription: nil) ?? NSImage(),
                              target: self, action: #selector(playLivePhoto(_:)))
        button.bezelStyle = .rounded
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        button.toolTip = ShortcutAction.playLive.title
        button.setAccessibilityLabel(ShortcutAction.playLive.title)
        return button
    }()
    private lazy var livePlayback = LibraryLivePhotoPlayback(source: source)
    private var liveStatus: LibraryImageStatus? { livePlayback.status }
    private var liveView: LibraryLivePhotoView? { livePlayback.view }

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
        self.picksStore = LibraryPicksStore(libraryIdentifier: source.libraryIdentifier)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 850, height: 600))
        browser.frame = view.bounds
        browser.autoresizingMask = [.width, .height]
        view.addSubview(browser)
        albums.target = self
        albums.action = #selector(changeAlbum(_:))
        albums.setAccessibilityLabel(L10n.t("photoLibrary.albums", "相簿"))
        albums.cell?.lineBreakMode = .byTruncatingTail
        albums.controlSize = .small
        filename.identifier = NSUserInterfaceItemIdentifier("library.filename")
        filenameHUD.setDisplayedName(nil)
        nameSortProgress.identifier = NSUserInterfaceItemIdentifier("photoLibrary.nameSortProgress")
        nameSortProgress.style = .spinning
        nameSortProgress.controlSize = .small
        nameSortProgress.isIndeterminate = true
        nameSortProgress.isHidden = true
        nameSortProgress.setAccessibilityLabel(SortKey.name.title + " · " + L10n.t("photoLibrary.loading", "正在载入…"))
        tools.auxiliary.insertArrangedSubview(nameSortProgress, at: 0)
        position.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        position.alignment = .center
        positionHUD.identifier = NSUserInterfaceItemIdentifier("photoLibrary.positionHUD")
        canvas.wantsLayer = true
        canvas.monoBackdrop = ZoomableImageView.backdropStyle == .glass
        canvas.allowsBackdrop = true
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
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        video.bar.onToggle = { [weak self] in
            guard let self else { return }
            if view.window?.firstResponder is NSText { focusCanvas() }
            toggleVideoPlayback(video.bar)
        }
        video.bar.focusFallback = canvas
        video.onActivityChanged = { [weak self] in self?.updateBrowseBar() }
        for child in [albums, positionHUD, filenameHUD, tools.auxiliary] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            titleMetadata.addSubview(child)
        }
        for child in [titleMetadata, tools] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            titleBar.addSubview(child)
        }
        for child in [canvas, inspect.histogramView, titleBar, liveButton, video.bar, browseBar, ratingBadge, notice] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            browser.addSubview(child)
        }
        pagingControls = ViewerPagingControls(target: self, previous: #selector(navigateBackward(_:)),
                                              next: #selector(navigateForward(_:)), in: browser, canvas: canvas)
        tools.corner.installSearchOverlay(in: browser) { [weak self] in
            self?.updateSearchPlacement()
            self?.updateDetailsLayout()
        }
        slideHint.install(in: browser)
        browser.addSubview(pagingHint, positioned: .below, relativeTo: notice)
        browser.addSubview(writebackHint, positioned: .below, relativeTo: notice)
        stripHeight = strip.heightAnchor.constraint(equalToConstant: FilmstripView.stripHeight)
        thumbnails.onTimelineNavigate = { [weak self] index in
            guard let self, !self.scopeLoadPending, self.editor == nil, !self.isPeeking else { return }
            self.select(index, modifiers: [])
        }
        browser.addLayoutGuide(overlayArea)
        // The saved-edit confirmation uses the first row of the overlay.
        lutPreviewHUD = canvas.installLUTPreviewHUD(showsSavedVersion: true) { [weak self] in
            guard let self, self.hasAccess() else { return }
            self.viewerLUT.panel?.clearSelection()
            self.focusCanvas()
        }
        lutPreviewTop.isActive = true
        let preferredTop = overlayArea.topAnchor.constraint(equalTo: canvas.topAnchor)
        preferredTop.priority = .defaultLow
        centeredNotice = notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor)
        filenameWidth.priority = .defaultHigh + 1
        let histogramBottom = inspect.histogramView.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14)
        inspect.bottomConstraint = histogramBottom
        histogramBottom.priority = .defaultHigh
        let ratingCenter = ratingBadge.centerXAnchor.constraint(equalTo: canvas.centerXAnchor)
        let ratingBottom = ratingBadge.bottomAnchor.constraint(equalTo: strip.topAnchor, constant: -14)
        ratingCenter.priority = .defaultLow
        ratingBottom.priority = .defaultHigh
        let pagingHintTop = pagingHint.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: 4)
        pagingHintTop.priority = .defaultHigh
        NSLayoutConstraint.activate([
            titleBar.topAnchor.constraint(equalTo: view.topAnchor),
            titleBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titleBar.heightAnchor.constraint(equalToConstant: Self.titleBarHeight),
            titleMetadata.topAnchor.constraint(equalTo: titleBar.topAnchor),
            titleMetadata.bottomAnchor.constraint(equalTo: titleBar.bottomAnchor),
            titleMetadata.leadingAnchor.constraint(equalTo: titleBar.leadingAnchor),
            titleMetadata.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor),
            albumLeading, titleCenter,
            albums.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
            filenameLeading,
            filenameHUD.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            positionHUD.leadingAnchor.constraint(equalTo: albums.trailingAnchor, constant: 8),
            filenameWidth, searchPositionWidth,
            positionHUD.centerYAnchor.constraint(equalTo: filenameHUD.centerYAnchor),
            tools.auxiliary.leadingAnchor.constraint(equalTo: filenameHUD.trailingAnchor, constant: 4),
            tools.auxiliary.centerYAnchor.constraint(equalTo: position.centerYAnchor),
            canvas.topAnchor.constraint(equalTo: view.topAnchor),
            preferredTop, overlaysBelowToolbar,
            liveButton.leadingAnchor.constraint(equalTo: overlayArea.leadingAnchor, constant: 16),
            liveButton.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: 6),
            overlayArea.topAnchor.constraint(greaterThanOrEqualTo: browser.safeAreaLayoutGuide.topAnchor),
            overlayArea.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            overlayArea.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            overlayArea.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvasTrailing,
            canvasAboveStrip,
            video.bar.bottomAnchor.constraint(equalTo: strip.topAnchor, constant: -8),
            inspect.histogramView.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 16),
            histogramBottom,
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stripHeight,
            browseBar.bottomAnchor.constraint(equalTo: strip.topAnchor, constant: -8),
            ratingBadge.leadingAnchor.constraint(greaterThanOrEqualTo: canvas.leadingAnchor, constant: 12),
            ratingBadge.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -12),
            ratingCenter, ratingBottom,
            pagingHintTop,
            pagingHint.leadingAnchor.constraint(equalTo: overlayArea.leadingAnchor, constant: 12),
            pagingHint.trailingAnchor.constraint(lessThanOrEqualTo: overlayArea.trailingAnchor, constant: -12),
            writebackHint.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: 4),
            writebackHint.centerXAnchor.constraint(equalTo: overlayArea.centerXAnchor),
            writebackHint.widthAnchor.constraint(lessThanOrEqualTo: overlayArea.widthAnchor, constant: -24),
            centeredNotice,
            notice.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -16),
        ] + ViewerTitleLayout.cornerConstraints(for: tools, in: titleBar))
        // Keep fixed-width controls in the window even when the docked canvas is narrower.
        for bar in [browseBar, video.bar] as [NSView] {
            let leading = bar.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: Self.playbackBarInset)
            let trailing = bar.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -Self.playbackBarInset)
            let center = bar.centerXAnchor.constraint(equalTo: canvas.centerXAnchor)
            leading.priority = .dragThatCannotResizeWindow
            trailing.priority = .dragThatCannotResizeWindow
            center.priority = .dragThatCannotResizeWindow - 1
            NSLayoutConstraint.activate([leading, trailing, center])
        }
        tools.corner.showBrowsingControls(ViewerViewController.showToolbar)
        updateToolButtons()
        refreshShortcutTips()
        populateMenu([])
        show(.loading)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard !stopped else { return }
        configureInput()
        updatePointerTracking()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshShortcutTips),
                                               name: Shortcuts.didChange, object: nil)
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateDetailsLayout),
                                               name: NSView.frameDidChangeNotification, object: view)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsDidChange(_:)),
                                               name: SettingsWindowController.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowCommandContextChanged(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowSheetChanged(_:)),
                                               name: NSWindow.willBeginSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowSheetChanged(_:)),
                                               name: NSWindow.didEndSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stopMotion),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        guard hasAccess() else { return }
        albumID = preferences.string(forKey: Self.recentAlbumKey)
        sort = sharedSort ?? LibrarySortOrder()
        refreshBrowsingPicks()
        picksObserver = NotificationCenter.default.addObserver(forName: LibraryPicksStore.didChangeNotification,
                                                               object: nil, queue: .main) { [weak self] notification in
            guard let self, let store = notification.object as? LibraryPicksStore,
                  store.libraryIdentifier == self.picksStore.libraryIdentifier else { return }
            self.picksRevision &+= 1
            self.refreshBrowsingPicks()
            if store === self.picksStore { self.refreshPickViews() }
        }
        if let provider = membershipCommands.provider {
            membershipCommands.didCommit = { [weak self] plan, window in
                guard let self, !self.stopped, window.isVisible, self.view.window === window, window.contentViewController === self,
                      plan.reversing != nil || plan.intent.sourceAlbumID == self.albumID,
                      self.source.permission == .allowed, self.source.canEditAlbumMembership else { return }
                self.showWritebackHint(for: nil, message: LibraryMembershipText.receipt(for: plan))
            }
            membershipCommands.canPresent = { [weak self] window in
                guard let self, !self.stopped, self.view.window === window, window.attachedSheet == nil else { return false }
                return window === NSApp.keyWindow
            }
            NotificationCenter.default.addObserver(self, selector: #selector(albumMembershipChanged(_:)),
                                                   name: SystemPhotoLibraryMembership.didChange, object: provider)
        }
        source.observe { [weak self] ids in
            guard let self, self.hasAccess() else { return }
            // Ordinary PhotoKit notifications can arrive while the user is
            // comparing. Invalidate immediately, then refresh the viewer on exit.
            // A narrowed permission still requires immediate scope revalidation.
            if let review = self.reviewView {
                self.cleanupSnapshot?.discard()
                self.reviewRefreshPending = true
                review.libraryChanged()
                if !self.source.hasLimitedAccess { return }
            }
            self.revalidateSnapshot(changedIDs: ids)
        }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if resumeOnAppearance {
            resumeOnAppearance = false
            if displayedAsset != nil { resumeCanvas() }
        }
        suspendsOverlays = false
        refreshLUTPreview()
        if showsInfo, !validatingSelection, detailsPanel?.isHidden != false, let selected { fetchDetails(selected) }
        refreshInspection()
        updateToolButtons()
        focusCanvas()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        liveEditor?.pause()
        suspendsOverlays = true
        clearLUTPreview()
        clearWritebackHint()
        endPageFade()
        updateBrowseBar()
        finishTemporaryPreview()
        stopSlideshow()
        stopLivePhoto()
        stopVideo()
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
        if let panel = gallery.panel { panel.takeFocus(); return }
        if let comparison { comparison.focus(); return }
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc func beginEdit() {
        if selected?.isLivePhoto == true { editLivePhoto(nil) }
        else { openDraft(intent: .edit) }
    }

    private func liveTarget(_ sender: Any?) -> LiveEditTarget? {
        guard liveEditor == nil, selection.members.count == 1, livePhotoAvailable, matchesSelection(sender),
              reviewView == nil, !membershipCommands.isBusy, deletionOperation == nil, !scopeLoadPending,
              view.window?.attachedSheet == nil, let item = displayedAsset,
              let access = source.liveEditingAccess, let asset = access.fetch(item.id), !asset.isHidden,
              asset.playbackStyle == .livePhoto, asset.canPerform(.content) else { return nil }
        return LiveEditTarget(access: access, item: item, albumID: albumID)
    }

    @objc func editLivePhoto(_ sender: Any?) {
        guard let target = liveTarget(sender), let window = view.window, hasAccess() else { return }
        let paused = status.awaitingAction
        stopLivePhoto()
        clearWritebackHint()
        viewerLUT.panel?.close()
        filmstripMenuTarget = nil
        resetToolRequests()
        let sheet = LiveEditSheet(target: target) { [weak self] in
            guard let self, !self.stopped, self.source.permission == .allowed, self.selected == target.item,
                  self.albumID == target.albumID, self.preview.member == nil, self.view.window != nil else { return false }
            return self.source.isCurrent(target.item)
        }
        liveEditor = sheet
        updateToolButtons()
        sheet.present(in: window) { [weak self, weak sheet] saved in
            guard let self, self.liveEditor === sheet else { return }
            self.liveEditor = nil
            guard !self.stopped else { return }
            if saved { self.showWritebackHint(for: target.item.id) }
            self.refreshScope(restoring: (target.item.id, paused))
        }
    }

    private func checkLiveEditor() -> Bool {
        guard let draft = liveEditor?.draft else { return false }
        if hasAccess(), draft.phase != .committing { draft.revalidate() }
        return true
    }

    func openDraft(intent: SystemPhotoLibraryEditView.Intent) {
        let canOpen = intent == .edit ? canEditSavedStill : canEditBrowseGeometry
        guard canOpen, let selected = displayedAsset, hasAccess() else { return }
        if let reason = viewerLUT.panel?.exportBlockReason { flashMessage(reason); return }
        cancelCopyLookup()
        clearWritebackHint()
        stopSlideshow()
        endComparison(resume: false)
        stopLivePhoto()
        closeReview()
        let draft = SystemPhotoLibraryEditView(item: selected, albumID: albumID, provider: editing, details: details, intent: intent)
        draft.exportDirectory = exportDirectory
        draft.initialFilter = viewerLUT.selection
        if leaveDecision != nil { draft.leaveDecision = { [weak self] in self?.leaveDecision?() ?? .continueEditing } }
        draft.copyInScope = !searchController.isMounted && !filterSelection.filter.isActive &&
            (albumID == nil || membershipAlbums.contains { $0.id == albumID && $0.membership.contains(.add) })
        editorHost.adopt(draft)
        pagingCadence.reset()
        updateBrowseBar()
        viewerLUT.reset()
        clearLUTPreview()
        filmstripMenuTarget = nil
        resetToolRequests()
        draft.checkAccess = { [weak self] in self?.hasAccess() == true }
        draft.refreshAfterConflict = { [weak self] in self?.revalidateSnapshot() }
        draft.canWriteContent = { [weak self] in self?.source.canPerform(.content, on: [selected]) == true }
        let paused = status.awaitingAction
        let viewport = canvas.imageViewport
        draft.onFinish = { [weak self, weak draft] outcome in
            guard let self else { return }
            self.pendingEditTarget = draft?.navigationID
            self.dismissEdit()
            if self.searchController.isMounted {
                self.pendingSearchViewport = SearchViewport(item: selected, state: viewport, member: nil, paused: paused)
            }
            switch outcome {
            case .saved: self.showWritebackHint(for: selected.id)
            case .reverted: self.flashMessage(L10n.t("photoLibrary.edit.reverted", "已恢复图库原片"))
            case .created(let id):
                self.createdPhotoID = id
                self.locatingCopy = self.pendingEditTarget == nil && self.albumID == nil && draft?.copyInScope == true ? 1 : 0
                if self.pendingEditTarget == nil { self.pendingEditTarget = id }
            case .discarded: break
            }
            self.refreshScope(restoring: (selected.id, paused))
        }
        cancelImage()
        canvas.set(image: nil, resetToFit: true, isNew: true)
        editorHost.mount(in: view, above: strip.topAnchor)
        draft.prepare()
    }

    private func showWritebackHint(for assetID: String?, message: String? = nil) {
        let text = message ?? L10n.t("photoLibrary.edit.writtenBack", "已写回图库")
        writebackAssetID = assetID
        writebackHint.message.stringValue = text
        writebackHint.isHidden = isPeeking
        NSAccessibility.post(element: view, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let hide = DispatchWorkItem { [weak self] in self?.clearWritebackHint() }
        hideWritebackHint?.cancel()
        hideWritebackHint = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: hide)
    }

    private func clearWritebackHint() {
        hideWritebackHint?.cancel()
        hideWritebackHint = nil
        writebackAssetID = nil
        writebackHint.isHidden = true
    }

    private func dismissEdit() {
        guard editorHost.isEditing else { return }
        editorHost.dismiss()
        updateBrowseBar()
        focusCanvas()
    }

    private func configureInput() {
        canvas.onLUTSourceChange = { [weak self] in self?.refreshLUTPreview() }
        canvas.onNavigate = { [weak self] in self?.navigate($0, bounce: true) }
        canvas.onMouseWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        canvas.onFirst = { [weak self] in self?.goFirst(nil) }
        canvas.onLast = { [weak self] in self?.goLast(nil) }
        canvas.onToggleFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        canvas.onToggleGallery = { [weak self] in self?.toggleThumbnailGallery(nil) }
        canvas.onToggleFullscreen = { [weak self] in self?.view.window?.toggleFullScreen(nil) }
        clipboard.configure()
        canvas.onMouseDown = { [weak self] in
            self?.clipboard.liveText?.clearSelection()
            self?.focusCanvas()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(copyWindowResigned(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
        canvas.onTrash = { [weak self] in self?.deleteFromPhotosLibrary(nil) }
        canvas.onToggleInfo = { [weak self] in self?.toggleInfoPanel(nil) }
        canvas.onPeekBegin = { [weak self] in self?.beginPeek() ?? false }
        canvas.onPeekEnd = { [weak self] in self?.endPeek() }
        canvas.onSlideshow = { [weak self] in self?.toggleSlideshow(nil) }
        canvas.onEscape = { [weak self] in
            guard let self, let window = self.view.window, self.hasAccess() else { return }
            if self.video.status != nil { self.stopVideo(); return }
            if self.liveStatus != nil { self.stopLivePhoto(); return }
            if let review = self.reviewView { review.finish(nil); return }
            if self.isPeeking { self.canvas.endPeek(); return }
            if self.slideshow.active { self.stopSlideshow(); return }
            if self.searchController.handleEscape() { return }
            if let batch = self.batch { batch.stop(); return }
            if self.exportBusy { self.cancelExport(preservingPublishedResult: true); return }
            if self.originals.isBusy { self.originals.cancel(); return }
            if self.selection.members.count > 1 { self.select(self.index) }
            else if self.detailsPanel?.isHiddenOrHasHiddenAncestor == false { self.toggleInfoPanel(nil) }
            else if self.preview.member != nil { self.showSavedPhoto(nil) }
            else if case .downloading = self.status { self.statusAction(nil) }
            else { ViewerViewController.finishBrowsingEscape(in: window, imageView: self.canvas) }
        }
        video.onPlayerKey = { [weak self] event in
            guard let self, KeyCombo(event: event)?.isMenuCombo == false else { return false }
            if self.handleVideoKey(event) { return true }
            switch Shortcuts.action(for: event) {
            case .prev, .next, .first, .last, .info, .filmstrip, .thumbnailGallery, .fullscreen, .pinWindow, .zoomEye, .cleanup:
                self.canvas.keyDown(with: event)
                return true
            default: return false
            }
        }
        canvas.onCommand = { [weak self] action in
            switch action {
            #if !FLIPIC_PRO
            case .workbench: ProjectDesk.shared.present()
            #endif
            case .infoLevel: self?.toggleInfoLevel(nil)
            case .saveRotation: self?.saveRotation(nil)
            case .zoomEye: self?.zoomToEye(nil)
            case .lutPanel: self?.toggleLUTPanel(nil)
            case .pinWindow: self?.togglePinned(nil)
            case .share: self?.shareCurrent(nil)
            case .switchPair: self?.switchRawJPEGMember(nil)
            case .playLive: self?.playLivePhoto(nil)
            case .edit: self?.openInEditor(nil)
            case .reveal: self?.revealInFinder(nil)
            case .wallpaper: self?.setWallpaper(nil)
            case .exportAs: self?.exportAs(nil)
            case .exportWatermarked: self?.exportWithWatermark(nil)
            case .exportPresets: self?.showExportPresets(nil)
            case .border: self?.addBorder(nil)
            case .copyText: self?.copyAllText(nil)
            case .photoSearch: self?.showLibraryPhotoSearch(nil)
            case .cleanup: self?.toggleCleanup(nil)
            default: break
            }
        }
        configurePresentationKeys()
        canvas.onImageSet = { [weak self] in self?.displayedImageChanged() }
        canvas.onLUTPreviewChange = canvas.onImageSet
        canvas.onKeyIntercept = { [weak self] event in
            if let panel = self?.gallery.panel { panel.handle(event); return true }
            if self?.slideshow.active == true, self?.handlePresentationKey(event) == true { return true }
            if self?.handleVideoKey(event) == true { return true }
            if self?.handlePresentationKey(event) == true || self?.handleComparisonKey(event) == true { return true }
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .playLive: return event.isARepeat
            case .rotateCW, .rotateCCW:
                guard let self else { return true }
                return self.performRotationShortcut(event) {
                    if action == .rotateCW { self.rotateCW(nil) } else { self.rotateCCW(nil) }
                    return true
                }
            case .straighten:
                if !event.isARepeat { self?.straighten(nil) }
                return true
            case .histogram: self?.toggleHistogram(nil); return true
            case .clipping: self?.toggleClipping(nil); return true
            case .focusPeaking: self?.toggleFocusPeaking(nil); return true
            case .afPoint: self?.toggleAFPoint(nil); return true
            case .zoomEye, .cleanup: return false
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .thumbnailGallery, .fullscreen, .info, .pinWindow, .share,
                 .exportAs, .exportWatermarked, .exportPresets, .border, .lutPanel, .copyText, .photoSearch,
                 .edit, .reveal, .wallpaper, .peek, .slideshow, .switchPair:
                return false
            default:
                return self?.applyShortcut(action) ?? true
            }
        }
        strip.collectionView.prepareDrag = { [weak self] index, ready in
            guard let self, self.selectionAvailable, let assets = self.assets, (0..<assets.count).contains(index) else { return {} }
            let item = assets.item(at: index)
            guard self.canUseSavedPhoto(item) else { ready(nil); return {} }
            let albumID = self.albumID
            var cancelled = false
            let cancel = PreparedLibraryFile.request(item, from: self.details) { [weak self] result in
                guard !cancelled, let self, self.canUseSavedPhoto(item), self.isInCurrentScope(item, albumID: albumID) else { return }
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
            guard let self, let assets = self.assets, (0..<assets.count).contains(self.index), !self.validatingSelection else { return }
            if self.editor != nil {
                var updated = self.selection
                let next = updated.adopt(paths, preferred: preferred, displayed: self.index, in: assets)
                self.selectDuringEdit(next, selection: updated, in: assets)
                return
            }
            guard self.selectionAvailable else { return }
            self.filmstripMenuTarget = nil
            let next = self.selection.adopt(paths, preferred: preferred, displayed: self.index, in: assets)
            if self.comparison?.grid != nil, !assets.item(at: next).isVideo { self.showComparisonItem(next, in: assets); return }
            self.endComparison(resume: self.selected == assets.item(at: next))
            self.display(next, in: assets, paging: true)
        }
        thumbnails.onPermissionChanged = { [weak self] in _ = self?.hasAccess() }
        strip.onWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        strip.collectionView.keyboardCanvas = canvas
        strip.collectionView.keyboardPosition = { [weak self] in
            guard let self, self.selectionAvailable, self.stripVisible, self.comparison == nil, !self.gallery.active,
                  !self.isEditingLibraryPhoto, !self.isPeeking, !self.slideshow.active, self.selected != nil else { return nil }
            return self.index
        }
        strip.collectionView.keyboardName = { [weak self] in self?.filename.stringValue }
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

    @objc func switchRawJPEGMember(_ sender: Any?) {
        guard hasAccess(), canChangePair, preview.pair != nil, matchesSelection(sender) else { return }
        stopLivePhoto()
        pendingSearchViewport = nil
        preview.rememberPause(status)
        preview.switchMember()
        clearDetails()
        cancelSharing()
        refreshDisplayedMember()
    }

    @objc func showSavedPhoto(_ sender: Any?) {
        guard hasAccess(), canChangePair, preview.member != nil, matchesSelection(sender) else { return }
        pendingSearchViewport = nil
        preview.rememberPause(status)
        preview.showCurrent()
        refreshDisplayedMember()
    }

    private func matchesSelection(_ sender: Any?) -> Bool {
        commandAsset(sender) == displayedAsset && displayedAsset != nil
    }

    private func refreshDisplayedMember(localOnly: Bool = false, restoring paused: Status? = nil) {
        refreshFilename()
        clearFocusOverlay()
        if preview.member == nil, showsInfo, let selected, canShowDetails { fetchDetails(selected) }
        else { clearDetails() }
        clipboard.reset()
        clearLUTPreviewFailure()
        refreshCommandMenu()
        updateToolButtons()
        if let assets { position.stringValue = preview.position(index, of: assets.count) }
        canvas.set(image: nil, resetToFit: true, isNew: true)
        requestImage(network: false, restoring: paused ?? preview.pausedStatus(for: preview.member),
                     automaticDownload: !localOnly, localOnly: localOnly || keepsDisplayLocal)
    }

    private var canInspect: Bool { !suspendsOverlays && !slideshow.active && canUseCanvasPhoto && canvas.currentImage != nil }
    private var canInspectFocus: Bool { canInspect && preview.member == nil }

    private func displayedImageChanged() {
        updateBrowseBar()
        inspect.histogramView.histogram = nil
        canvas.setInspectMask(nil)
        refreshInspection()
    }

    private func updateHistogramVisibility() {
        let controls: [NSView] = [strip, browseBar, ratingBadge, notice, pagingHint, lutPreviewHUD, writebackHint, titleBar, liveButton]
        inspect.layoutHistogram(on: canvas, visible: canInspect && !isPeeking && canvas.inspectedImage != nil,
                                avoiding: controls + [detailsPanel].compactMap { $0 })
    }

    func refreshInspection(notifyMissingFocus: Bool = false) {
        let image = canInspect ? canvas.inspectedImage : nil
        updateHistogramVisibility()
        inspect.refresh(on: canvas, image: image, preservesAF: true, canApply: { [weak self] in
            guard let self else { return false }
            return self.hasAccess() && self.canInspect
        })
        refreshFocusOverlay(notifyMissing: notifyMissingFocus)
    }

    /// Focus boxes come from a staged local copy of the rendition. Photos without a known
    /// coordinate mapping (edited versions, cloud-only files) draw nothing.
    private func refreshFocusOverlay(notifyMissing: Bool = false) {
        guard inspect.showAF, canInspectFocus, !canvas.isShowingDraft, let item = displayedAsset, hasAccess() else {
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
            guard let self, self.focusGeneration == generation, self.hasAccess(), self.canInspectFocus else { return }
            self.cancelFocusFile = nil
            guard let file, let prepared else {
                if notifyMissing { self.showFocusResult([]) }
                return
            }
            self.inspect.queue.async { [weak self] in
                let boxes = AFPointReader.read(url: prepared.url, orientation: file.orientation)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.focusGeneration == generation, self.hasAccess(), self.canInspectFocus,
                          self.displayedAsset == item, self.source.isCurrent(item) else { return }
                    self.canvas.setAFBoxes(boxes)
                    if notifyMissing { self.showFocusResult(boxes) }
                }
            }
        }
        if !replied, focusGeneration == generation { cancelFocusFile = cancel }
    }

    private func showFocusResult(_ boxes: [CGRect]) {
        guard !exportBusy, batch == nil, liveStatus == nil, status.awaitingAction == nil else { return }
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
        guard canInspectFocus, hasAccess(), view.window != nil else { return }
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

    @objc private func didBecomeActive() {
        // PhotoKit's observer invalidates changed snapshots. A routine activation
        // must not tear down the independent cleanup window or its pending reads.
        guard hasAccess() else { return }
        if !source.hasLimitedAccess, reviewView != nil { return }
        if !source.hasLimitedAccess, cleanupSnapshot?.canResume == true, !scopeLoadPending {
            // Revalidate the browser even during the five-minute resume window.
            // A change notification or explicit scope transition still discards it.
            source.invalidateLoadCache()
            reload(preservingSearch: searchController.isMounted, preservingCleanup: true)
            return
        }
        refreshScope()
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === view.window else { return }
        stopMotion()
        updateToolButtons()
    }

    @objc private func windowCommandContextChanged(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === view.window { updateToolButtons() }
    }

    @objc private func windowSheetChanged(_ notification: Notification) {
        guard (notification.object as? NSWindow) === view.window else { return }
        DispatchQueue.main.async { [weak self] in self?.updateToolButtons() }
    }

    @objc private func albumMembershipChanged(_ notification: Notification) {
        guard let id = notification.userInfo?["albumID"] as? String, id == albumID else { return }
        revalidateSnapshot()
    }

    func revalidateSnapshot(changedIDs: Set<String>? = nil, preservingCleanup: Bool = false) {
        source.invalidateLoadCache()
        if checkLiveEditor() { return }
        comparison?.view.isHidden = true
        validatingSelection = true
        updateBrowseBar()
        photoExport?.setSuspended(true)
        slideshow.cancelDeadline()
        filmstripMenuTarget = nil
        thumbnails.beginValidation(changedIDs: changedIDs, at: index)
        // A presented share already holds URLs. Close the picker while the accessible scope is unknown.
        if batch?.validatingHandoff == true { batch?.stop() }
        if shareBusy { cancelSharing() }
        clipboard.cancel()
        clearDetails()
        refreshInspection()
        reload(preservingSearch: searchController.isMounted, preservingCleanup: preservingCleanup)
    }

    private func refreshScope(restoring pause: (id: String, status: Status?)? = nil) {
        guard hasAccess() else { return }
        source.invalidateLoadCache()
        if checkLiveEditor() { return }
        if searchController.isMounted || gallery.active {
            if let pause, let selected, selected.id == pause.id {
                restoreSelection = (selected, index, pause.status)
            }
            if scopeLoadPending { pendingScopeReload = true }
            else { revalidateSnapshot() }
            return
        }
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
        // An activation-triggered refresh never restarts a load that is
        // already in flight; the arriving snapshot is newer than the event.
        if pause == nil && scopeLoadPending { pendingScopeReload = true; return }
        clearSnapshot(rememberSelection: true, preservingComparison: comparison != nil, preservingViewportAt: index)
        if let pause, restoreSelection?.item.id == pause.id { restoreSelection?.paused = pause.status }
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
        gallery.invalidate()
        guard !stopped else { return }
        eyeZoom.reset()
        stopped = true
        strip.tearDown()
        liveEditor?.dismiss()
        liveEditor = nil
        clearWritebackHint()
        viewerLUT.reset()
        if isViewLoaded {
            finishTemporaryPreview()
            stopSlideshow()
            updatePointerTracking()
        }
        if presentation?.viewer === self { presentation?.viewer = nil }
        closeReview()
        searchController.stop()
        membershipCommands.stop()
        deletionOperation = nil
        if let sheet = deletionSheet, isViewLoaded, let window = view.window, window.sheets.contains(sheet) {
            window.endSheet(sheet, returnCode: .cancel)
        }
        deletionSheet = nil
        dismissEdit()
        NotificationCenter.default.removeObserver(self)
        if let picksObserver { NotificationCenter.default.removeObserver(picksObserver) }
        picksObserver = nil
        if isViewLoaded {
            showNameSortProgress(false)
            clearSnapshot()
            albums.removeAllItems()
            show(.ready)
        }
        source.stop()
        #if DEBUG || PAGING_TRACE
        pagingTrace?.flush()
        #endif
    }

    @objc func openFolderPanel(_ sender: Any?) {
        requestQuit { [weak self] in self?.onOpen?() }
    }

    func requestQuit(_ proceed: @escaping () -> Void) {
        guard !stopped else { return }
        let resume = { [weak self, weak window = view.window] in
            guard let self, !self.stopped, !self.isEditingLibraryPhoto, self.view.window === window,
                  window?.contentViewController === self else { return }
            proceed()
        }
        if let liveEditor { liveEditor.requestQuit(resume) }
        else if let editor { editor.requestLeave(then: resume) }
        else { proceed() }
    }

    func allowWindowClose() -> Bool {
        guard protectsEditDraft else { return true }
        requestQuit { [weak self] in self?.view.window?.close() }
        return false
    }

    @objc func closePhotosOrWindow(_ sender: Any?) {
        requestQuit { [weak self] in self?.onClose?() }
    }

    @objc func createEditedPhoto(_ sender: Any?) { if editCommandsAvailable { editor?.saveAsNew() } }
    @objc func revertEditedPhoto(_ sender: Any?) { if editCommandsAvailable { editor?.revertOriginal() } }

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
        guard view.window != nil, view.window === NSApp.keyWindow,
              let target = sender.representedObject as? LibraryContextTarget, validateMenuItem(sender) else { return }
        NSApp.sendAction(target.action, to: self, from: sender)
    }

    func performRotationShortcut(_ event: NSEvent, dispatch: () -> Bool) -> Bool {
        if let editor { return editor.handleOpeningRotationKey(event) || dispatch() }
        guard !event.isARepeat else { return true }
        let handled = dispatch()
        if handled { editor?.openingRotationKey = event.keyCode }
        return handled
    }

    @objc func rotateCW(_ sender: Any?) {
        guard editCommandsAvailable else { return }
        if let editor { editor.turnRight() } else { browseRotateRight() }
    }

    @objc func rotateCCW(_ sender: Any?) {
        guard editCommandsAvailable else { return }
        if let editor { editor.turnLeft() } else { browseRotateLeft() }
    }

    @objc func straighten(_ sender: Any?) {
        guard editCommandsAvailable else { return }
        if let editor { editor.beginCrop() } else { browseCrop() }
    }

    @objc func saveRotation(_ sender: Any?) { if editCommandsAvailable { editor?.saveEdit() } }
    @objc func undo(_ sender: Any?) { if editCommandsAvailable { editor?.undo() } }
    @objc func redo(_ sender: Any?) { if editCommandsAvailable { editor?.redo() } }

    private var editCommandsAvailable: Bool {
        guard !stopped, source.permission == .allowed, let window = view.window else { return false }
        return window === NSApp.keyWindow && window.attachedSheet == nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.menu?.supermenu != nil, ViewerCommandContext().photos !== self { return false }
        if reviewView != nil, let action = menuItem.action,
           [#selector(toggleThumbnailGallery(_:)), #selector(deleteFromPhotosLibrary(_:)),
            #selector(saveRotation(_:)), #selector(exportAs(_:)), #selector(setSortKey(_:)),
            #selector(toggleSortReversed(_:))].contains(action) { return false }
        if let valid = gallery.validate(menuItem, canEnter: canEnterGallery) { return valid }
        guard acceptsContext(menuItem) else { return false }
        if let valid = validateComparison(menuItem) { return valid }
        let available = libraryToolsAvailable
        let action = (menuItem.representedObject as? LibraryContextTarget)?.action ?? menuItem.action
        if let mode = ViewerExportCommands.menuMode(for: action) {
            return exportCommands(menuItem).validate(menuItem, mode: mode)
        }
        switch action {
        case #selector(changeAlbum(_:)): return browseToolsAvailable
        case #selector(toggleCleanup(_:)), #selector(showPhotoReview(_:)):
            return acceptsLibraryMenu(menuItem) && libraryToolsAvailable && !scopeLoadPending && reviewScope != nil
        case #selector(showLibraryPhotoSearch(_:)):
            menuItem.title = L10n.t("photoSearch.library", "搜索图库照片")
            return acceptsLibraryMenu(menuItem) && browseToolsAvailable
        case #selector(selectAll(_:)): return canSelectAll
        case #selector(rotateCW(_:)), #selector(rotateCCW(_:)):
            return editCommandsAvailable && (editor?.canAdjust ?? canEditBrowseGeometry)
        case #selector(straighten(_:)):
            return editCommandsAvailable && (editor?.canStartCrop ?? canEditBrowseGeometry)
        case #selector(undo(_:)): return editCommandsAvailable && editor?.canUndo == true
        case #selector(redo(_:)): return editCommandsAvailable && editor?.canRedo == true
        case #selector(saveRotation(_:)): return editCommandsAvailable && editor?.acceptsSave == true
        case #selector(createEditedPhoto(_:)): return editCommandsAvailable && editor?.acceptsCreate == true
        case #selector(revertEditedPhoto(_:)): return editCommandsAvailable && editor?.canRevert == true
        case #selector(addPhotosToAlbum(_:)), #selector(removePhotosFromAlbum(_:)), #selector(reverseAlbumMembership(_:)):
            return canChangeMembership(menuItem.action, sender: menuItem)
        case #selector(setSortKey(_:)):
            let key = sortKey(tag: menuItem.tag)
            menuItem.state = key == sort.key ? .on : .off
            return available && key != nil
        case #selector(toggleSortReversed(_:)):
            menuItem.state = sort.reversed ? .on : .off
            return available
        case #selector(toggleInfoLevel(_:)):
            menuItem.state = (detailsPanel?.level ?? InfoLevel.current) == .all ? .on : .off
            return canToggleInfo && selected?.isVideo == false
        case #selector(toggleInfoPanel(_:)):
            menuItem.state = showsInfo ? .on : .off
            return canToggleInfo
        case #selector(playLivePhoto(_:)): return available && livePhotoAvailable && matchesSelection(menuItem)
        case #selector(toggleVideoPlayback(_:)): return videoTarget(menuItem) != nil
        case #selector(switchRawJPEGMember(_:)): return canChangePair && preview.pair != nil && matchesSelection(menuItem)
        case #selector(showSavedPhoto(_:)): return canChangePair && preview.member != nil && matchesSelection(menuItem)
        case #selector(zoomToEye(_:)): return canZoomToEye
        case #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(zoomFit(_:)), #selector(zoomActual(_:)):
            return canZoom
        case #selector(navigateBackward(_:)), #selector(navigateForward(_:)), #selector(goFirst(_:)), #selector(goLast(_:)):
            return displayedAsset != nil || editor?.canLeavePreparation == true || editor?.canStartCrop == true
        case #selector(togglePinned(_:)):
            menuItem.state = view.window?.level == .floating ? .on : .off
            return available && view.window != nil
        case #selector(revealInFinder(_:)), #selector(openInEditor(_:)), #selector(setWallpaper(_:)):
            menuItem.title = handoffTitle(for: action)
            return available && savedPhotoTarget(menuItem) != nil && !exportBusy && batch == nil && !shareBusy && !originals.isBusy
        case #selector(openCopyWith(_:)):
            return acceptsOpenWith(menuItem) && available && savedPhotoTarget(menuItem) != nil && !exportBusy && batch == nil && !shareBusy && !originals.isBusy
        case #selector(addBorder(_:)): return exportCommands(menuItem).isEnabled(.border)
        case #selector(toggleLUTPanel(_:)): return editor?.canAdjust ?? (available && (canUseSavedStill || viewerLUT.panel?.window?.isVisible == true))
        case #selector(shareCurrent(_:)): return canStartBatch(menuItem)
        case #selector(shareLivePhoto(_:)): return canShareLive(menuItem)
        case #selector(copySelectedNames(_:)): return canStartBatch(menuItem, names: true) && copyItem != nil
        case #selector(beginEdit): return canEditSavedStill || liveTarget(nil) != nil
        case #selector(editLivePhoto(_:)): return liveTarget(menuItem) != nil
        case #selector(deleteFromPhotosLibrary(_:)): return canDeleteFromPhotosLibrary(menuItem)
        case #selector(copy(_:)), #selector(copyImage(_:)), #selector(copySelectedImages(_:)), #selector(copyFileNames(_:)), #selector(copyAllText(_:)):
            return canCopy(action, sender: menuItem)
        case #selector(exportOriginalResources(_:)): return canStartOriginals(menuItem)
        case #selector(setLibraryRatingMenu(_:)), #selector(ViewerViewController.setRatingMenu(_:)):
            guard let stars = ratingValue(tag: menuItem.tag), hasPropertyCommandSelection(menuItem) else {
                menuItem.state = .off
                return false
            }
            let state = picksStore.state()
            let supportsNativeRatings = source.supportsNativeRatings
            let items = supportsNativeRatings ? selectedVersions() : []
            let matches: Int
            if supportsNativeRatings {
                matches = items.lazy.filter { item in
                    LibraryRatingResolver.effective(local: state.rating(of: item.id), native: item.nativeRating) == stars
                }.count
            } else {
                matches = selection.members.values.lazy.filter { state.rating(of: $0) == stars }.count
            }
            menuItem.state = matches == 0 ? .off : (matches == selection.members.count ? .on : .mixed)
            return !items.isEmpty && source.canPerform(.properties, on: items)
        case #selector(toggleFavoriteMenu(_:)):
            guard writableProperties(menuItem) != nil else { return false }
            menuItem.state = menuTargetItem?.isFavorite == true ? .on : .off
            return true
        case #selector(setPickFilter(_:)), #selector(setRatingFilter(_:)), #selector(setTagFilter(_:)), #selector(toggleMarkedOnly(_:)):
            guard acceptsLibraryMenu(menuItem), validCommandScope(menuItem), let tag = libraryFilterTag(menuItem) else { return false }
            menuItem.state = filterMatchesTag(tag) ? .on : .off
            return libraryToolsAvailable
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && editor?.busy != true
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor?.busy != true
        case #selector(toggleToolbar(_:)):
            menuItem.state = ViewerViewController.showToolbar ? .on : .off
            return available
        case #selector(toggleLibraryPagingZoom(_:)):
            menuItem.state = preferences.bool(forKey: Self.pagingZoomKey) ? .on : .off
            return available
        case #selector(toggleSlideshow(_:)):
            menuItem.title = slideshow.active ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : L10n.t("menu.slideshow", "幻灯片放映")
            return slideshow.active || canStartSlideshow
        case #selector(toggleFilmstrip(_:)):
            menuItem.state = stripVisible ? .on : .off
            return browseToolsAvailable
        case #selector(toggleHistogram(_:)): menuItem.state = inspect.showHistogram ? .on : .off
        case #selector(toggleClipping(_:)): menuItem.state = inspect.showClipping ? .on : .off
        case #selector(toggleFocusPeaking(_:)): menuItem.state = inspect.showPeaking ? .on : .off
        case #selector(toggleAFPoint(_:)):
            menuItem.state = inspect.showAF ? .on : .off
            return canInspectFocus
        default: return false
        }
        return canInspect && source.permission == .allowed
    }

    private struct DeletionContext {
        weak var viewer: SystemPhotoLibraryViewController?
        let item: LibraryImageItem
        let albumID: String?
        let filmstripScope: LibraryBatchScope?
    }

    /// Appends the library-deletion command to a built context menu.
    func appendDeletionCommand(to menu: NSMenu, item: LibraryImageItem, target: LibraryMenuTarget?) {
        guard source.deletionProvider != nil else { return }
        menu.addItem(.separator())
        let deletion = menu.addItem(withTitle: Self.libraryDeletionMenuTitle, action: #selector(deleteFromPhotosLibrary(_:)), keyEquivalent: "")
        deletion.target = self
        deletion.representedObject = DeletionContext(viewer: self, item: item, albumID: albumID,
                                                       filmstripScope: target.flatMap { batchScope(target: $0) })
    }

    static var libraryDeletionMenuTitle: String {
        L10n.t("photoLibrary.delete.menu", "Delete from Photos Library…")
    }

    func canDeleteFromPhotosLibrary(_ sender: NSMenuItem?) -> Bool {
        guard !gallery.active else { return false }
        guard selectionAvailable, let selected, let window = view.window, window === NSApp.keyWindow,
              window.attachedSheet == nil, deletionOperation == nil, !membershipCommands.isBusy,
              source.deletionProvider != nil else { return false }
        var currentOnly = false
        if let origin = sender?.representedObject {
            guard let context = origin as? DeletionContext, context.viewer === self, context.albumID == albumID else { return false }
            if let scope = context.filmstripScope {
                guard scope.generation == scopeGeneration, scope.target === filmstripMenuTarget else { return false }
            } else {
                guard context.item == selected else { return false }
                currentOnly = true
            }
        }
        guard let items = deletionItems(currentOnly: currentOnly) else { return false }
        return source.canPerform(.delete, on: items)
    }

    private func deletionItems(currentOnly: Bool) -> [LibraryImageItem]? {
        guard selectionAvailable, let selected, let assets else { return nil }
        guard !currentOnly, selection.members.count > 1 else { return [selected] }
        let indices = selection.members.keys.sorted()
        let items = indices.map(assets.item(at:))
        guard items.map(\.id) == selection.orderedIDs else { return nil }
        return items
    }

    @objc func deleteFromPhotosLibrary(_ sender: NSMenuItem?) {
        guard canDeleteFromPhotosLibrary(sender), let window = view.window, let provider = source.deletionProvider else { return }
        let currentOnly = (sender?.representedObject as? DeletionContext).map { $0.filmstripScope == nil } ?? false
        guard let items = deletionItems(currentOnly: currentOnly) else { return }
        let confirmedAlbum = albumID
        let confirmation = UUID()
        deletionOperation = confirmation
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("photoLibrary.delete.confirm", "Delete from Photos Library?")
        let scope = items.count == 1
            ? L10n.t("photoLibrary.delete.one", "Current photo (1)")
            : L10n.f("photoLibrary.delete.many", "Selected photos (%lld)", Int64(items.count))
        let effect = L10n.t("photoLibrary.delete.effect", "Library deletion removes these photos from every album and syncs to your other devices if iCloud Photos is on. Photos may ask you to confirm.")
        alert.informativeText = [scope, effect, Self.libraryDeletionRecovery].joined(separator: "\n\n")
        let delete = alert.addButton(withTitle: L10n.t("photoLibrary.delete.button", "Delete from Library"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: L10n.t("alert.cancel", "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = cancel
        presentDeletionSheet(alert, in: window) { [weak self, weak window] response in
            guard let self, self.deletionOperation == confirmation else { return }
            self.deletionOperation = nil
            guard response == .alertFirstButtonReturn, let window, self.view.window === window,
                  window === NSApp.keyWindow, !self.stopped else { return }
            guard self.source.permission == .allowed else { self.showDeletionFailure(.permission, in: window); return }
            guard self.albumID == confirmedAlbum, self.deletionItems(currentOnly: currentOnly) == items else {
                self.showDeletionFailure(.changed, in: window)
                return
            }
            guard self.source.canPerform(.delete, on: items) else {
                self.showDeletionFailure(.unsupported, in: window)
                return
            }
            let transaction = UUID()
            self.deletionOperation = transaction
            provider.delete(items) { [weak self, weak window] result in
                guard let self, self.deletionOperation == transaction else { return }
                self.deletionOperation = nil
                guard let window, self.view.window === window, !self.stopped else { return }
                switch result {
                case .success: self.refreshScope()
                case .failure(.cancelled): break
                case .failure(let error): self.showDeletionFailure(error, in: window)
                }
            }
        }
    }

    private static var libraryDeletionRecovery: String {
        L10n.t("photoLibrary.delete.recovery", "To recover deleted photos, open Photos and choose Recently Deleted.")
    }

    private func showDeletionFailure(_ error: LibraryDeletionError, in window: NSWindow) {
        guard let message = error.errorDescription else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("photoLibrary.delete.error", "Couldn’t delete from Photos Library")
        alert.informativeText = [message, Self.libraryDeletionRecovery].joined(separator: "\n\n")
        presentDeletionSheet(alert, in: window) { _ in }
    }

    private func presentDeletionSheet(_ alert: NSAlert, in window: NSWindow,
                                      completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let sheet = alert.window
        deletionSheet = sheet
        presentDeletionAlert(alert, window) { [weak self, weak sheet] response in
            if self?.deletionSheet === sheet { self?.deletionSheet = nil }
            completion(response)
        }
    }

    private func populateMenu(_ available: [LibraryAlbum]) {
        let nextAlbums = LibraryAlbum.disambiguate(available)
        let signature = nextAlbums.map { album in
            [album.id, album.title, album.displayTitle, album.parentIDs.joined(separator: "/"), String(album.membership.rawValue)]
                .joined(separator: "\u{1f}")
        }
        let limited = source.hasLimitedAccess
        if !nextAlbums.isEmpty, membershipMenuSignature == signature, membershipMenuLimited == limited {
            membershipAlbums = nextAlbums
            let selectedIndex = albumID.flatMap { id in nextAlbums.firstIndex { $0.id == id } }
            albums.selectItem(at: selectedIndex.map { $0 + 1 } ?? 0)
            albums.toolTip = limited ? limitedAccessMessage : albums.titleOfSelectedItem
            return
        }
        membershipMenuSignature = nextAlbums.isEmpty ? nil : signature
        membershipMenuLimited = limited
        membershipAlbums = nextAlbums
        let menu = NSMenu()
        menu.addItem(withTitle: L10n.t("photoLibrary.allPhotos", "所有照片"), action: nil, keyEquivalent: "")
        for album in membershipAlbums {
            let item = NSMenuItem(title: album.displayTitle, action: nil, keyEquivalent: "")
            item.representedObject = album.id
            menu.addItem(item)
        }
        if source.hasLimitedAccess {
            menu.addItem(.separator())
            let settings = menu.addItem(withTitle: limitedAccessMessage + " · " + L10n.t("library.settings", "系统设置…"),
                                        action: nil, keyEquivalent: "")
            settings.identifier = NSUserInterfaceItemIdentifier("library.settings")
        }
        albums.menu = menu
        let selectedIndex = albumID.flatMap { id in nextAlbums.firstIndex { $0.id == id } }
        albums.selectItem(at: selectedIndex.map { $0 + 1 } ?? 0)
        albums.toolTip = limited ? limitedAccessMessage : albums.titleOfSelectedItem
    }

    private func updateDateTimeline(for snapshot: LibraryAssets?) {
        dateTimelineGeneration &+= 1
        let generation = dateTimelineGeneration
        dateTimelineWork?.cancel()
        dateTimelineWork = nil
        guard let snapshot else {
            thumbnails.updateDateGroups([])
            return
        }
        let dates = snapshot.dateValues(for: sort)
        guard !dates.isEmpty else {
            thumbnails.updateDateGroups([])
            return
        }
        let sort = self.sort
        let work = DispatchWorkItem { [weak self] in
            guard self != nil else { return }
            let groups = LibraryDateGrouping.groups(dates: dates, sort: sort)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.dateTimelineGeneration == generation else { return }
                self.dateTimelineWork = nil
                self.thumbnails.updateDateGroups(groups)
            }
        }
        dateTimelineWork = work
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    private var notifiedLimitedAccess = false
    private var limitedAccessMessage: String {
        L10n.t("library.limited", "只能查看获准访问的照片")
    }

    @objc private func changeAlbum(_ sender: NSPopUpButton) {
        if sender.selectedItem?.identifier?.rawValue == "library.settings" {
            sender.selectItem(at: membershipAlbums.firstIndex { $0.id == albumID }.map { $0 + 1 } ?? 0)
            ViewerWindowController.openPhotosSettings()
            return
        }
        let next = sender.selectedItem?.representedObject as? String
        guard editor == nil, !isPeeking, next != albumID, hasAccess() else { return }
        membershipCommands.invalidate()
        cancelCopyLookup()
        clearWritebackHint()
        stopSlideshow()
        albumID = next
        preferences.set(next, forKey: Self.recentAlbumKey)
        clearSnapshot()
        show(.loading)
        focusCanvas()
        reload()
    }

    private func clearSnapshot(rememberSelection: Bool = false, preservingComparison: Bool = false,
                               preservingSearch: Bool = false, preservingViewportAt viewportIndex: Int? = nil) {
        pagingCadence.reset()
        gallery.invalidate()
        if !preservingComparison { endComparison(resume: false) }
        mediaScopeReady = false
        stopLivePhoto()
        stopVideo()
        let original = preservingSearch ? nil : searchRemembered
        if !preservingSearch {
            searchRemembered = nil
            searchRestorePending = false
        }
        let previous = original.flatMap { saved in saved.selected.map { ($0, saved.index, saved.paused) } }
            ?? selected.map { ($0, index, preview.member == nil ? status.awaitingAction : preview.pausedStatus(for: nil)) } ?? restoreSelection
        if rememberSelection, selected != nil { preview.rememberPause(status) }
        if rememberSelection, let original {
            selection = original.selection
            if let item = original.selected {
                pendingSearchViewport = SearchViewport(item: item, state: original.viewport, member: original.member, paused: original.paused)
            }
        } else if !rememberSelection {
            pendingSearchViewport = nil
        }
        if !preservingSearch { setSearchScope(nil) }
        if !rememberSelection {
            preview.clearPauses()
            selection = LibraryFilmstripSelection()
        }
        filmstripMenuTarget = nil
        cancelImage()
        preview.reset()
        canvas.menu = nil
        selected = nil
        assets = nil
        emptyReviewScope = nil
        pendingZoom = nil
        if !rememberSelection { restoredPeekZoom = nil }
        resetToolRequests(preservingOriginals: rememberSelection)
        restoreSelection = rememberSelection ? previous : nil
        closeReview()
        index = 0
        position.stringValue = ""
        thumbnails.replace(with: nil, preservingViewportAt: viewportIndex)
        updateDateTimeline(for: nil)
        canvas.set(image: nil, resetToFit: true, isNew: false)
    }


    private func showNameSortProgress(_ pending: Bool) {
        nameSortProgress.isHidden = !pending
        if pending { nameSortProgress.startAnimation(nil) } else { nameSortProgress.stopAnimation(nil) }
        updateBrowseBar()
    }

    private func reload(preservingSearch: Bool = false, preservingCleanup: Bool = false) {
        if !preservingSearch { _ = adoptPendingSort() }
        gallery.panel?.suspend()
        guard hasAccess() else { return }
        // Limited access can change the accessible assets without changing permission.
        endPageFade()
        mediaScopeReady = false
        stopLivePhoto()
        stopVideo()
        preview.cancelLookup()
        if selected?.isVideo == true || preview.member != nil {
            if preview.member != nil { preview.rememberPause(status) }
            cancelImage()
            clearDetails()
            canvas.set(image: nil, resetToFit: true, isNew: false)
        }
        updateToolButtons()
        if !source.canEditAlbumMembership { membershipCommands.stop() }
        editor?.setValidating(true)
        if !preservingCleanup { closeReview() }
        scopeLoadPending = true
        loadGeneration += 1
        if preservingSearch { searchController.beginScopeRefresh() }
        else { setSearchScope(nil) }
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
            // A filtered filmstrip can lose a match while its editable original remains in this album.
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map(snapshot.item(at:))
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            self.populateMenu(available)
            self.baseAssets = snapshot
            self.visibleAsync(from: snapshot) { [weak self] visible in
                guard let self, self.loadGeneration == generation, self.hasAccess() else { return }
                self.scopeLoadPending = false
                let searchSnapshot: LibraryAssets?
                if preservingSearch {
                    self.searchScopeGeneration &+= 1
                    let results = self.searchController.refreshScope(visible, scopeID: self.albumID ?? "",
                                                                    generation: self.searchScopeGeneration)
                    searchSnapshot = results.map { LibrarySearchFilter($0) as LibraryAssets }
                } else {
                    searchSnapshot = nil
                }
                if preservingCleanup, self.cleanupSnapshot?.source.count != (searchSnapshot ?? visible).count {
                    self.closeReview()
                }
                if searchSnapshot != nil { self.rememberSearchScope(visible) }
                self.searchRemembered?.assets = visible
                if self.searchRestorePending {
                    self.searchRestorePending = false
                    self.restoreSearchScope(beforeIntegration: true)
                }
                self.integrate(searchSnapshot ?? visible, refreshed: true, preservingSearch: preservingSearch)
                if self.source.hasLimitedAccess && !self.notifiedLimitedAccess && visible.count > 0 {
                    self.flashBrowseHint(self.limitedAccessMessage, duration: 4)
                }
                self.notifiedLimitedAccess = self.source.hasLimitedAccess
                if self.pendingScopeReload {
                    self.pendingScopeReload = false
                    self.reload(preservingSearch: preservingSearch)
                } else if preservingSearch {
                    self.searchController.submitDeferredQuery()
                }
            }
        }
    }

    private func visibleAsync(from base: LibraryAssets, completion: @escaping (LibraryAssets) -> Void) {
        let filter = filterSelection.filter
        guard filter.isActive else {
            completion(base)
            return
        }
        let revision = picksRevision
        let generation = loadGeneration
        let state = picksStore.state()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let visible = LibraryFilteredAssets(base: base, filter: filter, state: state) ?? base
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation, self.hasAccess() else { return }
                // Keep the same scope refresh alive when local picks change mid-scan.
                guard self.picksRevision == revision, self.filterSelection.filter == filter else {
                    self.visibleAsync(from: base, completion: completion)
                    return
                }
                completion(visible)
            }
        }
    }

    /// Applies the active pick filter to a snapshot; inactive filters pass it through.
    private func visible(from base: LibraryAssets) -> LibraryAssets {
        let filter = filterSelection.filter
        guard filter.isActive else { return base }
        return LibraryFilteredAssets(base: base, filter: filter, state: picksStore.state()) ?? base
    }

    /// Adopts a (possibly filtered) snapshot, reconciling selection, originals and presentation.
    private func integrate(_ snapshot: LibraryAssets, refreshed: Bool = false, preservingSearch: Bool = false) {
        let wasValidating = validatingSelection
        defer {
            self.validatingSelection = false
            self.membershipSnapshotReady = true
        }
        // An observer snapshot may arrive between lookup attempts. Keep resolving the same ID.
        let targetID = locatingCopy > 0 ? createdPhotoID : pendingEditTarget
        let requested = targetID.flatMap { snapshot.index(of: $0) }
        let id = self.restoreSelection?.item.id ?? self.selected?.id
        pendingEditTarget = nil
        let previousIndex = self.restoreSelection?.index ?? self.index
        if snapshot.count < 2 { self.stopSlideshow() }
        if snapshot.count == 0 {
            self.canvas.endPeek()
            self.updateDateTimeline(for: nil)
            self.clearSnapshot(preservingSearch: preservingSearch)
            self.emptyReviewScope = snapshot
            if preservingSearch {
                self.assets = snapshot
                self.mediaScopeReady = (searchRemembered?.assets.count ?? 0) > 0
            }
            self.show(.empty)
        } else {
            let previousMembers = selection.members
            self.selection.reconcile(in: snapshot)
            if let target = self.filmstripMenuTarget,
               snapshot.index(of: target.item.id).map(snapshot.item(at:)) != target.item {
                self.filmstripMenuTarget = nil
            }
            let previewIndex = self.restoredPeekZoom.flatMap { snapshot.index(of: $0.id) }
            let next = requested ?? previewIndex ?? id.flatMap(snapshot.index(of:))
                ?? self.selection.nearest(to: previousIndex) ?? min(previousIndex, snapshot.count - 1)
            if self.selection.members.isEmpty || ((requested != nil || previewIndex != nil) && self.selection.members[next] == nil) {
                _ = self.selection.pick(next, modifiers: [], displayed: next, in: snapshot)
            }
            // Preserve manual scrolling and a held click when refresh keeps the same selection in place.
            let keepViewport = refreshed && previousIndex == next && previousMembers == selection.members
                && id == snapshot.item(at: next).id
            self.assets = snapshot
            let restoredViewport = self.thumbnails.replace(with: snapshot, preservingViewportAt: keepViewport ? next : nil)
            self.updateDateTimeline(for: snapshot)
            let originalIsCurrent = self.originals.item.map { item in
                snapshot.index(of: item.id).map(snapshot.item(at:)) == item
            } ?? false
            if !originalIsCurrent { self.originals.cancel() }
            self.mediaScopeReady = true
            self.validatingSelection = false
            self.display(next, in: snapshot, preservingOriginals: originalIsCurrent, refreshed: refreshed,
                         localOnly: gallery.active, revealInStrip: !restoredViewport)
            gallery.panel?.replace(.photos(snapshot, source, picksStore.state()), current: next)
            if originalIsCurrent { self.originals.resumeConfirmedExport() }
            self.reconcileComparison(in: snapshot)
            if wasValidating {
                self.photoExport?.setSuspended(false)
                self.refreshInspection()
                self.updateToolButtons()
            }
            self.clipboard.resumeAnalysisIfNeeded()
            self.updateSlideshow()
        }
        if !preservingSearch { self.setSearchScope(self.assets) }
        if let createdPhotoID {
            if snapshot.index(of: createdPhotoID) == nil && locatingCopy > 0 && locatingCopy < 4 {
                locatingCopy += 1
                let attempt = locatingCopy
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35 * Double(attempt)) { [weak self] in
                    guard let self, self.createdPhotoID == createdPhotoID, self.locatingCopy == attempt,
                          !self.stopped, self.editor == nil, self.albumID == nil else { return }
                    self.revalidateSnapshot()
                }
                return
            }
            self.createdPhotoID = nil
            let wasLocating = locatingCopy > 0
            locatingCopy = 0
            let message = L10n.t("photoLibrary.edit.created", "已另存为新照片")
            if snapshot.index(of: createdPhotoID) != nil { flashMessage(message) }
            else if wasLocating { flashMessage(L10n.t("photoLibrary.edit.notVisible", "新照片已保存，但暂时无法在图库中找到。")) }
            else if let window = view.window {
                let alert = NSAlert()
                alert.messageText = message
                alert.informativeText = L10n.t("photoLibrary.edit.savedLocation", "新照片已存入系统图库，当前列表中未显示。")
                alert.addButton(withTitle: L10n.t("photoLibrary.edit.reveal", "在图库中查看"))
                alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard response == .alertFirstButtonReturn, let self, self.hasAccess() else { return }
                    self.searchController.close()
                    self.albumID = nil
                    self.preferences.removeObject(forKey: Self.recentAlbumKey)
                    self.filterSelection = LibraryPickFilterSelection()
                    self.createdPhotoID = createdPhotoID
                    self.locatingCopy = 1
                    self.refreshScope()
                }
            }
        }
    }

    private func selectDuringEdit(_ next: Int, selection updated: LibraryFilmstripSelection, in assets: LibraryAssets) {
        if let editor, editor.canAdjust, assets.item(at: next) != editor.item {
            syncStripHighlight()
            editor.requestLeave(target: assets.item(at: next).id)
            return
        }
        guard editor?.canLeavePreparation == true, assets.item(at: next) != editor?.item, hasAccess() else {
            // AppKit updates its highlight before calling the native selection delegate.
            syncStripHighlight()
            return
        }
        let needsRendition = selected == assets.item(at: next)
        dismissEdit()
        selection = updated
        display(next, in: assets)
        if needsRendition { resumeCanvas() }
    }

    func select(_ clicked: Int, modifiers: NSEvent.ModifierFlags = [], paging: Bool = true) {
        guard let assets, (0..<assets.count).contains(clicked), !validatingSelection else { return }
        cancelCopyLookup()
        if editor != nil {
            var updated = selection
            let next = updated.pick(clicked, modifiers: modifiers, displayed: index, in: assets)
            selectDuringEdit(next, selection: updated, in: assets)
            return
        }
        guard selectionAvailable else { return }
        filmstripMenuTarget = nil
        if let comparison, comparison.grid != nil, !assets.item(at: clicked).isVideo {
            showComparisonItem(clicked, in: assets); return
        }
        let wasComparing = comparison != nil
        endComparison(resume: false)
        let next = selection.pick(clicked, modifiers: modifiers, displayed: index, in: assets)
        let resume = wasComparing && selected == assets.item(at: next)
        display(next, in: assets, paging: paging && !wasComparing)
        if resume { resumeCanvas() }
    }

    func restorePreviewItem(_ next: Int) {
        guard selectionAvailable, let assets else { return }
        if selection.members[next] != nil { display(next, in: assets, selectionChanged: false) }
        else { select(next, paging: false) }
    }

    private var canSelectAll: Bool {
        selectionAvailable && selected != nil && view.window != nil && view.window === NSApp.keyWindow
    }

    @objc override func selectAll(_ sender: Any?) {
        if let panel = gallery.panel { panel.selectAll(sender); return }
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
        membershipCommands.invalidate()
        refreshCommandMenu()
        syncStripHighlight()
        updateToolButtons()
    }

    private func syncStripHighlight() {
        let paths = Set(selection.members.keys.map { IndexPath(item: $0, section: 0) })
        if strip.collectionView.selectionIndexPaths != paths { strip.collectionView.selectionIndexPaths = paths }
    }

    private func display(_ next: Int, in assets: LibraryAssets, selectionChanged: Bool = true,
                         preservingOriginals: Bool = false, refreshed: Bool = false, localOnly: Bool = false,
                          revealInStrip: Bool = true, paging: Bool = false, fromGallery: Bool = false) {
        #if DEBUG || PAGING_TRACE
        let inputTime = CACurrentMediaTime()
        #endif
        if !paging { endPageFade() }
        clearPagingHint()
        let item = assets.item(at: next)
        let interrupted = refreshed ? restartAfterScopeCheck : nil
        if refreshed || selected != item { restartAfterScopeCheck = nil }
        if let writebackAssetID, writebackAssetID != item.id { clearWritebackHint() }
        if pendingSearchViewport?.item != item { pendingSearchViewport = nil }
        let searchViewport = pendingSearchViewport
        var fadeFrom: PageFadeSource?
        var manualFadeDuration: TimeInterval?
        if paging, mediaScopeReady, let selected, selected.id != item.id,
           !selected.isVideo, !item.isVideo, liveStatus == nil, liveView == nil,
           preview.member == nil, editor == nil, comparison == nil,
           !isPeeking, !slideshow.active, searchViewport == nil, reviewView == nil {
            fadeFrom = canvas.fadeFrame().map { (selected, $0) } ?? pageFadeSource ?? pendingPageSource
            manualFadeDuration = pagingCadence.duration()
        } else if selected != item {
            pagingCadence.reset()
        }
        #if DEBUG || PAGING_TRACE
        if selected != item {
            navigationID += 1
            let scope = pagingTrace.map { PagingTrace.Scope(trace: $0, navigationID: navigationID, generation: nil) }
            scope?.mark(manualFadeDuration == nil ? .nonManual : .input, at: inputTime)
        }
        #endif
        if item.isVideo {
            finishTemporaryPreview(restoringItem: false)
            stopSlideshow()
        }
        let sameVersion = selected == item
        let restoreMember = searchViewport?.member != nil && (!sameVersion || preview.member != searchViewport?.member)
        let restoreSaved = sameVersion && searchViewport != nil && searchViewport?.member == nil && preview.member != nil
        if !sameVersion {
            stopMotion()
        }
        let restoredVersion = restoreSelection?.item == item
        let restoredPause = restoredVersion ? restoreSelection?.paused : nil
        let sameStill = selected?.id == item.id && selected?.isVideo == false && !item.isVideo
        // A paused download is user intent for the asset. Pixels and alternate resources use its revision.
        let paused = sameStill && preview.member == nil ? status.awaitingAction : restoredPause
        restoreSelection = nil
        if !sameVersion { preview.reset() }
        selected = item
        index = next
        #if DEBUG || PAGING_TRACE
        if !sameVersion {
            pagingTrace.map { PagingTrace.Scope(trace: $0, navigationID: navigationID, generation: nil) }?.mark(.selected)
        }
        #endif
        if !sameVersion {
            if !restoredVersion { preview.clearPauses() }
            canvas.allowsZoom = !item.isVideo
            resetToolRequests(preservingOriginals: preservingOriginals)
            if !selectionChanged { refreshCommandMenu() }
        }
        if restoreSaved {
            preview.showCurrent()
            refreshFilename()
        }
        if restoreMember || restoreSaved {
            cancelImage()
            clearDetails()
            canvas.set(image: nil, resetToFit: true, isNew: false)
        }
        if !sameVersion || refreshed || restoreMember || restoreSaved {
            if !restoreMember, showsInfo, editor == nil, canShowDetails { fetchDetails(item) }
            preview.refresh(item, restoring: restoreMember ? searchViewport?.member : nil) { [weak self] leftPreview in
                guard let self, self.selected == item, self.mediaScopeReady, self.hasAccess() else { return }
                if restoreMember {
                    self.refreshDisplayedMember(localOnly: true,
                                                restoring: self.preview.member == searchViewport?.member ? searchViewport?.paused : nil)
                } else if leftPreview { self.refreshDisplayedMember() }
                else { self.refreshCommandMenu() }
            }
        }
        if !sameVersion {
            if !fromGallery && !item.isVideo && !isPeeking && !slideshow.active && preferences.bool(forKey: Self.pagingZoomKey) {
                if canvas.debugHasImage { pendingZoom = canvas.viewState }
            } else { pendingZoom = nil }
            pageFadeSource = nil
            canvas.set(image: nil, resetToFit: true, isNew: false)
        }
        if !item.isVideo, let restored = restoredPeekZoom, restored.id == item.id {
            if canvas.debugHasImage { canvas.applyViewState(restored.zoom) } else { pendingZoom = restored.zoom }
        }
        restoredPeekZoom = nil
        position.stringValue = preview.position(next, of: assets.count)
        if fromGallery {
            pendingZoom = nil
            returningViewport = nil
            pendingSearchViewport = nil
            if sameVersion, !item.isVideo { canvas.fit() }
        }
        if selectionChanged { syncSelection() } else { updateToolButtons() }
        if revealInStrip { strip.scrollTo(index: next) }
        // Reordering the same version must preserve its request and any pending user action.
        // A remembered selection keeps the local-only display across a
        // refresh, so a retried review result never downloads behind the
        // user's back.
        let refreshHDR = pendingHDRAsset == item.id && !isEditingLibraryPhoto && preview.member == nil
        if !isEditingLibraryPhoto { pendingHDRAsset = nil }
        let keepLocal = localOnly || refreshHDR || searchViewport != nil || ((sameStill || restoredVersion) && keepsDisplayLocal)
            || searchRemembered != nil || reviewView != nil
        if sameVersion, keepLocal { keepsDisplayLocal = true }
        guard editor == nil, comparison == nil, !restoreMember else { return }
        if item.isVideo {
            if !sameVersion || refreshed { requestVideoPoster(for: item) }
        } else if let interrupted, sameVersion, interrupted.item == item {
            let allowNetwork = interrupted.network && !localOnly && searchRemembered == nil && reviewView == nil
            requestImage(network: allowNetwork, restoring: interrupted.paused,
                         automaticDownload: interrupted.automaticDownload && !localOnly, localOnly: keepLocal)
        } else if !sameVersion || refreshHDR || restoreSaved || (refreshed && preview.member != nil) ||
                    (searchViewport != nil && canvas.pixelSize == .zero && request == nil) {
            let pause = searchViewport?.paused ?? (sameVersion ? preview.pausedStatus(for: preview.member) : paused)
            requestImage(network: false, restoring: pause, automaticDownload: preview.member == nil, localOnly: keepLocal,
                         fadeFrom: fadeFrom, manualFadeDuration: manualFadeDuration)
        }
    }

    private func requestVideoPoster(for item: LibraryImageItem) {
        cancelImage()
        show(.ready)
        guard mediaScopeReady else { return }
        let generation = canvasRequest.generation
        let size = CGSize(width: 1280, height: 1280)
        var localPreview: CGImage?
        let token = source.request(item: item, size: size, network: false, progress: { _ in }) { [weak self] result in
            guard let self, self.canvasRequest.isCurrent(generation), self.mediaScopeReady, self.selected == item, self.hasAccess() else { return }
            // PhotoKit can deliver the local preview and .cloud before validation returns.
            let image: CGImage?
            let final: Bool
            switch result {
            case let .image(poster, complete):
                image = poster
                final = complete
                localPreview = complete ? nil : poster
            case .cloud, .failure:
                image = localPreview
                localPreview = nil
                final = true
            }
            self.posterValidation?.cancel()
            let id = UUID()
            self.posterValidationID = id
            let apply: (Bool) -> Void = { [weak self] valid in
                guard let self, self.posterValidationID == id else { return }
                self.posterValidationID = nil
                self.posterValidation = nil
                guard self.canvasRequest.isCurrent(generation), self.mediaScopeReady,
                      self.selected == item, self.hasAccess(), valid else { return }
                if let image {
                    self.pendingSearchViewport = nil
                    self.canvas.set(image: image, logicalSize: item.pixelSize, resetToFit: true, isNew: true, draft: !final)
                    localPreview = nil
                    if !final { return }
                }
                self.canvasRequest.finish(generation)
            }
            let work = self.source.validateCanvasItem(item, completion: apply)
            if self.posterValidationID == id { self.posterValidation = work }
        }
        if !canvasRequest.accept(token, for: generation) { source.cancel(token) }
    }

    func navigate(_ delta: Int, bounce: Bool) {
        guard selectionAvailable || editor?.canLeavePreparation == true || editor?.canStartCrop == true, let assets, delta != 0 else { return }
        cancelCopyLookup()
        if comparison?.grid != nil { navigateComparison(delta, in: assets); return }
        let wasComparing = comparison != nil
        let showsPagingHint = canUsePagingControls
        defer { if wasComparing { focusCanvas() } }
        let count = assets.count
        if selection.members.count > 1 {
            let picked = selection.members.keys
            let current = index
            let next = FilmstripSelectionRules.next(in: picked, displayed: current, delta: delta,
                                                    wrap: ViewerViewController.wrapAround)
            if let next {
                if let editor, editor.canStartCrop {
                    if next != index { editor.requestLeave(target: assets.item(at: next).id) }
                    return
                }
                if editor?.canLeavePreparation == true {
                    guard next != index, hasAccess() else { return }
                    dismissEdit()
                }
                filmstripMenuTarget = nil
                endComparison(resume: false)
                display(next, in: assets, selectionChanged: false, paging: !wasComparing)
                if showsPagingHint {
                    let position = picked.lazy.filter { $0 < next }.count + 1
                    flashPagingHint(.pickedPosition(position, of: picked.count))
                }
            } else {
                endComparison(resume: true)
                if bounce { canvas.bounce(direction: delta) }
                if showsPagingHint { flashPagingHint(.boundary(forward: delta > 0, picked: true)) }
            }
            return
        }
        let next = index + delta
        if (0..<count).contains(next) { select(next) }
        else if ViewerViewController.wrapAround { select(delta < 0 ? count - 1 : 0) }
        else {
            endComparison(resume: true)
            if bounce { canvas.bounce(direction: delta) }
            if showsPagingHint { flashPagingHint(.boundary(forward: delta > 0, picked: false)) }
        }
    }

    private func flashPagingHint(_ hint: ViewerPagingHint) {
        guard canUsePagingControls else { return }
        flashBrowseHint(hint.text, duration: hint.duration)
    }

    private func flashBrowseHint(_ text: String, duration: TimeInterval) {
        hidePagingHint?.cancel()
        slideHint.isHidden = true
        pagingHint.message.stringValue = text
        pagingHint.isHidden = false
        NSAccessibility.post(element: view, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let hide = DispatchWorkItem { [weak self] in self?.clearPagingHint() }
        hidePagingHint = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: hide)
    }

    private func clearPagingHint() {
        hidePagingHint?.cancel()
        hidePagingHint = nil
        pagingHint.isHidden = true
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

    func acceptsLibraryMenu(_ sender: Any?) -> Bool {
        guard sender is NSMenuItem else { return true }
        return isViewLoaded && view.window != nil && view.window === NSApp.keyWindow
    }

    @objc(showPhotoSearch:) func showLibraryPhotoSearch(_ sender: Any?) {
        guard browseToolsAvailable, acceptsLibraryMenu(sender) else { return }
        stopSlideshow()
        let wasMounted = searchController.isMounted
        searchController.mount(in: tools.corner, inlineSpace: placeTitleBar(), windowWidth: view.bounds.width)
        if !wasMounted { updateSearchLayout() }
    }

    private func updateSearchLayout() {
        let canvasSize = canvas.bounds.size
        let viewport = canvas.viewState
        if !searchIsMounted && controlVisibility.shownZones.contains(.top) {
            controlVisibility.scheduleHide(.top, after: 1)
        }
        updateLayout()
        // On a size change the canvas preserves absolute zoom and the image center itself.
        if canvas.debugHasImage, canvas.bounds.size == canvasSize { canvas.applyViewState(viewport) }
    }

    var searchIsMounted: Bool { searchController.isMounted }

    private func searchAnalysis(
        _ item: LibraryImageItem, mode: EpiczPhotoSearch.Mode
    ) async -> LibrarySearchAnalysis? {
        guard hasAccess() else { return nil }
        let name: String? = await withCheckedContinuation { continuation in
            source.analysisFilename(for: item) { continuation.resume(returning: $0) }
        }
        guard !Task.isCancelled else { return nil }
        guard let pixel = await LibraryLocalImageRead().read(item, maxPixel: 1024, from: source) else {
            if let name { return LibrarySearchAnalysis(filename: name) }
            return nil
        }
        let vision = try? await recognizeSearchImage(pixel, mode)
        return LibrarySearchAnalysis(categories: vision?.categories, text: vision?.text, filename: name,
                                     isTextLimited: vision?.isTextLimited == true)
    }

    private func rememberSearchScope(_ assets: LibraryAssets) {
        guard searchRemembered == nil else { return }
        let pending = pendingSearchViewport.flatMap { $0.item == selected ? $0 : nil }
        let viewport = pending?.state ?? returningViewport.flatMap { $0.item == selected ? $0.state : nil } ?? canvas.imageViewport
        searchRemembered = SearchRestore(assets: assets, selection: selection, selected: selected, index: index,
                                         paused: pending == nil ? status.awaitingAction : pending?.paused,
                                         viewport: viewport, member: pending == nil ? preview.member : pending?.member)
    }

    private func applySearchResults(_ results: [LibraryImageItem]) {
        guard let assets, searchController.isMounted, editor == nil, hasAccess() else { return }
        closeReview()
        let wasComparing = comparison != nil
        rememberSearchScope(assets)
        endComparison(resume: false)
        returningViewport = nil
        pausedCanvas = nil
        let filter = LibrarySearchFilter(results)
        self.assets = filter
        filmstripMenuTarget = nil
        thumbnails.replace(with: filter)
        updateDateTimeline(for: filter)
        selection.reconcile(in: filter)
        guard filter.count > 0 else {
            gallery.invalidate()
            stopMotion()
            stopSlideshow()
            cancelImage()
            preview.reset()
            selected = nil
            resetToolRequests()
            position.stringValue = ""
            canvas.set(image: nil, resetToFit: true, isNew: false)
            show(.empty)
            return
        }
        let next = selected.flatMap { filter.index(of: $0.id) } ?? selection.nearest(to: index) ?? 0
        if selection.members.isEmpty { _ = selection.pick(next, modifiers: [], displayed: next, in: filter) }
        let resumeStill = wasComparing && selected == filter.item(at: next) && selected?.isVideo == false
        display(next, in: filter, localOnly: true)
        gallery.panel?.replace(.photos(filter, source, picksStore.state()), current: next)
        if resumeStill { requestImage(network: false, localOnly: true) }
    }

    private func restoreSearchScope(beforeIntegration: Bool = false) {
        guard let remembered = searchRemembered, hasAccess() else { return }
        if scopeLoadPending {
            searchRestorePending = true
            return
        }
        searchRemembered = nil
        closeReview()
        let base = remembered.assets
        selection = remembered.selection
        selection.reconcile(in: base)
        assets = base
        filmstripMenuTarget = nil
        if !beforeIntegration { thumbnails.replace(with: base) }
        let target = remembered.selected.flatMap { base.index(of: $0.id) }
            ?? selection.nearest(to: remembered.index) ?? min(remembered.index, base.count - 1)
        guard target >= 0 else { return }
        let item = base.item(at: target)
        if beforeIntegration {
            restoreSelection = (item, target, item.id == remembered.selected?.id ? remembered.paused : nil)
        }
        // Reuse the current rendition when possible. Otherwise restore the viewport with
        // the first frame. Info can re-dock before or after that frame changes the canvas contents.
        if item == remembered.selected {
            if selected == item, preview.member == remembered.member, canvas.pixelSize != .zero {
                pendingSearchViewport = nil
                canvas.applyImageViewport(remembered.viewport)
            } else {
                pendingSearchViewport = SearchViewport(item: item, state: remembered.viewport, member: remembered.member, paused: remembered.paused)
                restoreSelection = (item, target, remembered.paused)
            }
        }
        if !beforeIntegration {
            if selection.members.isEmpty { _ = selection.pick(target, modifiers: [], displayed: target, in: base) }
            display(target, in: base, localOnly: true)
            gallery.panel?.replace(.photos(base, source, picksStore.state()), current: target)
        }
    }

    /// Keeps the search aligned with the loaded scope. The snapshot stays lazy:
    /// its items are only enumerated when a search is actually submitted. A
    /// change of album, order or snapshot generation invalidates a running
    /// search.
    private func setSearchScope(_ snapshot: LibraryAssets?) {
        searchScopeGeneration &+= 1
        searchController.setScope(snapshot, scopeID: albumID ?? "", generation: searchScopeGeneration)
    }

    // MARK: - Review

    // The browser clears its assets on an empty album. Keep the exact filtered snapshot for cleanup.
    private var emptyReviewScope: LibraryAssets?
    private var reviewScope: LibraryAssets? { assets ?? emptyReviewScope }
    private var cleanupSnapshot: CleanupLibraryReview?
    private var reviewRefreshPending = false
    private(set) var reviewView: CleanupWindowController? {
        didSet {
            if reviewView != nil { pagingCadence.reset() }
            updateBrowseBar()
        }
    }

    @objc func toggleCleanup(_ sender: Any?) {
        guard acceptsLibraryMenu(sender), hasAccess(), libraryToolsAvailable,
              let parent = view.window, parent.attachedSheet == nil else { return }
        if let reviewView { reviewView.present(); return }
        guard !scopeLoadPending, let scope = reviewScope else { return }
        stopSlideshow()
        let album = membershipAlbums.first { $0.id == albumID }
        let isSearch = searchRemembered != nil
        let title = isSearch ? L10n.t("photoLibrary.review.searchScope", "搜索结果")
            : album?.displayTitle ?? L10n.t("photoLibrary.allPhotos", "所有照片")
        if cleanupSnapshot?.canResume != true { cleanupSnapshot?.discard(); cleanupSnapshot = nil }
        let snapshot = cleanupSnapshot ?? CleanupLibraryReview(source: .photos(source, scope, title, album, isSearch))
        cleanupSnapshot = snapshot
        weak var session: CleanupWindowController?
        let controller = CleanupWindowController(parent: parent, library: snapshot) { [weak self] changed in
            guard let self, let session, self.reviewView === session else { return }
            self.reviewView = nil
            guard self.hasAccess() else { return }
            if changed || self.reviewRefreshPending {
                self.reviewRefreshPending = false
                // Only a scan against a fresh snapshot may be suspended.
                let refreshed = !changed && !self.source.hasLimitedAccess && self.cleanupSnapshot?.canResume == true
                self.revalidateSnapshot(preservingCleanup: refreshed)
            } else if self.cleanupSnapshot?.canResume != true {
                self.cleanupSnapshot?.discard()
                self.cleanupSnapshot = nil
            }
            self.focusCanvas()
        }
        controller.librarySort = sort
        controller.filterLibrary = { [weak self] assets in self?.visible(from: assets) ?? LibrarySearchFilter([]) }
        session = controller
        reviewView = controller
        controller.present()
    }

    @objc func showPhotoReview(_ sender: Any?) { toggleCleanup(sender) }

    private func closeReview() {
        reviewRefreshPending = false
        if let controller = reviewView {
            // Release the outgoing window's scanner claim before stopping the viewer's source.
            reviewView = nil
            controller.parentClosed()
        }
        cleanupSnapshot?.discard()
        cleanupSnapshot = nil
    }

    @objc func navigateBackward(_ sender: Any?) { navigateFromSender(sender, delta: -1) }
    @objc func navigateForward(_ sender: Any?) { navigateFromSender(sender, delta: 1) }

    private func navigateFromSender(_ sender: Any?, delta: Int) {
        if let button = sender as? ToolbarButton,
           button === pagingControls?.previous.button || button === pagingControls?.next.button {
            guard hasAccess(), canUsePagingControls else { return }
        }
        navigate(delta, bounce: true)
    }
    @objc func goFirst(_ sender: Any?) { select(0) }
    @objc func goLast(_ sender: Any?) { select((assets?.count ?? 0) - 1) }
    @objc func zoomIn(_ sender: Any?) { if let panel = gallery.panel { panel.larger() } else { zoomTarget?.zoomIn() } }
    @objc func zoomOut(_ sender: Any?) { if let panel = gallery.panel { panel.smaller() } else { zoomTarget?.zoomOut() } }
    @objc func zoomFit(_ sender: Any?) { zoomTarget?.fit(animate: true) }
    @objc func zoomActual(_ sender: Any?) { zoomTarget?.actualSize() }

    private let eyeZoom = EyeZoom()
    private var canZoomToEye: Bool {
        canInspect && mediaScopeReady && comparison == nil && !isPeeking && !canvas.isAnimated &&
        !canvas.isShowingDraft && !canvas.isCropping && view.window?.attachedSheet == nil
    }

    @objc func zoomToEye(_ sender: Any?) {
        guard canZoomToEye, let item = displayedAsset else { return }
        let member = preview.member
        eyeZoom.toggle(in: canvas, valid: { [weak self] in
            guard let self else { return false }
            return self.hasAccess() && self.canZoomToEye && self.displayedAsset == item && self.preview.member == member
        }, missing: { [weak self] in self?.flashMessage(L10n.t("msg.noFace", "未能定位双眼")) })
    }
    private var canEnterGallery: Bool {
        selectionAvailable && mediaScopeReady && !scopeLoadPending && selected != nil && !isPeeking &&
        comparison == nil && reviewView == nil && !slideshow.active && !exportBusy && !shareBusy &&
        batch == nil && !originals.isBusy && view.window != nil && view.window?.attachedSheet == nil
    }

    @objc func toggleThumbnailGallery(_ sender: Any?) {
        if let panel = gallery.panel { panel.openFocused(); return }
        guard canEnterGallery, let assets, let original = selected, source.isCurrent(original) else { return }
        pagingCadence.reset()
        let playing = video.pauseForGallery()
        stopLivePhoto()
        strip.cancelCentering()
        controlVisibility.setVisible(false)
        let state = GallerySelection(current: index, selected: IndexSet(selection.members.keys), anchor: selection.rangeAnchor)
        gallery.present(in: view, canvas: canvas, snapshot: .photos(assets, source, picksStore.state()), selection: state,
                        toggleStrip: { [weak self] in self?.toggleFilmstrip(nil) }) { [weak self] panel, target in
            guard let self else { return }
            if let target {
                guard self.canEnterGallery, let current = self.assets,
                      panel.snapshot.matches(target, in: .photos(current, self.source, self.picksStore.state()), at: target),
                      self.source.isCurrent(current.item(at: target)) else { self.revalidateSnapshot(); return }
                var next = panel.librarySelection ?? LibraryFilmstripSelection()
                if next.members.isEmpty {
                    let paths = Set(panel.selection.committed(to: target).map { IndexPath(item: $0, section: 0) })
                    guard next.adopt(paths, preferred: target, displayed: self.index, in: current) == target else { return }
                }
                self.gallery.dismiss(canvas: self.canvas, target: target, current: nil)
                self.selection = next
                self.filmstripMenuTarget = nil
                self.display(target, in: current, fromGallery: true)
            } else {
                self.gallery.dismiss(canvas: self.canvas, target: nil, current: original == self.selected ? .asset(original.id) : nil)
                if playing && original == self.selected && self.canEnterGallery { self.toggleVideoPlayback(nil) }
            }
            self.canvas.endGalleryInput()
            self.updateBrowseBar()
        }
        updateBrowseBar()
    }

    @objc func toggleFilmstrip(_ sender: Any?) {
        if let panel = gallery.panel { panel.onStrip?(); return }
        guard browseToolsAvailable else { return }
        stripVisible.toggle()
        updateLayout()
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        updateSearchPlacement()
        updateDetailsLayout()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateHistogramVisibility()
        searchController.updateKeyLoopIfNeeded(in: view.window)
        comparison?.resize()
    }

    func suspendCanvas(preserveViewport: Bool) {
        stopMotion()
        if preserveViewport, let selected, canvas.currentImage != nil { returningViewport = (selected, canvas.imageViewport) }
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
        if let selected, selected.isVideo { requestVideoPoster(for: selected); return }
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

    private var zoomTarget: ZoomableImageView? {
        guard displayedAsset?.isVideo == false else { return nil }
        if let comparison { return comparison.zoomTarget }
        return canvas.currentImage != nil ? canvas : nil
    }

    func endPageFade() {
        // The second check also delivers the target. Removing an overlay alone must
        // not cancel that delivery. cancelImage invalidates both on a new request.
        if pendingPageSource != nil { pageFadeValidation?.cancel() }
        pageFadeValidation = nil
        pageFadeSource = nil
        pendingPageSource = nil
        delayingPageNotice = false
        canvas.endFade()
    }

    func cancelImage() {
        restartAfterScopeCheck = nil
        pageFadeValidation?.cancel()
        posterValidationID = nil
        posterValidation?.cancel()
        posterValidation = nil
        eyeZoom.reset()
        let pending = canvasRequest.cancel()
        #if DEBUG || PAGING_TRACE
        if pending != nil { requestTrace?.mark(.cancel) }
        requestTrace = nil
        #endif
        endPageFade()
        preview.cancelTransfer()
        if let pending { source.cancel(pending) }
    }

    func requestImage(network: Bool, restoring paused: Status? = nil, automaticDownload: Bool = true, localOnly: Bool = false,
                      fadeFrom: PageFadeSource? = nil, manualFadeDuration: TimeInterval? = nil) {
        guard let item = selected, !item.isVideo, comparison == nil, hasAccess() else { return }
        cancelImage()
        keepsDisplayLocal = !network && (localOnly || searchRemembered != nil || reviewView != nil)
        // cancelImage() already started this generation.
        let generation = canvasRequest.generation
        let paging = fadeFrom != nil && paused == nil
        #if DEBUG || PAGING_TRACE
        let trace = pagingTrace.map { PagingTrace.Scope(trace: $0, navigationID: navigationID, generation: generation) }
        requestTrace = trace
        #endif
        if paging, let fadeFrom {
            // PhotoKit validates asynchronously. Suppress the first notice before show(.loading).
            delayingPageNotice = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.canvasRequest.isCurrent(generation), self.delayingPageNotice,
                      self.status == .loading, self.canvas.pixelSize == .zero else { return }
                self.delayingPageNotice = false
                self.renderNotice()
            }
            #if DEBUG || PAGING_TRACE
            trace?.mark(.validationStart)
            #endif
            pendingPageSource = fadeFrom
            pageFadeValidation = source.validateCanvasItem(fadeFrom.item) { [weak self] valid in
                #if DEBUG || PAGING_TRACE
                trace?.mark(.validationEnd)
                #endif
                guard let self, self.canvasRequest.isCurrent(generation), self.selected == item,
                      self.pendingPageSource != nil else { return }
                self.pendingPageSource = nil
                self.pageFadeValidation = nil
                guard self.mediaScopeReady, self.hasAccess(), valid, self.canvas.pixelSize == .zero else { return }
                self.pageFadeSource = fadeFrom
                self.canvas.holdPage(fadeFrom.frame)
            }
        }
        show(paused ?? (network ? .downloading(0) : .loading))
        let member = preview.member
        let progress: (Double) -> Void = { [weak self] value in
            guard let self, self.canvasRequest.isCurrent(generation), network, self.hasAccess(),
                   let next = self.status.advancingDownload(to: value) else { return }
            self.showDownloadProgress(next)
        }
        // A limited library can still report access while the selected asset is gone.
        // Skip interim drafts without cancelling an authorized download. Only a terminal
        // result needs to be requested again after the snapshot confirms the same version.
        func acceptsResult(_ viewer: SystemPhotoLibraryViewController, terminal: Bool) -> Bool {
            guard viewer.canvasRequest.isCurrent(generation), viewer.selected == item, viewer.hasAccess() else { return false }
            if viewer.mediaScopeReady { return true }
            if terminal {
                viewer.cancelImage()
                viewer.restartAfterScopeCheck = InterruptedRequest(item: item, network: network, paused: paused,
                                                                   automaticDownload: automaticDownload)
            }
            return false
        }
        let finish: (LibraryImageResult) -> Void = { [weak self] result in
            #if DEBUG || PAGING_TRACE
            trace?.mark(.callback)
            #endif
            let terminal: Bool
            if case .image(_, final: false) = result { terminal = false } else { terminal = true }
            guard let self, acceptsResult(self, terminal: terminal) else {
                #if DEBUG || PAGING_TRACE
                trace?.mark(.discard)
                #endif
                return
            }
            switch result {
            case let .image(image, final):
                self.pendingPageSource = nil
                let outgoing = self.pageFadeSource
                let needsFade = ZoomableImageView.fadeTransition && (manualFadeDuration ?? 0.25) > 0
                #if DEBUG || PAGING_TRACE
                let rechecking = outgoing != nil && needsFade
                #endif
                let install: (Bool) -> Void = { [weak self] valid in
                    #if DEBUG || PAGING_TRACE
                    if rechecking { trace?.mark(.recheckEnd) }
                    #endif
                    guard let self, acceptsResult(self, terminal: final) else {
                        #if DEBUG || PAGING_TRACE
                        trace?.mark(.discard)
                        #endif
                        return
                    }
                    // Draft and final callbacks may both have started a recheck before either installed.
                    let first = self.canvas.pixelSize == .zero
                    let approved = self.pageFadeSource
                    self.pageFadeValidation = nil
                    if final {
                        self.canvasRequest.finish(generation)
                        self.show(.ready)
                    }
                    self.pageFadeSource = nil
                    if !valid { self.canvas.endFade(); self.delayingPageNotice = false }
                    // PhotoKit can stop returning the outgoing asset before its change reaches this window.
                    let fadeFrom = first && valid && ZoomableImageView.fadeTransition ? approved?.frame : nil
                    if paging && first && !final && !self.delayingPageNotice {
                        self.delayingPageNotice = true
                        self.renderNotice()
                    }
                    self.canvas.set(image: image, logicalSize: member == nil ? item.pixelSize : nil, resetToFit: first,
                                    isNew: first, draft: !final, fadeFrom: fadeFrom, manualFadeDuration: manualFadeDuration)
                    #if DEBUG || PAGING_TRACE
                    if first { trace?.mark(.firstPixel) }
                    trace?.mark(final ? .final : .draft)
                    #endif
                    if first {
                        if self.isPeeking { self.fitPeekWindow() }
                        else if let zoom = self.pendingZoom { self.canvas.applyViewState(zoom) }
                        self.pendingZoom = nil
                    }
                    if let returning = self.returningViewport {
                        self.returningViewport = nil
                        if returning.item == item { self.canvas.applyViewState(returning.state.viewState) }
                    }
                    if let viewport = self.pendingSearchViewport, viewport.item == item {
                        self.pendingSearchViewport = nil
                        if viewport.member == member { self.canvas.applyImageViewport(viewport.state) }
                    }
                    if final { self.clipboard.scheduleAnalysis() }
                }
                if let outgoing, needsFade {
                    #if DEBUG || PAGING_TRACE
                    trace?.mark(.recheckStart)
                    #endif
                    self.pageFadeValidation?.cancel()
                    self.pageFadeValidation = self.source.validateCanvasItem(outgoing.item, completion: install)
                } else {
                    self.pageFadeValidation?.cancel()
                    install(outgoing == nil)
                }
            case .cloud:
                #if DEBUG || PAGING_TRACE
                trace?.mark(.cloud)
                #endif
                self.canvasRequest.finish(generation)
                self.endPageFade()
                if let paused {
                    self.show(paused)
                } else if !network && (self.keepsDisplayLocal || self.searchRemembered != nil || self.reviewView != nil) {
                    self.keepsDisplayLocal = true
                    self.show(.cloud)
                } else if network {
                    self.show(.failure(network: true))
                } else if automaticDownload || self.slideshow.active {
                    self.requestImage(network: true)
                } else { self.show(.cloud) }
            case .failure:
                #if DEBUG || PAGING_TRACE
                trace?.mark(.failure)
                #endif
                self.canvasRequest.finish(generation)
                self.endPageFade()
                self.keepsDisplayLocal = self.keepsDisplayLocal || (!network && (self.searchRemembered != nil || self.reviewView != nil))
                self.show(paused ?? .failure(network: network))
            }
        }
        if member != nil {
            guard mediaScopeReady else { return }
            preview.request(item, network: network, progress: progress, completion: finish)
        } else {
            requestedHDR = prefersHDR
            #if DEBUG || PAGING_TRACE
            let token = PagingTrace.$requestScope.withValue(trace) {
                source.requestDisplay(item, hdr: requestedHDR, network: network, progress: progress, completion: finish)
            }
            #else
            let token = source.requestDisplay(item, hdr: requestedHDR, network: network, progress: progress, completion: finish)
            #endif
            if !canvasRequest.accept(token, for: generation) { source.cancel(token) }
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        if let batch { batch.stop(); return }
        if exportBusy { cancelExport(preservingPublishedResult: true); return }
        if let liveStatus {
            switch liveStatus {
            case .cloud: requestLivePhoto(network: true)
            case .failure(let network): requestLivePhoto(network: network)
            case .loading, .downloading, .missingLiveResource: stopLivePhoto()
            default: return
            }
            focusCanvas()
            return
        }
        switch status {
        case .empty:
            guard hasAccess(), searchRemembered == nil else { return }
            if filterSelection.filter.isActive {
                setPickFilter(filterMenuItem(tag: LibraryPickFilterTag.all))
            } else if source.hasLimitedAccess {
                ViewerWindowController.openPhotosSettings()
                return
            }
        case .cloud: requestImage(network: true)
        case .failure(let network): requestImage(network: network && !keepsDisplayLocal, localOnly: keepsDisplayLocal)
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
        renderNotice()
    }

    /// Download progress does not change command availability. Avoid rebuilding
    /// the browse bar and repeating PhotoKit capability checks for every percent.
    private func showDownloadProgress(_ next: Status) {
        guard case let .downloading(percent) = next else {
            show(next)
            return
        }
        status = next
        message.stringValue = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent)
        button.title = L10n.t("alert.cancel", "取消")
        button.isHidden = false
        notice.isHidden = false
    }

    private func renderNotice() {
        #if DEBUG || PAGING_TRACE
        let hidden = notice.isHidden
        defer { if hidden != notice.isHidden { requestTrace?.mark(notice.isHidden ? .noticeHidden : .notice) } }
        #endif
        updateBrowseBar()
        let isLive = liveStatus != nil
        let text: String
        var action: String?
        switch liveStatus ?? status {
        case .ready: text = ""
        case .loading:
            if isLive { text = L10n.t("photoLibrary.liveLoading", "正在准备实况照片…") }
            else if delayingPageNotice { text = "" }
            else { text = L10n.t("photoLibrary.loading", "正在载入…") }
            if isLive { action = L10n.t("alert.cancel", "取消") }
        case .empty:
            let filtered = searchRemembered == nil && filterSelection.filter.isActive
            text = filtered ? L10n.t("library.noMatches", "没有符合筛选条件的照片") : L10n.t("photoLibrary.empty", "没有照片")
                + (source.hasLimitedAccess ? "\n" + limitedAccessMessage : "")
            if filtered { action = L10n.t("library.clearFilters", "清除筛选条件") }
            else if searchRemembered == nil && source.hasLimitedAccess { action = L10n.t("library.settings", "系统设置…") }
        case .cloud:
            if isLive { text = L10n.t("photoLibrary.liveCloud", "实况照片的动态内容储存在 iCloud 中。") }
            else { text = L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。") }
            action = L10n.t("photoLibrary.download", "下载以查看")
        case let .downloading(percent):
            text = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent)
            action = L10n.t("alert.cancel", "取消")
        case .missingLiveResource:
            text = L10n.t("photoLibrary.liveMissingResource", "照片图库缺少播放此实况照片所需的资源。")
            action = L10n.t("dp.close", "关闭")
        case .failure(let network):
            if network { text = Status.downloadFailureMessage }
            else if isLive { text = L10n.t("photoLibrary.liveFailure", "无法载入实况照片的动态内容。") }
            else { text = L10n.t("photoLibrary.failure", "无法载入此照片。") }
            action = L10n.t("photoLibrary.retry", "重试")
        }
        if let batchMessage {
            message.stringValue = batchMessage
            button.title = L10n.t("alert.cancel", "取消")
            button.isHidden = !batchRunning
            notice.isHidden = false
            return
        }
        let motionNeedsAction = isLive && action != nil
        if exportBusy || (exportMessage != nil && !motionNeedsAction) {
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
    private func videoTarget(_ sender: Any?) -> LibraryImageItem? {
        guard mediaScopeReady, video.isSupported, let window = view.window, window === NSApp.keyWindow,
              window.attachedSheet == nil, !(window.firstResponder is NSText),
              let item = commandAsset(sender), item.isVideo else { return nil }
        return item
    }

    @objc func toggleVideoPlayback(_ sender: Any?) {
        guard hasAccess(), let item = videoTarget(sender), source.isCurrent(item) else { return }
        if item != displayedAsset {
            guard let assets, let next = assets.index(of: item.id), assets.item(at: next) == item else { return }
            endComparison(resume: false)
            display(next, in: assets, selectionChanged: false)
        }
        let fromTransport = sender is VideoBar
        video.toggle(item, fromTransport: fromTransport, isCurrent: videoValidator(for: item))
        if !fromTransport { focusCanvas() }
    }

    @objc private func stopVideo() { video.stop() }

    @objc func stopMotion() {
        stopLivePhoto()
        stopVideo()
    }

    private func videoValidator(for item: LibraryImageItem) -> () -> Bool {
        { [weak self] in
            guard let self else { return false }
            return self.hasAccess() && self.mediaScopeReady && self.displayedAsset == item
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
        canChangePair && selected?.isLivePhoto == true && preview.member == nil && source is LibraryLivePhotoProviding
    }

    @objc func playLivePhoto(_ sender: Any?) {
        guard editor == nil, hasAccess(), livePhotoAvailable, matchesSelection(sender) else { return }
        if liveStatus != nil { stopLivePhoto() } else { requestLivePhoto(network: false) }
        focusCanvas()
    }

    private func requestLivePhoto(network: Bool) {
        guard editor == nil, hasAccess(), livePhotoAvailable, let item = selected else { return }
        pagingCadence.reset()
        endPageFade()
        stopLivePhoto()
        livePlayback.request(item, canvas: canvas, network: network, isCurrent: { [weak self] in
            guard let self else { return false }
            return self.selected == item && self.hasAccess() && self.livePhotoAvailable
        }, present: { [weak self] photo in
            guard let self else { return }
            if self.source.isCurrent(item) { self.presentLivePhoto(photo) }
            else { self.stopLivePhoto() }
        }, didChange: { [weak self] in self?.renderNotice() })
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
        livePlayback.setPlaying(player)
        clipboard.reset()
        refreshInspection()
        player.play(photo) { [weak self, weak player] in
            guard let self, let player, self.liveView === player else { return }
            self.stopLivePhoto()
        }
    }

    private func stopLivePhoto() {
        let wasPlaying = liveView != nil
        guard livePlayback.stop() else { return }
        if wasPlaying {
            if canUseCanvasPhoto { clipboard.scheduleAnalysis() }
            refreshInspection()
        }
        renderNotice()
    }
    func hasPair(for item: LibraryImageItem) -> Bool { selected == item && preview.pair != nil }

    private var canShowDetails: Bool { displayedAsset != nil && preview.member == nil && (selected?.isVideo == false || mediaScopeReady) }
    var canUseCanvasPhoto: Bool { displayedAsset?.isVideo == false && liveView == nil }
    var canUseSavedStill: Bool { displayedAsset.map(canUseSavedPhoto) == true }

    private var canEditSavedStill: Bool {
        guard canUseSavedStill, let selected, !selected.isLivePhoto, !isPeeking, view.window?.attachedSheet == nil,
              !membershipCommands.isBusy, deletionOperation == nil, !exportBusy, batch == nil, !shareBusy, !originals.isBusy else { return false }
        return source.canPerform(.content, on: [selected]) || source.canCreateStill
    }

    private var canEditBrowseGeometry: Bool {
        comparison == nil && reviewView == nil && canEditSavedStill
    }
    /// Both the menu and the browse bar read these, so a control is never enabled while its action would refuse.
    private var canToggleInfo: Bool { !isPeeking && canShowDetails }
    private var browseToolsAvailable: Bool { libraryToolsAvailable && !isPeeking }

    func canUseSavedPhoto(_ item: LibraryImageItem) -> Bool {
        !item.isVideo && (item != displayedAsset || preview.member == nil)
    }

    func savedPhotoTarget(_ sender: Any?) -> LibraryImageItem? {
        commandAsset(sender).flatMap { canUseSavedPhoto($0) ? $0 : nil }
    }

    func photoTarget(_ sender: Any?) -> LibraryImageItem? {
        commandAsset(sender).flatMap { $0.isVideo ? nil : $0 }
    }
    private var canChangePair: Bool {
        mediaScopeReady && displayedAsset?.isVideo == false && comparison == nil && !isPeeking && !slideshow.active &&
            !exportBusy && batch == nil && !shareBusy && !originals.isBusy
    }
    private var canZoom: Bool { zoomTarget != nil }

    private var membershipWindow: NSWindow? {
        guard libraryToolsAvailable, membershipSnapshotReady, !scopeLoadPending, !validatingSelection,
              deletionOperation == nil, !membershipCommands.isBusy,
              membershipCommands.provider != nil, source.canEditAlbumMembership, let window = view.window,
              window === NSApp.keyWindow, window.attachedSheet == nil else { return nil }
        return window
    }

    private var albumForRemoval: LibraryAlbum? {
        membershipAlbums.first { $0.id == albumID && $0.membership.contains(.remove) }
    }

    private func canChangeMembership(_ action: Selector?, sender: Any?) -> Bool {
        guard membershipWindow != nil else { return false }
        if let origin = (sender as? NSMenuItem)?.representedObject {
            guard origin is LibraryBatchScope, validCommandScope(sender) else { return false }
        }
        switch action {
        case #selector(reverseAlbumMembership(_:)):
            guard let reversal = membershipCommands.reversal else { return false }
            let intent = reversal.intent
            return membershipAlbums.contains { $0.id == intent.target.id && $0.membership.contains(intent.action.capability) }
        case #selector(addPhotosToAlbum(_:)):
            return selectionAvailable && !selection.members.isEmpty && membershipAlbums.contains { $0.id != albumID && $0.membership.contains(.add) }
        case #selector(removePhotosFromAlbum(_:)):
            return selectionAvailable && !selection.members.isEmpty && albumForRemoval != nil
        default: return false
        }
    }

    private func selectedVersions() -> [LibraryImageItem] {
        guard let assets else { return [] }
        let positions = selection.members.keys.sorted()
        let items = positions.map(assets.item(at:))
        return zip(positions, items).allSatisfy { selection.members[$0.0] == $0.1.id } ? items : []
    }

    @objc func addPhotosToAlbum(_ sender: Any?) {
        guard hasAccess(), canChangeMembership(#selector(addPhotosToAlbum(_:)), sender: sender), let window = membershipWindow else { return }
        let destinations = membershipAlbums.filter { $0.id != albumID && $0.membership.contains(.add) }
        membershipCommands.chooseTarget(from: destinations, sourceAlbumID: albumID, selection: selectedVersions(), in: window)
    }

    @objc func removePhotosFromAlbum(_ sender: Any?) {
        guard hasAccess(), canChangeMembership(#selector(removePhotosFromAlbum(_:)), sender: sender),
              let window = membershipWindow, let target = albumForRemoval else { return }
        let items = selectedVersions()
        guard !items.isEmpty else { return }
        membershipCommands.start(LibraryMembershipIntent(action: .remove, target: target, sourceAlbumID: target.id,
                                                         selection: items), in: window)
    }

    @objc func reverseAlbumMembership(_ sender: Any?) {
        guard hasAccess(), canChangeMembership(#selector(reverseAlbumMembership(_:)), sender: sender),
              let window = membershipWindow, let reversal = membershipCommands.reversal else { return }
        membershipCommands.start(reversal.intent, reversing: reversal, in: window)
    }

    func appendMembershipCommands(to menu: NSMenu, target: LibraryMenuTarget?) {
        guard membershipCommands.provider != nil, let scope = batchScope(target: target) else { return }
        menu.addItem(.separator())
        for (title, action) in [(LibraryMembershipText.title(for: .add), #selector(addPhotosToAlbum(_:))),
                                (LibraryMembershipText.title(for: .remove), #selector(removePhotosFromAlbum(_:))),
                                (LibraryMembershipText.reverse, #selector(reverseAlbumMembership(_:)))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = scope
        }
    }

    var libraryToolsAvailable: Bool {
        !stopped && editor == nil && liveEditor == nil && source.permission == .allowed
    }

    @objc func toggleLUTPanel(_ sender: Any?) {
        if let editor { editor.toggleFilters(); return }
        guard editor == nil, hasAccess(), let parent = view.window, parent.attachedSheet == nil else { return }
        if viewerLUT.closeIfVisible() { return }
        guard canUseSavedStill, matchesSelection(sender) else { return }
        viewerLUT.show(in: parent, sender: sender) { panel in
            panel.canApplyToPhoto = canEditSavedStill
            panel.onApplyToPhoto = { [weak self] in self?.openDraft(intent: .edit) }
            panel.onChange = { [weak self] selection in
                guard let self, self.hasAccess() else { return }
                self.viewerLUT.selection = selection
                self.refreshLUTPreview()
            }
            panel.onSelectionFailure = { [weak self] in self?.clearLUTPreview() }
        }
    }

    private func refreshLUTPreview() {
        if viewerLUT.inheritedLUT == nil { clearLUTPreviewFailure() }
        guard !suspendsOverlays, let original = canvas.unfilteredDisplayImage, let selection = viewerLUT.selection,
              viewerLUT.panel?.exportBlockReason == nil, canUseSavedStill, let item = selected else {
            clearLUTPreview()
            return
        }
        viewerLUT.preview.request(image: original, selection: selection) { [weak self] result in
            guard let self, self.hasAccess(), self.canUseSavedStill, self.selected == item,
                  self.canvas.unfilteredDisplayImage === original else { return }
            switch result {
            case .success(let image):
                self.clearLUTPreviewFailure()
                self.canvas.setLUTPreview(image, for: original, intensity: selection.intensity)
            case .failure:
                self.canvas.setLUTPreview(nil, for: original)
                let reason = L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") + " · " + selection.asset.name
                self.lutPreviewFailure = (item.id, reason)
                if self.photoExport == nil { self.showExportMessage(reason) }
            }
        }
    }

    private func clearLUTPreview() {
        viewerLUT.preview.cancel()
        if viewerLUT.inheritedLUT == nil { clearLUTPreviewFailure() }
        if let original = canvas.unfilteredDisplayImage { canvas.setLUTPreview(nil, for: original) }
    }

    private func clearLUTPreviewFailure() {
        guard let reason = lutPreviewFailure?.reason else { return }
        lutPreviewFailure = nil
        if exportMessage == reason { showExportMessage(nil) }
    }

    func isOverSlideControls(_ point: CGPoint) -> Bool {
        [browseBar, strip].contains { !$0.isHidden && $0.bounds.contains($0.convert(point, from: view)) }
    }

    private var canTrackBrowseControls: Bool {
        !gallery.active && browseToolsAvailable && !suspendsOverlays && !slideshow.active
    }

    private var canUsePagingControls: Bool {
        canTrackBrowseControls && displayedAsset != nil && mediaScopeReady && comparison == nil &&
            reviewView == nil && liveStatus == nil && video.status == nil && view.window?.attachedSheet == nil
    }

    private var browseZones: Set<ViewerControlVisibility.Zone> {
        guard canTrackBrowseControls else { return [] }
        return canUsePagingControls ? [.top, .bottom, .left, .right] : [.top, .bottom]
    }

    private var showsSearchChrome: Bool { canTrackBrowseControls && searchIsMounted }
    private var allowsPhotoActions: Bool {
        ViewerViewController.showToolbar && displayedAsset?.isVideo == false &&
            comparison == nil && reviewView == nil && liveStatus == nil && liveView == nil
    }
    private var allowsLiveBadge: Bool {
        liveStatus == nil && liveView == nil && comparison == nil && reviewView == nil && livePhotoAvailable
    }
    private var allowsVideoTransport: Bool {
        canTrackBrowseControls && mediaScopeReady && displayedAsset?.isVideo == true && video.isSupported
    }

    private func browseHoverTargets(_ zone: ViewerControlVisibility.Zone) -> [NSView] {
        switch zone {
        case .top:
            var targets: [NSView] = [albums, positionHUD, filenameHUD].filter { !$0.isHidden }
            if ViewerViewController.showToolbar || showsSearchChrome { targets.append(tools) }
            if allowsLiveBadge { targets.append(liveButton) }
            return targets
        case .bottom:
            if allowsVideoTransport { return [video.bar] }
            return allowsPhotoActions ? [browseBar] : []
        case .left: return [pagingControls.previous.container]
        case .right: return [pagingControls.next.container]
        }
    }

    func moveBrowsePointer(to point: CGPoint, buttons: Int = NSEvent.pressedMouseButtons) {
        guard canTrackBrowseControls else { updateBrowseBar(); return }
        controlVisibility.pointerMoved(to: browser.convert(point, from: view), in: canvas.frame, buttons: buttons)
    }

    func exitBrowsePointer() { controlVisibility.pointerExited() }

    @objc private func refreshShortcutTips() {
        pagingControls?.refreshShortcutTips()
        browseBar.updateExportControl(exportCommands(nil))
        for button in browseBar.browseButtons {
            guard let title = button.accessibilityLabel() else { continue }
            let action: ShortcutAction
            switch button.action {
            case #selector(zoomIn(_:)): action = .zoomIn
            case #selector(zoomOut(_:)): action = .zoomOut
            case #selector(zoomActual(_:)): action = .actualSize
            case #selector(browseRotateLeft): action = .rotateCCW
            case #selector(browseRotateRight): action = .rotateCW
            case #selector(browseCrop): action = .straighten
            case #selector(toggleFilmstrip(_:)): action = .filmstrip
            case #selector(toggleThumbnailGallery(_:)): action = .thumbnailGallery
            case #selector(zoomFit(_:)):
                button.toolTip = L10n.t("tip.fit", "适应窗口（0 / 双击）")
                continue
            case #selector(toggleSlideshow(_:)):
                button.toolTip = slideshowTooltip(title)
                continue
            default: continue
            }
            button.toolTip = Shortcuts.tooltip(title: title, for: action)
        }
    }

    private func slideshowTooltip(_ title: String) -> String {
        let hint = Shortcuts.tooltip(title: title, for: .slideshow)
        return slideshow.active ? hint + " · " + L10n.t("guide.pauseKeys", "放映中按空格键或回车键暂停或继续。") : hint
    }

    private func syncBrowseVisibility(animated: Bool = false) {
        let top = controlVisibility.shownZones.contains(.top)
        let bottom = controlVisibility.shownZones.contains(.bottom)
        let empty = selected == nil
        let showTitle = canTrackBrowseControls
        let metadata = showTitle && (empty || top || !nameSortProgress.isHidden)
        let showTools = showTitle && ((top && ViewerViewController.showToolbar) || showsSearchChrome)
        let photoActions = allowsPhotoActions && (slideshow.active ? slideControlsVisible : canTrackBrowseControls && bottom)
        let transport = allowsVideoTransport && (bottom || video.bar.showsStatusAction)
        let canPage = canUsePagingControls
        titleBar.isHidden = !showTitle
        let overlays: [(NSView, Bool)] = [
            (titleMetadata, metadata), (tools, showTools), (liveButton, showTitle && top && allowsLiveBadge),
            (browseBar, photoActions), (video.bar, transport),
            (pagingControls.previous.container, canPage && controlVisibility.shownZones.contains(.left)),
            (pagingControls.next.container, canPage && controlVisibility.shownZones.contains(.right)),
        ]
        if animated {
            let showing = overlays.filter { $0.1 && ($0.0.isHidden || $0.0.alphaValue < 1) }.map(\.0)
            let hiding = overlays.filter { !$0.1 && !$0.0.isHidden && $0.0.alphaValue > 0 }.map(\.0)
            if !showing.isEmpty { ViewerControlVisibility.animate(showing, visible: true) }
            if !hiding.isEmpty {
                ViewerControlVisibility.animate(hiding, visible: false, completion: { [weak self] in
                    self?.syncBrowseClearance()
                })
            }
        } else {
            for (view, visible) in overlays {
                view.alphaValue = visible ? 1 : 0
                view.isHidden = !visible
            }
        }
        syncBrowseClearance()
        updateRatingBadge()
    }

    private func syncBrowseClearance() {
        pagingHintBelowLive.isActive = !liveButton.isHidden
        ratingAboveBar.isActive = !browseBar.isHidden
        updateHistogramVisibility()
        updateDetailsClearance()
    }

    func updateBrowseBar() {
        guard let pagingControls else { return }
        if canTrackBrowseControls { controlVisibility.setZones(controlVisibility.shownZones) }
        else { controlVisibility.reset() }
        syncBrowseVisibility()
        let enabled = canUsePagingControls
        if !enabled { clearPagingHint() }
        pagingControls.previous.button.isEnabled = enabled
        pagingControls.next.button.isEnabled = enabled
        browseBar.updateExportControl(exportCommands(nil))
        guard allowsPhotoActions else { return }
        // The visible photo bar excludes comparison and review. Its four edit actions share one PhotoKit lookup.
        let editable = canEditBrowseGeometry
        viewerLUT.panel?.canApplyToPhoto = editable
        for button in browseBar.browseButtons {
            switch button.action {
            case #selector(beginEdit): button.isEnabled = editable || liveTarget(nil) != nil
            case #selector(browseRotateLeft), #selector(browseRotateRight), #selector(browseCrop):
                button.isEnabled = editable
            case #selector(browseDelete): button.isEnabled = canDeleteFromPhotosLibrary(nil)
            case #selector(exportAs(_:)): continue
            case #selector(toggleSlideshow(_:)):
                button.isEnabled = slideshow.active || canStartSlideshow
                let title = ViewerActionBar.updateSlideshowControl(button, active: slideshow.active)
                button.toolTip = slideshowTooltip(title)
            case #selector(toggleFilmstrip(_:)):
                button.state = stripVisible ? .on : .off
                button.isEnabled = browseToolsAvailable
            case #selector(toggleThumbnailGallery(_:)): button.isEnabled = canEnterGallery
            default: button.isEnabled = canZoom
            }
        }
    }

    func updateToolButtons() {
        let available = libraryToolsAvailable
        video.setPosterDuration(mediaScopeReady ? displayedAsset?.videoDuration : nil)
        updateBrowseBar()
        tools.sort.isEnabled = available
        tools.pickFilter.isEnabled = available
        tools.pickFilter.state = filterSelection.filter.isActive ? .on : .off
        tools.search.isEnabled = browseToolsAvailable
        let sortDescription = [L10n.t("menu.sort", "排序方式"), sortTitle(sort.key),
                               sort.reversed ? reverseTitle : nil].compactMap { $0 }.joined(separator: " · ")
        tools.sort.toolTip = sortDescription
        tools.sort.setAccessibilityLabel(sortDescription)
        tools.info.isEnabled = canToggleInfo
        tools.corner.showInfo(showsInfo)
        tools.share.isEnabled = canStartBatch(nil)
        tools.pin.isEnabled = available && view.window != nil
        tools.corner.showPinned(view.window?.level == .floating)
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
        guard !isEditingLibraryPhoto, hasAccess(), let key = sortKey(tag: sender.tag) else { return }
        hasExplicitSort = true
        pendingSort = nil
        guard key != sort.key else { return }
        sort.key = key
        updateToolButtons()
        reload()
    }

    @objc func toggleSortReversed(_ sender: Any?) {
        guard !isEditingLibraryPhoto, hasAccess() else { return }
        hasExplicitSort = true
        pendingSort = nil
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

    @objc func toggleInfoLevel(_ sender: Any?) {
        guard canToggleInfo, selected?.isVideo == false else { return }
        let panel = detailsPanel ?? makeDetailsPanel()
        panel.setLevel(panel.level == .all ? .common : .all)
        if !showsInfo { toggleInfoPanel(nil) }
    }

    @objc func toggleInfoPanel(_ sender: Any?) {
        guard editor == nil, !isPeeking, hasAccess(), canShowDetails, let selected else { return }
        showsInfo.toggle()
        clearDetails()
        if showsInfo && !validatingSelection { fetchDetails(selected) }
        updateToolButtons()
    }

    private func clearDetails() {
        detailsRequest.invalidate()
        if let panel = detailsPanel {
            setDetailsVisible(false, panel: panel)
            panel.clear(isVideo: false)
            panel.emptyMessage = nil
        }
    }

    func updateDetailsPresentation() {
        guard let panel = detailsPanel else { return }
        setDetailsVisible(showsInfo && canShowDetails && !suspendsOverlays && !isPeeking && !slideshow.active, panel: panel)
    }

    private func setDetailsVisible(_ visible: Bool, panel: InfoPanelView) {
        panel.isHidden = !visible
        updateDetailsLayout()
    }

    @objc private func updateDetailsLayout() {
        guard let panel = detailsPanel else { return }
        // The floating search row spans the window. Keep its noninteractive area above the canvas for gestures.
        detailsLayout.update(panel, width: view.bounds.width, obstructed: tools.corner.isFloatingSearchVisible,
                             trailing: canvasTrailing)
        dockedDetailsTop?.constant = searchIsMounted && !titleBar.isHidden ? Self.titleBarHeight + 8 : 0
        let besidePanel = !panel.isHidden && !detailsLayout.isDocked
        if besidePanel && centeredNotice.isActive {
            centeredNotice.isActive = false
            NSLayoutConstraint.activate(noticeBesideDetails + feedbackBesideDetails)
        } else if !besidePanel && !centeredNotice.isActive {
            NSLayoutConstraint.deactivate(noticeBesideDetails + feedbackBesideDetails)
            centeredNotice.isActive = true
        }
        updateDetailsClearance()
    }

    private func updateDetailsClearance() {
        guard let panel = detailsPanel else { return }
        let canvasWidth = view.bounds.width - InfoPanelView.width
        // A docked panel normally reaches the filmstrip. Leave room vertically when a bar crosses its edge.
        detailsAboveBar?.isActive = !panel.isHidden && !browseBar.isHidden
            && (!panel.docked || canvasWidth < browseBar.fittingSize.width + 2 * Self.playbackBarInset)
        detailsAboveVideoBar?.isActive = !panel.isHidden && !video.bar.isHidden
            && (!panel.docked || canvasWidth < video.bar.fittingSize.width + 2 * Self.playbackBarInset)
    }

    private func makeDetailsPanel() -> InfoPanelView {
        let panel = InfoPanelView(frame: .zero)
        panel.identifier = NSUserInterfaceItemIdentifier("photoLibrary.details")
        panel.onReleaseFocus = { [weak self] in self?.focusCanvas() }
        browser.addSubview(panel, positioned: .below, relativeTo: titleBar)
        detailsAboveBar = panel.bottomAnchor.constraint(lessThanOrEqualTo: browseBar.topAnchor, constant: -6)
        detailsAboveVideoBar = panel.bottomAnchor.constraint(lessThanOrEqualTo: video.bar.topAnchor, constant: -8)
        detailsLayout.floating = [
            panel.topAnchor.constraint(equalTo: overlayArea.topAnchor, constant: 8),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: canvas.bottomAnchor, constant: -8),
        ]
        let dockedTop = panel.topAnchor.constraint(equalTo: view.topAnchor)
        let dockedBottom = panel.bottomAnchor.constraint(equalTo: strip.topAnchor)
        dockedBottom.priority = .defaultHigh
        dockedDetailsTop = dockedTop
        detailsLayout.docked = [dockedTop, dockedBottom,
                                    panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                    panel.bottomAnchor.constraint(lessThanOrEqualTo: strip.topAnchor)]
        NSLayoutConstraint.activate(detailsLayout.floating)
        let visibleCanvas = NSLayoutGuide()
        browser.addLayoutGuide(visibleCanvas)
        noticeBesideDetails = [notice.centerXAnchor.constraint(equalTo: visibleCanvas.centerXAnchor),
                               notice.widthAnchor.constraint(lessThanOrEqualTo: visibleCanvas.widthAnchor)]
        // Only reserve space for the floating panel while it is visible. Space preview can be narrower than Info.
        feedbackBesideDetails = [
            visibleCanvas.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            visibleCanvas.trailingAnchor.constraint(equalTo: panel.leadingAnchor, constant: -8),
            visibleCanvas.topAnchor.constraint(equalTo: canvas.topAnchor),
            visibleCanvas.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            pagingHint.trailingAnchor.constraint(lessThanOrEqualTo: visibleCanvas.trailingAnchor),
            ratingBadge.trailingAnchor.constraint(lessThanOrEqualTo: visibleCanvas.trailingAnchor),
            lutPreviewHUD.centerXAnchor.constraint(equalTo: visibleCanvas.centerXAnchor),
            lutPreviewHUD.leadingAnchor.constraint(greaterThanOrEqualTo: visibleCanvas.leadingAnchor),
            lutPreviewHUD.trailingAnchor.constraint(lessThanOrEqualTo: visibleCanvas.trailingAnchor),
        ]
        detailsPanel = panel
        return panel
    }

    private func fetchDetails(_ item: LibraryImageItem) {
        guard canShowDetails, !suspendsOverlays, displayedAsset == item, hasAccess() else { return }
        let request = detailsRequest.begin()
        let panel = detailsPanel ?? makeDetailsPanel()
        panel.emptyMessage = L10n.t("photoLibrary.loading", "正在载入…")
        updateDetailsPresentation()
        let cancel = details.details(item: item) { [weak self, weak panel] details in
            guard let self, self.detailsRequest.finish(request), let panel, self.showsInfo, self.canShowDetails,
                  self.displayedAsset == item, self.hasAccess() else { return }
            guard let details, self.source.isCurrent(item) else {
                panel.emptyMessage = item.isVideo ? L10n.t("photoLibrary.detailsFailure", "无法载入信息。")
                    : L10n.t("photoLibrary.failure", "无法载入此照片。")
                return
            }
            panel.showLibraryInfo(Self.photoInfo(for: details, duration: item.videoDuration, isVideo: item.isVideo),
                                  isVideo: item.isVideo, summary: self.picksSummary(for: item), item: item) { [weak self] in
                guard let self else { return false }
                return self.displayedAsset == item && self.source.isCurrent(item)
            }
        }
        detailsRequest.onCancel(cancel, for: request)
    }

    private func canStartOriginals(_ sender: Any?) -> Bool {
        !originals.isBusy && !exportBusy && batch == nil && !shareBusy && photoTarget(sender) != nil
    }

    @objc func exportOriginalResources(_ sender: Any?) {
        guard canStartOriginals(sender), let item = photoTarget(sender), let window = view.window else { return }
        originals.onError = { [weak self] message in self?.flashMessage(message) }
        originals.choose(item: item, in: window) { [weak self] in
            guard let self, self.libraryToolsAvailable else { return false }
            if self.validatingSelection { return nil }
            return self.source.isCurrent(item)
        }
    }

    private static func photoInfo(for details: LibraryPhotoDetails, duration: TimeInterval?, isVideo: Bool) -> PhotoInfo {
        var info = PhotoInfo()
        info.title = details.title
        if details.title != nil { info.titleLabel = L10n.t("exif.fileTitle", "文件标题") }
        info.caption = details.caption
        if details.caption != nil {
            info.captionLabel = details.captionIsFromPhotos
                ? L10n.t("exif.photosCaption", "Photos 说明")
                : L10n.t("exif.fileCaption", "文件说明")
        }
        info.captionIsBoilerplate = details.captionIsBoilerplate
        info.isFlat = isVideo
        info.common = LibraryDetailsText.rows(for: details).map { ExifEntry(label: $0.label, value: $0.value) }
        if let duration, duration > 0 {
            info.common.append(ExifEntry(label: L10n.t("video.duration", "时长"), value: Video.timeText(duration)))
        }
        if let location = details.location {
            let lat = location.latitude, lon = location.longitude
            let value = String(format: "%.4f° %@, %.4f° %@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W")
            info.common.append(ExifEntry(label: L10n.t("exif.location", "拍摄地点"), value: value,
                                         link: ChinaCoordinate.mapsURL(latitude: lat, longitude: lon), coordinate: (lat, lon)))
        }
        if !isVideo {
            info.sections = [InfoSection(title: L10n.t("ui.exifTitle", "照片信息"), rows: info.common)]
            let extra = [L10n.t("sort.added", "添加时间"), L10n.t("sort.modified", "修改时间"), L10n.t("exif.keywords", "关键词")]
            info.common.removeAll { extra.contains($0.label) }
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

    private func canShareLive(_ sender: Any?) -> Bool {
        selection.members.count == 1 && livePhotoAvailable && canStartBatch(sender) && view.window?.attachedSheet == nil
    }

    @objc func shareLivePhoto(_ sender: Any?) {
        guard canShareLive(sender), let item = displayedAsset, let provider = source as? LibraryLivePhotoProviding else { return }
        let album = albumID
        stopLivePhoto()
        shareBusy = true
        shareGeneration += 1
        let generation = shareGeneration
        updateToolButtons()
        let session = LiveShare(anchor: shareAnchor, current: { [weak self] in
            guard let self, self.shareGeneration == generation, self.hasAccess(), self.albumID == album,
                  self.selection.members.count == 1, self.displayedAsset == item, self.preview.member == nil,
                  self.source.isCurrent(item) else { return false }
            return (try? self.details.validateCurrent(item, albumID: album)) != nil
        }, finish: { [weak self] in
            if self?.shareGeneration == generation { self?.finishShare() }
        })
        cancelShare = session.cancel
        session.start(item: item, provider: provider, source: source)
    }

    @objc func shareCurrent(_ sender: Any?) {
        guard canStartBatch(sender), let item = displayedAsset, view.window != nil else { return }
        if beginBatch(.share, sender: sender) { return }
        let albumID = self.albumID
        shareBusy = true
        updateToolButtons()
        shareGeneration += 1
        let generation = shareGeneration
        let cancel = PreparedLibraryFile.request(item, from: details) { [weak self] result in
            guard let self, self.shareGeneration == generation, self.selected == item,
                  self.editor == nil, self.hasAccess(), self.view.window != nil else { return }
            self.cancelShare = nil
            self.shareGeneration += 1
            let presentation = self.shareGeneration
            switch result {
            case let .success(file):
                guard self.displayedAsset == item, self.albumID == albumID,
                      (try? self.details.validateCurrent(item, albumID: albumID)) != nil else {
                    self.finishShare()
                    return
                }
                let dismiss = self.presentShare(LibraryShareFiles(urls: [file.url], owner: file), self.shareAnchor) { [weak self] in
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
}

extension SystemPhotoLibraryViewController {
    private func refreshCommandMenu() {
        scopeGeneration += 1
        selectionContainsOnlyPhotos = nil
        if let selected { canvas.menu = contextMenu(for: selected) }
    }

    func exportCommands(_ sender: Any?) -> ViewerExportCommands {
        if let editor {
            let isCurrentDraft = (sender as? NSMenuItem)?.representedObject == nil && editCommandsAvailable
            return ViewerExportCommands(selection: .draft, isReady: isCurrentDraft && editor.acceptsExport)
        }
        let ready = view.window?.attachedSheet == nil && canStartBatch(sender)
        return ViewerExportCommands(selection: .photos(selection.members.count), isReady: ready)
    }

    func batchScope(target: LibraryMenuTarget? = nil) -> LibraryBatchScope? {
        guard let assets, !selection.members.isEmpty else { return nil }
        return LibraryBatchScope(viewer: self, assets: assets, members: selection.members, generation: scopeGeneration, albumID: albumID, target: target,
                                 title: albums.titleOfSelectedItem ?? L10n.t("photoLibrary.allPhotos", "所有照片"))
    }

    private func canStartBatch(_ sender: Any?, names: Bool = false) -> Bool {
        guard displayedAsset != nil, batch == nil, !exportBusy, !shareBusy, !originals.isBusy,
              acceptsContext(sender), validCommandScope(sender) else { return false }
        return names || (canUseSavedStill && selectionCanUseSavedPhotos)
    }

    var selectionCanUseSavedPhotos: Bool {
        if let result = selectionContainsOnlyPhotos { return result }
        if selection.members.count == 1, selection.members[index] == selected?.id { return canUseSavedStill }
        guard let assets else { return false }
        let result = selection.members.keys.allSatisfy { canUseSavedPhoto(assets.item(at: $0)) }
        selectionContainsOnlyPhotos = result
        return result
    }

    private func commandScope(_ sender: Any?) -> LibraryBatchScope? {
        let origin = (sender as? NSMenuItem)?.representedObject
        return (origin as? LibraryContextTarget)?.batchScope ?? (origin as? LibraryBatchScope)
    }

    private func validCommandScope(_ sender: Any?) -> Bool {
        guard let scope = commandScope(sender) else { return true }
        guard scope.viewer === self, scope.albumID == albumID else { return false }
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
        let names: Bool
        if case .names = action { names = true } else { names = false }
        guard canStartBatch(sender, names: names) else { return true }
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
                  let items = scope.items, names || items.allSatisfy(self.canUseSavedPhoto),
                  scope.generation == self.scopeGeneration || self.batchScope()?.items == items else {
                self.cancelBatch(); self.updateToolButtons(); self.show(self.status); return
            }
            self.batchRunning = true
            let copyToken: Int?
            if case .names = choice { copyToken = self.clipboard.trackBatch(operation) } else { copyToken = nil }
            if case .export = choice { SystemPhotoLibraryEditing.writes.enter() }
            Task { @MainActor [self] in
                defer { if case .export = choice { SystemPhotoLibraryEditing.writes.leave() } }
                guard self.batch === operation else { return }
                self.batchMessage = L10n.t("photoLibrary.batch.validating", "正在验证照片…")
                self.show(self.status)
                guard await self.validateBatchItems(items, operation: operation), self.batch === operation,
                      !operation.flag.isSet, self.hasAccess(), self.selectionAvailable,
                      self.albumID == currentAlbum else {
                    if let copyToken { _ = self.clipboard.finishBatch(copyToken) }
                    guard self.batch === operation else { return }
                    self.cancelBatch()
                    self.updateToolButtons()
                    self.show(self.status)
                    return
                }
                let result = await operation.run(choice, items: items, albumID: currentAlbum, provider: self.details) { index in
                    guard self.batch === operation else { return }
                    self.batchMessage = L10n.f("msg.batchProgress", "正在处理… %1$d / %2$d", index, items.count)
                    self.message.stringValue = self.batchMessage ?? ""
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
                    let shareFiles = LibraryShareFiles(urls: result.files.map(\.1), owner: files)
                    let dismiss = self.presentShare(shareFiles, self.shareAnchor) { [weak self] in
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

    private func validateBatchItems(_ items: [LibraryImageItem], operation: LibrarySelectionBatch) async -> Bool {
        for item in items {
            guard batch === operation, !operation.flag.isSet, !Task.isCancelled, hasAccess(),
                  await operation.validate(item, source: source) else { return false }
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
        if let reason = viewerLUT.panel?.exportBlockReason { throw LUTUnavailable(reason: reason) }
        if let failure = lutPreviewFailure, failure.itemID == selected?.id { throw LUTUnavailable(reason: failure.reason) }
        return viewerLUT.inheritedLUT
    }

    func beginExport(_ mode: SinglePhotoExportPanel.Mode, sender: Any?) {
        guard exportCommands(sender).isEnabled(mode) else { return }
        if let editor {
            editor.exportDraftCopy()
            return
        }
        guard let item = displayedAsset, let window = view.window else { return }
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
        guard !exportBusy, batch == nil, !shareBusy, !originals.isBusy, let item = savedPhotoTarget(sender), let window = view.window,
              window.attachedSheet == nil else { return }
        ViewerViewController.pickApplication(in: window) { [weak self] app in
            guard let self, self.savedPhotoTarget(sender) == item else { return }
            if remember { ViewerViewController.storedEditorAppURL = app }
            self.beginHandoff(.open(app), sender: sender)
        }
    }

    private func isInCurrentScope(_ item: LibraryImageItem, albumID: String?) -> Bool {
        guard selectionAvailable, self.albumID == albumID, let assets, let index = assets.index(of: item.id) else { return false }
        return assets.item(at: index) == item && source.isCurrent(item)
    }

    func beginHandoff(_ action: LibraryHandoffEndpoints.Action, sender: Any? = nil) {
        guard !exportBusy, batch == nil, !shareBusy, !originals.isBusy, let item = savedPhotoTarget(sender), let window = view.window,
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

// MARK: - Picks, local ratings, color labels and filters (issue #39)

extension SystemPhotoLibraryViewController {
    private func hasPropertyCommandSelection(_ sender: Any?) -> Bool {
        guard selectionAvailable, !scopeLoadPending, let window = view.window, window === NSApp.keyWindow,
              window.attachedSheet == nil, !selection.members.isEmpty else { return false }
        return validCommandScope(sender)
    }

    private func propertyCommandItems(_ sender: Any?) -> [LibraryImageItem]? {
        guard hasPropertyCommandSelection(sender) else { return nil }
        let items = selectedVersions()
        return items.isEmpty ? nil : items
    }

    private func writableProperties(_ sender: Any?) -> [LibraryImageItem]? {
        guard let items = propertyCommandItems(sender), source.canPerform(.properties, on: items) else { return nil }
        return items
    }

    func ratingUnavailableReason(for item: NSMenuItem) -> String? {
        if !source.supportsNativeRatings {
            return L10n.t("lib.rating.requiresSupport", "需要 macOS 27+ 的 Photos 评分支持")
        }
        if let items = propertyCommandItems(item), !source.canPerform(.properties, on: items) {
            return L10n.t("lib.rating.readOnlySelection", "所选照片在系统图库中为只读")
        }
        return nil
    }

    private var menuTargetItem: LibraryImageItem? {
        if let target = filmstripMenuTarget { return target.item }
        return selected
    }

    func effectiveRating(for item: LibraryImageItem?) -> Int? {
        guard let item else { return nil }
        // A preserved local rating keeps ownership until the user rewrites it,
        // so ratings set before native ratings existed survive an upgrade.
        return LibraryRatingResolver.effective(local: picksStore.localRating(of: item.id),
                                               native: item.nativeRating)
    }

    private func ratingValue(tag: Int) -> Int? { (0...5).contains(tag) ? tag : nil }

    private func filterMatchesTag(_ tag: Int) -> Bool {
        filterSelection.matches(tag: tag)
    }

    // MARK: Menus

    /// The shared context menu plus the culling sections; the canvas and the filmstrip use it.
    func picksMenu(for item: LibraryImageItem, target: LibraryMenuTarget? = nil) -> NSMenu {
        contextMenu(for: item, target: target)
    }

    /// Adds native Photos properties and read-only filters to a snapshot-bound menu.
    func addPicksCommands(to menu: NSMenu, target: LibraryMenuTarget?) {
        guard let scope = batchScope(target: target) else { return }
        menu.delegate = self
        func bind(_ command: NSMenuItem) {
            command.target = self
            command.representedObject = scope
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }

        let ratings = NSMenu(title: LibraryPickMenu.ratingTitle)
        for stars in (0...5).reversed() {
            let entry = NSMenuItem(title: stars == 0 ? L10n.t("rating.none", "未评分") : Rating.stars(stars),
                                   action: #selector(setLibraryRatingMenu(_:)), keyEquivalent: "")
            entry.tag = stars
            bind(entry)
            ratings.addItem(entry)
        }
        let ratingEntry = menu.addItem(withTitle: ratings.title, action: nil, keyEquivalent: "")
        ratingEntry.identifier = LibraryPickMenu.ratingIdentifier
        ratingEntry.representedObject = scope
        ratingEntry.submenu = ratings

        let favorite = NSMenuItem(title: L10n.t("menu.favorite", "Photos 收藏"),
                                  action: #selector(toggleFavoriteMenu(_:)), keyEquivalent: "")
        bind(favorite)
        menu.addItem(favorite)

        let filters = NSMenu(title: L10n.t("menu.pickFilter", "筛选"))
        let all = NSMenuItem(title: L10n.t("lib.filter.all", "全部照片"),
                             action: #selector(setPickFilter(_:)), keyEquivalent: "")
        all.tag = LibraryPickFilterTag.all
        bind(all)
        filters.addItem(all)
        filters.addItem(.separator())
        for stars in 1...5 {
            let entry = NSMenuItem(title: L10n.f("lib.filter.rating", "星级 ≥ %d", stars),
                                   action: #selector(setPickFilter(_:)), keyEquivalent: "")
            entry.tag = LibraryPickFilterTag.rating(stars)
            bind(entry)
            filters.addItem(entry)
        }
        if browsingPicks.hasPicks {
            filters.addItem(.separator())
            let picked = NSMenuItem(title: L10n.t("lib.filter.picked", "只看已标记"),
                                    action: #selector(setPickFilter(_:)), keyEquivalent: "")
            picked.tag = LibraryPickFilterTag.picked
            bind(picked)
            filters.addItem(picked)
        }
        if browsingPicks.hasColors {
            filters.addItem(.separator())
            let colors = NSMenu(title: L10n.t("lib.filter.color", "按颜色标签筛选"))
            filters.addItem(withTitle: colors.title, action: nil, keyEquivalent: "").submenu = colors
            for color in TagColor.allCases {
                let entry = NSMenuItem(title: color.title, action: #selector(setPickFilter(_:)), keyEquivalent: "")
                entry.tag = LibraryPickFilterTag.color(color.index)
                entry.image = color.swatch
                bind(entry)
                colors.addItem(entry)
            }
        }
        menu.addItem(.separator())
        let filterEntry = menu.addItem(withTitle: L10n.t("menu.pickFilter", "筛选"), action: nil, keyEquivalent: "")
        filterEntry.submenu = filters
    }

    func buildPickFilterMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.t("menu.rating", "星级"))
        addPicksCommands(to: menu, target: nil)
        menu.update()
        return menu
    }

    @objc func showPickFilterMenu(_ sender: NSButton) {
        guard editor == nil, hasAccess() else { return }
        buildPickFilterMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
    }

    // MARK: Commands

    @objc func setLibraryRatingMenu(_ sender: NSMenuItem) { applyRating(sender.tag, sender: sender) }

    func setRatingSelection(_ stars: Int) { applyRating(stars) }

    private func applyRating(_ stars: Int, sender: Any? = nil) {
        guard source.supportsNativeRatings, ratingValue(tag: stars) != nil,
              let items = writableProperties(sender) else { return }
        source.setNativeRatings(stars, items: items) { [weak self, picksStore] ok in
            if ok {
                picksStore.setLocalRating(nil, ids: items.map(\.id))
                self?.refreshPickViews()
            } else {
                self?.reportWriteFailure(L10n.t("lib.rating.failed", "无法保存星级评分"))
            }
        }
    }

    /// The Photos favorite flag is the system's own data and is written only
    /// through PhotoKit; it never changes the local picks above.
    func toggleFavoriteSelection(_ sender: Any? = nil) {
        guard let items = writableProperties(sender), let item = menuTargetItem else { return }
        source.setFavorites(!item.isFavorite, items: items) { [weak self] ok in
            guard let self, !ok else { return }
            self.reportWriteFailure(L10n.t("lib.favorite.failed", "无法修改 Photos 收藏"))
        }
    }

    @objc func toggleFavoriteMenu(_ sender: Any?) {
        toggleFavoriteSelection(sender)
    }

    private func libraryFilterTag(_ sender: NSMenuItem) -> Int? {
        let source: LibraryPickFilterSelection.TagSource
        switch sender.action {
        case #selector(setRatingFilter(_:)): source = .legacyRating
        case #selector(setTagFilter(_:)): source = .legacyColor
        case #selector(toggleMarkedOnly(_:)): source = .legacyMarkedOnly
        default: source = .menu
        }
        return LibraryPickFilterSelection.tag(sender.tag, from: source)
    }

    @objc func setRatingFilter(_ sender: NSMenuItem) { setPickFilter(sender) }
    @objc func setTagFilter(_ sender: NSMenuItem) { setPickFilter(sender) }
    @objc func toggleMarkedOnly(_ sender: NSMenuItem) { setPickFilter(sender) }

    @objc func setPickFilter(_ sender: NSMenuItem) {
        guard libraryToolsAvailable, validCommandScope(sender), sender.menu == nil || acceptsLibraryMenu(sender),
              let tag = libraryFilterTag(sender), filterSelection.select(tag: tag) else { return }
        // The menu items are mutually exclusive: choosing one replaces the active criterion, choosing it again clears it.
        searchController.reset()
        refreshPickViews(reapplyFilter: true)
    }

    /// Re-applies local state: the active filter is recomputed from the base
    /// snapshot without refetching the library.
    private func refreshPickViews(reapplyFilter: Bool = false) {
        guard !stopped, isViewLoaded, !scopeLoadPending, !validatingSelection else { return }
        if let base = baseAssets, reapplyFilter || filterSelection.filter.isActive {
            searchController.reset()
            integrate(visible(from: base))
        } else {
            updateToolButtons()
        }
        if showsInfo, let item = displayedAsset { fetchDetails(item) }
    }

    private func refreshBrowsingPicks() {
        browsingPicks = picksStore.state()
        thumbnails.updatePicks(browsingPicks)
        comparison?.onLabelsChanged?()
        updateRatingBadge()
    }

    private func updateRatingBadge() {
        guard ViewerViewController.showRatingBadge, let item = displayedAsset, !item.isVideo, !suspendsOverlays,
              !isPeeking, !slideshow.active, comparison == nil, reviewView == nil, liveStatus == nil, liveView == nil else {
            ratingBadge.isHidden = true
            return
        }
        let stars = LibraryRatingResolver.effective(local: browsingPicks.rating(of: item.id), native: item.nativeRating)
        ratingBadge.showRating(stars ?? 0, visible: true)
    }

    /// Self-test visibility into the currently displayed (filtered) assets.
    var debugVisibleIDs: [String] {
        guard let assets else { return [] }
        return (0..<assets.count).map { assets.item(at: $0).id }
    }

    private func reportWriteFailure(_ message: String) {
        lastWriteFailure = message
        if let presentWriteFailure {
            presentWriteFailure(message)
        } else if let window = view.window {
            let alert = NSAlert()
            alert.messageText = message
            alert.beginSheetModal(for: window)
        }
    }

    /// Single seam for the culling shortcuts; returns true when the action belongs here.
    func applyShortcut(_ action: ShortcutAction) -> Bool {
        guard libraryToolsAvailable else { return false }
        switch action {
        case .rate0, .rate1, .rate2, .rate3, .rate4, .rate5:
            if let reason = ratingUnavailableReason(for: NSMenuItem()) { flashMessage(reason); return true }
            applyRating(action.stars ?? 0)
            return true
        case .mark, .tagRed, .tagYellow, .tagGreen, .tagBlue:
            flashMessage(LibraryPickMenu.folderOnly)
            return true
        case .markedOnly:
            guard browsingPicks.hasPicks || filterSelection.matches(tag: LibraryPickFilterTag.picked) else { return true }
            setPickFilter(filterMenuItem(tag: LibraryPickFilterTag.picked))
            return true
        default:
            return false
        }
    }

    private func filterMenuItem(tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(setPickFilter(_:)), keyEquivalent: "")
        item.tag = tag
        item.target = self
        return item
    }

    /// One summary line for the info overlay: effective stars, local marks and
    /// the system favorite stay visibly separate.
    func picksSummary(for item: LibraryImageItem) -> String {
        var parts: [String] = []
        if let stars = effectiveRating(for: item) {
            parts.append(stars == 0 ? L10n.t("rating.none", "未评分") : Rating.stars(stars))
        }
        if picksStore.isPicked(item.id) { parts.append(L10n.t("lib.pick.marked", "已标记")) }
        if let color = picksStore.color(of: item.id) { parts.append(color.title) }
        if item.isFavorite { parts.append(L10n.t("menu.favorite", "Photos 收藏")) }
        return parts.joined(separator: " · ")
    }
}
