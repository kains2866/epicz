import AppKit

/// Search controller for the system library viewer. It owns the search bar and
/// forwards matched assets (keyed by asset ID, so duplicate filenames stay
/// distinct) and clear/restore events to the viewer. Scope changes reset the
/// search; every request is tagged with an ID so superseded events are dropped.
@MainActor
final class LibrarySearchController {
    enum SearchError: Error, Equatable {
        case noScope
    }

    private struct Scope {
        let scopeID: String
        let generation: UInt
        let assets: LibraryAssets?

        static let empty = Self(scopeID: "", generation: 0, assets: nil)
    }

    private let bar = EpiczPhotoSearchBar()
    private let engine: LibrarySearchEngine
    private let onResults: ([LibraryImageItem]) -> Void
    private let onClear: () -> Void
    private let onNoResults: () -> Void
    private let onError: (SearchError) -> Void
    var onUnmount: (() -> Void)?

    private weak var corner: ViewerCornerBar?
    private var mountView: MountView?
    private var needsKeyLoopUpdate = false
    private var scope = Scope.empty
    private var requestID: UUID?
    private var progress: (processed: Int, total: Int)?
    private var matches = Set<String>()
    private var matchedItems: [LibraryImageItem] = []
    private var positions: [String: Int] = [:]
    private var scopeTotal = 0
    private var batchStart = 0
    private var batchItems: [LibraryImageItem] = []
    private var nextBatch: (start: Int, items: [LibraryImageItem], skipped: Int)?
    private var canRetryNextBatch = false
    private var scopeRefreshPending = false
    private var deferredQuery: (text: String, mode: EpiczPhotoSearch.Mode)?
    private var currentQuery: (text: String, mode: EpiczPhotoSearch.Mode)?
    private static let indexLimit = 2000
    private var published: Int?
    private var skipped = 0
    private var coverage: (processed: Int, total: Int)?
    private var pendingUpdate: Task<Void, Never>?

    var isMounted: Bool { mountView?.superview != nil }
    var status: EpiczPhotoSearchBar.Status { bar.status }

    init(
        engine: LibrarySearchEngine? = nil,
        onResults: @escaping ([LibraryImageItem]) -> Void,
        onClear: @escaping () -> Void,
        onNoResults: @escaping () -> Void,
        onError: @escaping (SearchError) -> Void
    ) {
        self.engine = engine ?? LibrarySearchEngine()
        self.onResults = onResults
        self.onClear = onClear
        self.onNoResults = onNoResults
        self.onError = onError
        bar.onSubmit = { [weak self] query, mode in self?.submit(query: query, mode: mode) }
        bar.onClear = { [weak self] in self?.reset() }
        bar.onCancel = { [weak self] in self?.cancel() }
        bar.onNextBatch = { [weak self] in self?.searchNextBatch() }
        bar.configureForLibrary(
            onExit: { [weak self] in self?.close() },
            onEscape: { [weak self] in self?.escapeFromSearch() }
        )
    }

    func mount(in host: ViewerCornerBar, inlineSpace: CGFloat, windowWidth: CGFloat, focus: Bool = true) {
        if corner === host, isMounted {
            if focus { bar.focusSearchField() }
            return
        }

        let shouldRestore = discardSearch()
        unmount()

        let overlay = MountView()
        overlay.onWindowChange = { [weak self] in
            self?.scope = .empty
            self?.reset()
            self?.engine.invalidateIndex()
        }
        overlay.onWindowClose = { [weak self] in self?.stop() }
        mountView = overlay
        overlay.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        corner = host
        overlay.addSubview(bar)
        fit(inlineSpace: inlineSpace, windowWidth: windowWidth, animated: true)
        needsKeyLoopUpdate = true

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: overlay.topAnchor),
            bar.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
        ])

        if focus { bar.focusSearchField() }
        if shouldRestore { onClear() }
    }

    func fit(inlineSpace: CGFloat, windowWidth: CGFloat, animated: Bool = false) {
        guard let overlay = mountView, let corner else { return }
        let matchCapacity = min(scope.assets?.count ?? 0, Self.indexLimit)
        let layout = corner.searchLayout(for: bar, inlineSpace: inlineSpace, windowWidth: windowWidth, matchCapacity: matchCapacity)
        if bar.fitLibraryToolbar(width: layout.width, floating: layout.floating, matchCapacity: matchCapacity) { needsKeyLoopUpdate = true }
        corner.setSearchContent(overlay, width: layout.width, floating: layout.floating, animated: animated)
    }

    func updateKeyLoopIfNeeded(in window: NSWindow?) {
        guard needsKeyLoopUpdate, let window else { return }
        needsKeyLoopUpdate = false
        window.recalculateKeyViewLoop()
    }

    /// The explicit indexed subset, referenced lazily. A change of scope or
    /// snapshot generation invalidates the running search so results can never
    /// span two scopes. Snapshot items are enumerated only when the user
    /// actually submits a query — never on open.
    func setScope(_ assets: LibraryAssets?, scopeID: String, generation: UInt) {
        if scope.scopeID == scopeID, scope.generation == generation,
           scope.assets?.count == assets?.count { return }
        scope = Scope(scopeID: scopeID, generation: generation, assets: assets)
        scopeRefreshPending = false
        reset()
    }

    func beginScopeRefresh() {
        scopeRefreshPending = true
        engine.cancel()
        pendingUpdate?.cancel()
        pendingUpdate = nil
    }

    /// Reconcile only the batch the user searched. A removed or changed asset
    /// must never stay in the visible results just because it matched before.
    func refreshScope(_ assets: LibraryAssets, scopeID: String, generation: UInt) -> [LibraryImageItem]? {
        scope = Scope(scopeID: scopeID, generation: generation, assets: assets)
        scopeRefreshPending = false
        guard currentQuery != nil else { return nil }
        let wasRunning = progress != nil && nextBatch == nil
        let interruptedAdvance = nextBatch != nil
        nextBatch = nil
        endProgress()
        let wasStopped: Bool
        if case .stopped = bar.status { wasStopped = true } else { wasStopped = false }
        let start = batchStart < assets.count ? batchStart : 0
        let items = itemsForBatch(in: assets, start: start)
        let batchChanged = items != batchItems
        let previousMatches = Dictionary(uniqueKeysWithValues: matchedItems.map { ($0.id, $0) })
        matchedItems = items.filter { previousMatches[$0.id] == $0 }
        matches = Set(matchedItems.map(\.id))
        let visible = published != nil || !matchedItems.isEmpty ? matchedItems : nil
        published = visible?.count
        scopeTotal = assets.count
        if deferredQuery == nil && !items.isEmpty && (wasRunning || (batchChanged && !wasStopped)) {
            runBatch(start: start)
        } else if batchChanged || items.isEmpty {
            batchItems = items
            batchStart = start
            coverage = nil
            bar.statusSuffix = ""
            bar.updateStatus(wasStopped ? .stopped(matches: matchedItems.count) : .finished(matches: matchedItems.count))
        } else if interruptedAdvance {
            restoreDisplayedBatch()
        } else if let coverage, !bar.statusSuffix.isEmpty {
            updateCoverage(coverage)
        }
        bar.showNextBatch(progress == nil && (!wasStopped || canRetryNextBatch) && start + Self.indexLimit < scopeTotal, for: currentQuery?.text)
        return visible
    }

    func submitDeferredQuery() {
        guard let deferredQuery else { return }
        self.deferredQuery = nil
        submit(query: deferredQuery.text, mode: deferredQuery.mode)
    }

    func submit(query: String, mode: EpiczPhotoSearch.Mode) {
        guard isMounted else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return
        }
        if scopeRefreshPending {
            deferredQuery = (trimmed, mode)
            return
        }
        let shouldRestore = published != nil
        invalidateRequest()
        if shouldRestore { onClear() }
        currentQuery = (trimmed, mode)
        runBatch(start: 0)
    }

    private func searchNextBatch() {
        let start = batchStart + Self.indexLimit
        guard isMounted, !scopeRefreshPending, progress == nil, start < scopeTotal, currentQuery != nil else { return }
        runBatch(start: start, advancing: true)
    }

    private func itemsForBatch(in assets: LibraryAssets, start: Int) -> [LibraryImageItem] {
        (start..<min(assets.count, start + Self.indexLimit)).map(assets.item(at:))
    }

    private func runBatch(start: Int, advancing: Bool = false) {
        guard let currentQuery, let assets = scope.assets, assets.count > start else {
            bar.updateStatus(.failed())
            bar.showNextBatch(advancing, for: currentQuery?.text)
            onError(.noScope)
            return
        }
        let id = UUID()
        canRetryNextBatch = false
        requestID = id
        scopeTotal = assets.count
        let items = itemsForBatch(in: assets, start: start)
        if advancing {
            nextBatch = (start, items, 0)
        } else {
            batchStart = start
            batchItems = items
            positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
            skipped = 0
        }
        progress = (0, items.count)
        bar.showNextBatch(false)
        if advancing {
            bar.statusSuffix = ""
            bar.updateStatus(.searching(processed: 0, total: items.count, matches: 0))
        } else { publish(counts: progress) { .searching(processed: 0, total: items.count, matches: $0) } }
        engine.search(query: currentQuery.text, mode: currentQuery.mode, items: items, requestID: id) { [weak self] id, event in
            self?.receive(event, for: id)
        }
    }

    func cancel() {
        guard progress != nil else { return }
        if let currentQuery { bar.restoreQuery(currentQuery.text, mode: currentQuery.mode) }
        deferredQuery = nil
        engine.cancel()
        if nextBatch != nil { restoreDisplayedBatch(); return }
        let counts = progress
        endProgress()
        if scopeRefreshPending { bar.updateStatus(.stopped(matches: published ?? 0)) }
        else { publish(counts: counts) { .stopped(matches: $0) } }
    }

    func reset() {
        if discardSearch() { onClear() }
    }

    func close() {
        let shouldRestore = discardSearch()
        unmount()
        if shouldRestore { onClear() }
    }

    private func escapeFromSearch() {
        if progress != nil { cancel() }
        else if deferredQuery != nil || bar.hasEnteredQuery || status != .idle { reset() }
        else { close() }
    }

    func stop() {
        scope = .empty
        scopeRefreshPending = false
        close()
        engine.invalidateIndex()
    }

    @discardableResult
    func handleEscape() -> Bool {
        isMounted && bar.handleEscape()
    }

    #if DEBUG
    func debugFailCurrentBatch() {
        guard let requestID else { return }
        engine.cancel()
        receive(.failed, for: requestID)
    }
    #endif

    private func receive(_ event: LibrarySearchEvent, for id: UUID) {
        guard id == requestID, progress != nil, !scopeRefreshPending else { return }
        switch event {
        case let .progress(item, isMatch, processed, total, skippedCount):
            let firstMatch = nextBatch != nil && isMatch
            if nextBatch != nil, !isMatch {
                nextBatch?.skipped = skippedCount
                progress = (processed, total)
                scheduleUpdate(for: id)
                return
            }
            if firstMatch { adoptNextBatch() }
            if isMatch, !matches.contains(item.id) {
                matches.insert(item.id)
                matchedItems.append(item)
            }
            skipped = skippedCount
            progress = (processed, total)
            if firstMatch {
                publish(counts: progress) { .searching(processed: processed, total: total, matches: $0) }
            } else { scheduleUpdate(for: id) }
        case .failed:
            if nextBatch != nil { restoreDisplayedBatch(failed: true); return }
            endProgress()
            bar.statusSuffix = ""
            bar.updateStatus(.failed())
        case .finished:
            adoptNextBatch()
            let counts = progress
            endProgress()
            publish(includeEmpty: true, counts: counts) { .finished(matches: $0) }
            if requestID == id {
                bar.showNextBatch(batchStart + Self.indexLimit < scopeTotal, for: currentQuery?.text)
                if matches.isEmpty { onNoResults() }
            }
        }
    }

    private func adoptNextBatch() {
        guard let nextBatch else { return }
        batchStart = nextBatch.start
        batchItems = nextBatch.items
        positions = Dictionary(uniqueKeysWithValues: batchItems.enumerated().map { ($1.id, $0) })
        self.nextBatch = nil
        matches = []
        matchedItems = []
        published = nil
        skipped = nextBatch.skipped
    }

    private func restoreDisplayedBatch(failed: Bool = false) {
        nextBatch = nil
        canRetryNextBatch = true
        endProgress()
        if failed {
            bar.statusSuffix = ""
            bar.updateStatus(.failed())
        } else {
            if let coverage { updateCoverage(coverage) }
            bar.updateStatus(.stopped(matches: published ?? 0))
        }
        bar.showNextBatch(true, for: currentQuery?.text)
    }

    private func scheduleUpdate(for id: UUID) {
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, requestID == id, let progress else { return }
            pendingUpdate = nil
            if nextBatch != nil {
                bar.updateStatus(.searching(processed: progress.processed, total: progress.total, matches: 0))
                return
            }
            publish(counts: progress) { .searching(processed: progress.processed, total: progress.total, matches: $0) }
        }
    }

    private func publish(
        includeEmpty: Bool = false,
        counts: (processed: Int, total: Int)?,
        status: (Int) -> EpiczPhotoSearchBar.Status
    ) {
        let shouldPublish = published != matches.count && (includeEmpty || !matches.isEmpty)
        let results = shouldPublish ? matchedItems.sorted {
            positions[$0.id, default: 0] < positions[$1.id, default: 0]
        } : nil
        if results != nil { published = matches.count }
        if let counts { updateCoverage(counts) }
        bar.updateStatus(status(published ?? 0))
        if let results { onResults(results) }
    }

    private func updateCoverage(_ counts: (processed: Int, total: Int)) {
        coverage = counts
        let indexed = (counts.processed - skipped).formatted()
        if counts.total == scopeTotal {
            bar.statusSuffix = " · " + L10n.f("photoSearch.libraryIndex", "已索引 %1$@/%2$@",
                                               indexed, scopeTotal.formatted())
        } else {
            bar.statusSuffix = " · " + L10n.f("photoSearch.batchRange", "第 %1$@–%2$@ 张，共 %3$@ 张 · 已索引 %4$@",
                                               (batchStart + 1).formatted(), (batchStart + counts.total).formatted(),
                                               scopeTotal.formatted(), indexed)
        }
    }

    private func endProgress() {
        progress = nil
        pendingUpdate?.cancel()
        pendingUpdate = nil
    }

    private func invalidateRequest() {
        requestID = nil
        nextBatch = nil
        canRetryNextBatch = false
        if progress != nil { engine.cancel() }
        endProgress()
        matches = []
        matchedItems = []
        positions = [:]
        scopeTotal = 0
        batchStart = 0
        batchItems = []
        currentQuery = nil
        deferredQuery = nil
        coverage = nil
        bar.showNextBatch(false)
        bar.statusSuffix = ""
        skipped = 0
        published = nil
    }

    private func discardSearch() -> Bool {
        let shouldRestore = requestID != nil
        invalidateRequest()
        bar.reset()
        return shouldRestore
    }

    private func unmount() {
        guard let overlay = mountView else { return }
        mountView = nil
        overlay.onWindowChange = nil
        overlay.onWindowClose = nil
        corner?.setSearchContent(nil, animated: true)
        corner = nil
        needsKeyLoopUpdate = true
        bar.removeFromSuperview()
        overlay.removeFromSuperview()
        onUnmount?()
    }
}

@MainActor
private final class MountView: LibraryChromeOverlay {
    var onWindowChange: (() -> Void)?
    var onWindowClose: (() -> Void)?
    private weak var observedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard observedWindow !== window else { return }
        let leftWindow = observedWindow != nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
        observedWindow = window
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }
        if leftWindow { onWindowChange?() }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        onWindowClose?()
    }
}
