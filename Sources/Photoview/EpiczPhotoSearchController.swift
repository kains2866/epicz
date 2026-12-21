import AppKit

@MainActor
final class EpiczPhotoSearchController {
    enum SearchError: Error, Equatable {
        case noFolder
    }

    private struct Candidates: Equatable {
        let folderID: URL?
        let generation: Int
        let urls: [URL]

        static let empty = Self(folderID: nil, generation: 0, urls: [])
    }

    let bar = EpiczPhotoSearchBar()
    private let engine: EpiczPhotoSearch
    private let onResults: @MainActor ([URL]) -> Void
    private let onClear: @MainActor () -> Void
    private let onNoResults: @MainActor () -> Void
    private let onError: @MainActor (SearchError) -> Void

    var onClose: (() -> Void)?
    var onStop: (() -> Int?)?
    private var mountView: MountView?
    private var candidates = Candidates.empty
    private weak var indexSource: PhotoSearchIndex.OpenSource?
    private var requestID: UUID?
    private var submitted: (String, EpiczPhotoSearch.Mode)?
    private var publishAtFinish = false
    private var requestURLs: [URL] = []
    private var requestPositions: [URL: Int] = [:]
    private var progress: (processed: Int, total: Int)?
    private var matches = Set<URL>()
    private var pendingMatchPositions: [Int] = []
    private var publishedMatchPositions: [Int] = []
    private(set) var publicationDelta: (id: UUID, previous: Int, added: [URL])?
    private var published: (uniqueCount: Int, resultCount: Int)?
    private var pendingUpdate: Task<Void, Never>?

    var mountedContent: NSView? { mountView?.superview == nil ? nil : mountView }
    var isMounted: Bool { mountedContent != nil }
    var status: EpiczPhotoSearchBar.Status { bar.status }

    init(
        engine: EpiczPhotoSearch? = nil,
        onResults: @escaping @MainActor ([URL]) -> Void,
        onClear: @escaping @MainActor () -> Void,
        onNoResults: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (SearchError) -> Void
    ) {
        self.engine = engine ?? EpiczPhotoSearch()
        self.onResults = onResults
        self.onClear = onClear
        self.onNoResults = onNoResults
        self.onError = onError
        bar.onSubmit = { [weak self] query, mode in self?.submit(query: query, mode: mode) }
        bar.onClear = { [weak self] in self?.reset() }
        bar.onCancel = { [weak self] in self?.cancel() }
        bar.configureForLibrary(onExit: { [weak self] in self?.close() }, onEscape: { [weak self] in
            guard let self else { return }
            if progress != nil { cancel() }
            else if bar.hasEnteredQuery || status != .idle { reset() }
            else { close() }
        })
    }

    func mount(focus: Bool = true, place: (NSView) -> Void) {
        if let mountView, isMounted {
            place(mountView)
            if focus { bar.focusSearchField() }
            return
        }

        let overlay = MountView()
        overlay.onWindowChange = { [weak self] in
            self?.candidates = .empty
            self?.reset()
        }
        overlay.onWindowClose = { [weak self] in
            self?.candidates = .empty
            self?.close()
        }
        mountView = overlay
        overlay.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: overlay.topAnchor),
            bar.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
        ])

        place(overlay)
        if focus { bar.focusSearchField() }
    }

    func setCandidates(_ urls: [URL], folderID: URL?, generation: Int, indexSource: PhotoSearchIndex.OpenSource? = nil,
                       preservingQuery: Bool = false) {
        self.indexSource = indexSource
        let next = Candidates(folderID: folderID, generation: generation, urls: urls)
        guard next != candidates else { return }
        candidates = next
        guard preservingQuery, let submitted else { reset(); return }
        // Stop already ended progress. Keep the published projection and its reset
        // token until the user clears it or explicitly submits a new query.
        switch status {
        case .cancelled, .stopped: return
        default: break
        }
        invalidateRequest()
        submit(query: submitted.0, mode: submitted.1, replacingResults: true)
    }

    func replaceCandidateRepresentative(_ previous: URL, with next: URL) {
        guard candidates.urls.contains(previous), !candidates.urls.contains(next) else { return }
        candidates = Candidates(
            folderID: candidates.folderID, generation: candidates.generation,
            urls: candidates.urls.map { $0 == previous ? next : $0 }
        )
    }

    func submit(query: String, mode: EpiczPhotoSearch.Mode, replacingResults: Bool = false) {
        guard isMounted else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return
        }

        let shouldRestore = published != nil
        invalidateRequest()
        submitted = (trimmed, mode)
        publishAtFinish = replacingResults
        let id = UUID()
        requestID = id

        guard candidates.folderID != nil else {
            bar.updateStatus(.failed())
            onError(.noFolder)
            return
        }
        let urls = candidates.urls
        requestURLs = urls
        requestPositions = [:]
        requestPositions.reserveCapacity(urls.count)
        for (position, url) in urls.enumerated() where requestPositions[url] == nil {
            requestPositions[url] = position
        }
        progress = (0, urls.count)
        bar.updateStatus(.searching(processed: 0, total: urls.count, matches: 0))
        if shouldRestore { onClear() }
        guard requestID == id, progress != nil else { return }
        engine.search(query: trimmed, mode: mode, urls: urls, indexSource: indexSource, requestID: id) { [weak self] id, event in
            self?.receive(event, for: id)
        }
    }

    func cancel() {
        guard progress != nil else { return }
        engine.cancel()
        endProgress()
        // Keep the exact projection the user saw, including its ordering. A pending
        // coalesced update may contain hits that have never reached the viewer.
        let retained = onStop.map { $0() } ?? published?.resultCount
        bar.updateStatus(retained.map { .stopped(matches: $0) } ?? .cancelled)
    }

    func reset() {
        if discardSearch() { onClear() }
    }

    func close() {
        let shouldRestore = discardSearch()
        unmount()
        if shouldRestore { onClear() }
    }

    /// The mode taking over owns the visible projection until it returns to browsing.
    func handOffResults() {
        _ = discardSearch()
        unmount()
    }

    @discardableResult
    func handleEscape() -> Bool {
        isMounted && bar.handleEscape()
    }

    private func receive(_ event: EpiczPhotoSearch.Event, for id: UUID) {
        guard id == requestID, progress != nil else { return }
        switch event {
        case .progress(let url, let isMatch, let processed, let total):
            if isMatch, matches.insert(url).inserted, let position = requestPositions[url] {
                pendingMatchPositions.append(position)
            }
            progress = (processed, total)
            if !publishAtFinish { scheduleUpdate(for: id) }
        case .finished:
            endProgress()
            publish(includeEmpty: true) { .finished(matches: $0) }
            if requestID == id, matches.isEmpty { onNoResults() }
        }
    }

    private func scheduleUpdate(for id: UUID) {
        guard pendingUpdate == nil else { return }
        pendingUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self, requestID == id, let progress else { return }
            pendingUpdate = nil
            publish { .searching(processed: progress.processed, total: progress.total, matches: $0) }
        }
    }

    private func publish(
        includeEmpty: Bool = false,
        status: (Int) -> EpiczPhotoSearchBar.Status
    ) {
        let shouldPublish = published?.uniqueCount != matches.count && (includeEmpty || !matches.isEmpty)
        if shouldPublish, let requestID {
            publicationDelta = (requestID, publishedMatchPositions.count, pendingMatchPositions.map { requestURLs[$0] })
        }
        let results = shouldPublish ? mergePublishedMatches() : nil
        if let results { published = (matches.count, results.count) }
        bar.updateStatus(status(published?.resultCount ?? 0))
        if let results { onResults(results) }
    }

    private func endProgress() {
        progress = nil
        pendingUpdate?.cancel()
        pendingUpdate = nil
    }

    private func invalidateRequest() {
        requestID = nil
        publicationDelta = nil
        requestURLs = []
        requestPositions = [:]
        if progress != nil { engine.cancel() }
        endProgress()
        matches = []
        pendingMatchPositions = []
        publishedMatchPositions = []
        published = nil
    }

    /// Progress callbacks may arrive out of order. Merge only newly matched
    /// positions into the already published sorted projection instead of
    /// rescanning every candidate URL on each coalesced update.
    private func mergePublishedMatches() -> [URL] {
        guard !pendingMatchPositions.isEmpty else {
            return publishedMatchPositions.map { requestURLs[$0] }
        }
        let incoming = pendingMatchPositions.sorted()
        pendingMatchPositions.removeAll(keepingCapacity: true)
        var merged: [Int] = []
        merged.reserveCapacity(publishedMatchPositions.count + incoming.count)
        var old = 0
        var new = 0
        while old < publishedMatchPositions.count || new < incoming.count {
            if new == incoming.count || (old < publishedMatchPositions.count && publishedMatchPositions[old] < incoming[new]) {
                merged.append(publishedMatchPositions[old])
                old += 1
            } else {
                merged.append(incoming[new])
                new += 1
            }
        }
        publishedMatchPositions = merged
        return merged.map { requestURLs[$0] }
    }

    private func discardSearch() -> Bool {
        submitted = nil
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
        onClose?()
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
