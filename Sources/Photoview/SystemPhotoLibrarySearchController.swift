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

    private var mountView: MountView?
    private var scope = Scope.empty
    private var requestID: UUID?
    private var progress: (processed: Int, total: Int)?
    private var matches = Set<String>()
    private var matchedItems: [LibraryImageItem] = []
    private var positions: [String: Int] = [:]
    private var scopeTotal = 0
    private static let indexLimit = 2000
    private var published: Int?
    private var skipped = 0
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
        }
        overlay.onWindowClose = { [weak self] in
            self?.scope = .empty
            self?.close()
        }
        mountView = overlay
        overlay.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.addSubview(bar)

        let safeArea = host.safeAreaLayoutGuide
        let preferredWidth = overlay.widthAnchor.constraint(equalToConstant: 520)
        preferredWidth.priority = .defaultLow + 2
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: safeArea.topAnchor, constant: 8),
            overlay.leadingAnchor.constraint(greaterThanOrEqualTo: safeArea.leadingAnchor, constant: 8),
            overlay.trailingAnchor.constraint(lessThanOrEqualTo: safeArea.trailingAnchor, constant: -8),
            overlay.centerXAnchor.constraint(equalTo: safeArea.centerXAnchor),
            preferredWidth,
            bar.topAnchor.constraint(equalTo: overlay.topAnchor),
            bar.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
        ])

        if focus { bar.focusSearchField() }
        if shouldRestore { onClear() }
    }

    /// The explicit indexed subset, referenced lazily. A change of scope or
    /// snapshot generation invalidates the running search so results can never
    /// span two scopes. Snapshot items are enumerated only when the user
    /// actually submits a query — never on open.
    func setScope(_ assets: LibraryAssets?, scopeID: String, generation: UInt) {
        if scope.scopeID == scopeID, scope.generation == generation,
           scope.assets?.count == assets?.count { return }
        scope = Scope(scopeID: scopeID, generation: generation, assets: assets)
        reset()
        engine.invalidateIndex()
    }

    func submit(query: String, mode: EpiczPhotoSearch.Mode) {
        guard isMounted else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return
        }

        let shouldRestore = published != nil
        invalidateRequest()
        let id = UUID()
        requestID = id

        guard let assets = scope.assets, assets.count > 0 else {
            bar.updateStatus(.failed())
            onError(.noScope)
            return
        }
        // Capture a bounded prefix once. Offsets order progressive results
        // without fetching PhotoKit assets during each publication.
        scopeTotal = assets.count
        let items = (0..<min(scopeTotal, Self.indexLimit)).map(assets.item(at:))
        positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        progress = (0, items.count)
        skipped = 0
        bar.updateStatus(.searching(processed: 0, total: items.count, matches: 0))
        if shouldRestore { onClear() }
        bar.statusSuffix = " · " + L10n.f("photoSearch.libraryIndex", "已索引 %1$@/%2$@", "0", scopeTotal.formatted())
        guard requestID == id, progress != nil else { return }
        engine.search(query: trimmed, mode: mode, items: items, requestID: id) { [weak self] id, event in
            self?.receive(event, for: id)
        }
    }

    func cancel() {
        guard progress != nil else { return }
        engine.cancel()
        let counts = progress
        endProgress()
        publish(counts: counts) { _ in .cancelled }
    }

    func reset() {
        if discardSearch() { onClear() }
    }

    func close() {
        let shouldRestore = discardSearch()
        unmount()
        if shouldRestore { onClear() }
    }

    @discardableResult
    func handleEscape() -> Bool {
        isMounted && bar.handleEscape()
    }

    private func receive(_ event: LibrarySearchEvent, for id: UUID) {
        guard id == requestID, progress != nil else { return }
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
            if requestID == id, matches.isEmpty { onNoResults() }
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
        if let counts {
            let total = scopeTotal.formatted()
            bar.statusSuffix = " · " + L10n.f("photoSearch.libraryIndex", "已索引 %1$@/%2$@",
                                               (counts.processed - skipped).formatted(), total)
        }
        bar.updateStatus(status(published ?? 0))
        if let results { onResults(results) }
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
        bar.removeFromSuperview()
        overlay.removeFromSuperview()
    }
}

@MainActor
private final class MountView: NSView {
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
