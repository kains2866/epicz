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
    var onExit: (() -> Void)?
    var onEscapeFromField: (() -> Void)?
    var onUnmount: (() -> Void)?

    enum Placement: Equatable { case inline, belowToolbar, belowTitleBar, hidden }

    private var mountView: MountView?
    private var placement: Placement?
    private var placementConstraints: [NSLayoutConstraint] = []
    private var needsKeyLoopUpdate = false
    var inlineMinimumWidth: CGFloat { bar.libraryMinimumWidth(compactMode: false) }
    private var scope = Scope.empty
    private var requestID: UUID?
    private var progress: (processed: Int, total: Int)?
    private var matches = Set<String>()
    private var matchedItems: [LibraryImageItem] = []
    private var positions: [String: Int] = [:]
    private var scopeTotal = 0
    private var batchStart = 0
    private var batchItems: [LibraryImageItem] = []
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
            onExit: { [weak self] in self?.exitSearch() },
            onEscape: { [weak self] in self?.escapeFromSearch() }
        )
    }

    func mount(in host: NSView, focus: Bool = true) {
        if mountView?.superview === host {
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
        host.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.addSubview(bar)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: overlay.topAnchor),
            bar.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
        ])

        if focus { bar.focusSearchField() }
        if shouldRestore { onClear() }
    }

    func place(_ placement: Placement, width: CGFloat, filename: NSView, titleBar: NSView, position: NSView, overlayArea: NSLayoutGuide) {
        guard let overlay = mountView, let host = overlay.superview else { return }
        if bar.fitLibraryToolbar(width: width) { needsKeyLoopUpdate = true }
        guard self.placement != placement else { return }
        needsKeyLoopUpdate = true
        self.placement = placement
        NSLayoutConstraint.deactivate(placementConstraints)
        overlay.isHidden = placement == .hidden
        switch placement {
        case .inline:
            placementConstraints = [
                overlay.leadingAnchor.constraint(equalTo: filename.trailingAnchor, constant: 8),
                overlay.trailingAnchor.constraint(equalTo: position.leadingAnchor, constant: -8),
                overlay.centerYAnchor.constraint(equalTo: filename.centerYAnchor),
            ]
        case .belowToolbar, .belowTitleBar:
            let top = placement == .belowToolbar ? titleBar.bottomAnchor : host.safeAreaLayoutGuide.topAnchor
            placementConstraints = [
                overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
                overlay.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
                overlay.topAnchor.constraint(equalTo: top, constant: 6),
            ]
        case .hidden:
            // Preview has a smaller minimum window. Keep the hidden controls at a
            // usable width while the canvas fills the preview independently.
            placementConstraints = [
                overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                overlay.topAnchor.constraint(equalTo: host.topAnchor),
                overlay.widthAnchor.constraint(equalToConstant: width),
            ]
        }
        if placement != .hidden {
            placementConstraints.append(overlayArea.topAnchor.constraint(greaterThanOrEqualTo: overlay.bottomAnchor))
        }
        NSLayoutConstraint.activate(placementConstraints)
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
        let wasRunning = progress != nil
        endProgress()
        let wasStopped: Bool
        if case .stopped = bar.status { wasStopped = true } else { wasStopped = false }
        let start = batchStart < assets.count ? batchStart : 0
        let items = itemsForBatch(in: assets, start: start)
        let batchChanged = items != batchItems
        let previousMatches = Dictionary(uniqueKeysWithValues: matchedItems.map { ($0.id, $0) })
        matchedItems = items.filter { previousMatches[$0.id] == $0 }
        matches = Set(matchedItems.map(\.id))
        let visible = published != nil || wasStopped || !matchedItems.isEmpty ? matchedItems : nil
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
        } else if let coverage {
            updateCoverage(coverage)
        }
        bar.showNextBatch(progress == nil && !wasStopped && start + Self.indexLimit < scopeTotal)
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
        guard isMounted, !scopeRefreshPending, progress == nil, start < scopeTotal, let currentQuery else { return }
        invalidateRequest()
        self.currentQuery = currentQuery
        published = 0
        onResults([])
        runBatch(start: start)
    }

    private func itemsForBatch(in assets: LibraryAssets, start: Int) -> [LibraryImageItem] {
        (start..<min(assets.count, start + Self.indexLimit)).map(assets.item(at:))
    }

    private func runBatch(start: Int) {
        guard let currentQuery, let assets = scope.assets, assets.count > start else {
            bar.updateStatus(.failed())
            onError(.noScope)
            return
        }
        let id = UUID()
        requestID = id
        scopeTotal = assets.count
        batchStart = start
        let items = itemsForBatch(in: assets, start: start)
        batchItems = items
        positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        skipped = 0
        progress = (0, items.count)
        bar.showNextBatch(false)
        publish(counts: progress) { .searching(processed: 0, total: items.count, matches: $0) }
        engine.search(query: currentQuery.text, mode: currentQuery.mode, items: items, requestID: id) { [weak self] id, event in
            self?.receive(event, for: id)
        }
    }

    func cancel() {
        guard progress != nil else { return }
        if let currentQuery { bar.restoreQuery(currentQuery.text, mode: currentQuery.mode) }
        deferredQuery = nil
        engine.cancel()
        let counts = progress
        endProgress()
        if scopeRefreshPending { bar.updateStatus(.stopped(matches: published ?? 0)) }
        else { publish(includeEmpty: true, counts: counts) { .stopped(matches: $0) } }
    }

    func reset() {
        if discardSearch() { onClear() }
    }

    func close() {
        let shouldRestore = discardSearch()
        unmount()
        if shouldRestore { onClear() }
    }

    private func exitSearch() {
        let shouldRestore = discardSearch()
        unmount()
        if shouldRestore { onExit?() }
        onEscapeFromField?()
    }

    private func escapeFromSearch() {
        if currentQuery == nil && !bar.hasEnteredQuery { close() }
        onEscapeFromField?()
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

    private func receive(_ event: LibrarySearchEvent, for id: UUID) {
        guard id == requestID, progress != nil, !scopeRefreshPending else { return }
        switch event {
        case let .progress(item, isMatch, processed, total, skippedCount):
            if isMatch, !matches.contains(item.id) {
                matches.insert(item.id)
                matchedItems.append(item)
            }
            skipped = skippedCount
            progress = (processed, total)
            scheduleUpdate(for: id)
        case .finished:
            let counts = progress
            endProgress()
            publish(includeEmpty: true, counts: counts) { .finished(matches: $0) }
            if requestID == id {
                bar.showNextBatch(batchStart + Self.indexLimit < scopeTotal)
                if matches.isEmpty { onNoResults() }
            }
        }
    }

    private func scheduleUpdate(for id: UUID) {
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, requestID == id, let progress else { return }
            pendingUpdate = nil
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
        NSLayoutConstraint.deactivate(placementConstraints)
        placementConstraints = []
        needsKeyLoopUpdate = true
        placement = nil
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
