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

    private let bar = EpiczPhotoSearchBar()
    private let engine: EpiczPhotoSearch
    private let onResults: @MainActor ([URL]) -> Void
    private let onClear: @MainActor () -> Void
    private let onNoResults: @MainActor () -> Void
    private let onError: @MainActor (SearchError) -> Void

    private var mountView: MountView?
    private var candidates = Candidates.empty
    private weak var indexSource: PhotoSearchIndex.OpenSource?
    private var requestID: UUID?
    private var requestURLs: [URL] = []
    private var progress: (processed: Int, total: Int)?
    private var matches = Set<URL>()
    private var published: (uniqueCount: Int, resultCount: Int)?
    private var pendingUpdate: Task<Void, Never>?

    var isMounted: Bool { mountView?.superview != nil }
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

    func setCandidates(_ urls: [URL], folderID: URL?, generation: Int, indexSource: PhotoSearchIndex.OpenSource? = nil) {
        self.indexSource = indexSource
        let next = Candidates(folderID: folderID, generation: generation, urls: urls)
        guard next != candidates else { return }
        candidates = next
        reset()
    }

    func replaceCandidateRepresentative(_ previous: URL, with next: URL) {
        guard candidates.urls.contains(previous), !candidates.urls.contains(next) else { return }
        candidates = Candidates(
            folderID: candidates.folderID, generation: candidates.generation,
            urls: candidates.urls.map { $0 == previous ? next : $0 }
        )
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

        guard candidates.folderID != nil else {
            bar.updateStatus(.failed())
            onError(.noFolder)
            return
        }
        let urls = candidates.urls
        requestURLs = urls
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
        publish { _ in .cancelled }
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

    private func receive(_ event: EpiczPhotoSearch.Event, for id: UUID) {
        guard id == requestID, progress != nil else { return }
        switch event {
        case .progress(let url, let isMatch, let processed, let total):
            if isMatch { matches.insert(url) }
            progress = (processed, total)
            scheduleUpdate(for: id)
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
        let results = shouldPublish ? requestURLs.filter(matches.contains) : nil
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
        requestURLs = []
        if progress != nil { engine.cancel() }
        endProgress()
        matches = []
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
