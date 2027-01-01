import AppKit
import CleanupCore

/// Keeps the unfiltered library current when no cleanup window owns the scanner.
@MainActor final class CleanupBackgroundScanner {
    static let didChange = Notification.Name("CleanupBackgroundScanner.didChange")

    enum WindowAccess {
        case independent
        case managed(CleanupRun?, snapshot: Bool)
        case busy
    }

    struct Progress {
        let checked: Int
        let total: Int
        let analyzed: Int
        let reused: Int
        let changes: Int?
    }

    private final class WindowSession {
        weak var owner: CleanupWindowController?
        let library: String?
        let sort: LibrarySortOrder
        let managed: Bool
        let revision: UUID
        var run: CleanupRun?
        var releasedIndex = false

        init(_ owner: CleanupWindowController, library: String?, sort: LibrarySortOrder, managed: Bool, revision: UUID) {
            self.owner = owner
            self.library = library
            self.sort = sort
            self.managed = managed
            self.revision = revision
        }
    }

    private struct SuspendedReview {
        weak var review: CleanupLibraryReview?
    }

    private let providerFactory: () -> SystemLibraryProviding
    private lazy var provider: SystemLibraryProviding = providerFactory()
    let index: CleanupIndex
    private let enabled: @MainActor () -> Bool
    private let retention: @MainActor () -> CleanupIndexRetention
    private let sort: @MainActor () -> LibrarySortOrder
    private let debounce: Duration
    private var windows = [ObjectIdentifier: WindowSession]()
    private var canScanInBackground: Bool { windows.values.allSatisfy(\.releasedIndex) }
    private var suspended = [SuspendedReview]()
    private var observers = [NSObjectProtocol]()
    private var wakeObserver: NSObjectProtocol?
    private var observingLibrary = false
    private var observingAvailability = false
    private var authorizing = false
    private var availabilityRetry: Task<Void, Never>?
    private var changeRecovery: Task<Void, Never>?
    private var incompleteRetry: Task<Void, Never>?
    private var incompleteAttempts = 0
    private var generation = UUID()
    private var reload: Task<Void, Never>?
    private var loading = false
    private var draining: Task<Void, Never>?
    private var drainGeneration = UUID()
    private var runHistory: CleanupHistory?
    private var runSort: LibrarySortOrder?
    private var runRevision: UUID?
    private var snapshot: (history: CleanupHistory, sort: LibrarySortOrder, revision: UUID, unavailable: Int)?
    private var library: String?
    private var observedSort: LibrarySortOrder?
    private var consecutiveChanges = 0
    private var lastActivation: TimeInterval?
    private var changingIndex = false
    private var terminating = false
    private let availabilityRetryDelay: Duration
    private let changeRecoveryDelay: Duration
    private var pressureSource: DispatchSourceMemoryPressure?
    private(set) var isStarted = false
    private(set) var run: CleanupRun?
#if DEBUG
    var debugStarted: ((CleanupRun) -> Void)?
    var debugRunCount: Int { (run == nil ? 0 : 1) + windows.values.filter { $0.run != nil }.count }
    var debugSnapshot: Bool { snapshot?.history.isCurrent() == true }
#endif
    private(set) var progress: Progress?
    private(set) var statusText: String? {
        didSet {
            if statusText != oldValue { NotificationCenter.default.post(name: Self.didChange, object: self) }
        }
    }

    init(provider: SystemLibraryProviding? = nil, providerFactory: (() -> SystemLibraryProviding)? = nil,
         index: CleanupIndex? = nil,
         enabled: @escaping @MainActor () -> Bool = { CleanupStorage.backgroundScanEnabled },
         retention: @escaping @MainActor () -> CleanupIndexRetention = { CleanupStorage.retention },
         sort: @escaping @MainActor () -> LibrarySortOrder = { CleanupBackgroundScanner.defaultSort() },
         debounce: Duration = .seconds(1),
         availabilityRetryDelay: Duration = .seconds(1),
         changeRecoveryDelay: Duration = .seconds(60)) {
        let injectedProvider = provider
        self.providerFactory = providerFactory ?? { injectedProvider ?? SystemPhotoLibrarySource.backgroundCleanup() }
        self.index = index ?? CleanupStorage.index
        self.enabled = enabled
        self.retention = retention
        self.sort = sort
        self.debounce = debounce
        self.availabilityRetryDelay = availabilityRetryDelay
        self.changeRecoveryDelay = changeRecoveryDelay
    }

    static func defaultSort(_ defaults: UserDefaults = .standard) -> LibrarySortOrder {
        let followsFinder = defaults.object(forKey: "sortFollowsFinder") as? Bool ?? (defaults.object(forKey: "sortKey") == nil)
        if followsFinder { return LibrarySortOrder() }
        let key: LibrarySortKey
        switch defaults.integer(forKey: "sortKey") {
        case -1: key = .libraryOrder
        case SortKey.captureDate.rawValue: key = .captureDate
        case SortKey.modified.rawValue: key = .modificationDate
        default: return LibrarySortOrder()
        }
        return LibrarySortOrder(key: key, reversed: defaults.bool(forKey: "sortReversed"))
    }

    var requiresExclusiveIndex: Bool { isStarted && enabled() && retention() != .disabled }
    func canMaintainSnapshot(for sort: LibrarySortOrder) -> Bool { !requiresExclusiveIndex || self.sort() == sort }

    func changeRetryDelay(for owner: CleanupWindowController) -> Duration? {
        guard requiresExclusiveIndex, !terminating, !changingIndex,
              windows[ObjectIdentifier(owner)]?.owner === owner else { return nil }
        return changeRecoveryDelay
    }

    func start(after delay: Duration = .seconds(2)) {
        guard !isStarted else { return }
        isStarted = true
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self, weak pressure] in
            guard let self, let pressure else { return }
            let state: BackgroundBudget.Pressure = pressure.data.contains(.critical) ? .critical : pressure.data.contains(.warning) ? .warning : .normal
            self.run?.receiveMemoryPressure(state)
        }
        pressure.resume()
        pressureSource = pressure
        observedSort = sort()
        let center = NotificationCenter.default
        observers = [CleanupStorage.backgroundScanDidChange, CleanupStorage.didChangeIndex, SettingsWindowController.didChange].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated { self?.settingsChanged(notification) }
            }
        }
        // Waking a Mac does not necessarily bring epicz back to the foreground.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.activated() }
        }
        if enabled(), retention() != .disabled { observeAvailabilityIfNeeded() }
        schedule(after: delay)
    }

    func activated() {
        guard isStarted, !terminating, enabled() else { return }
        // Revalidate the existing review even during the activation cooldown.
        revalidateManagedWindows()
        guard eligibility() != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastActivation, now - lastActivation < 60 {
            guard canScanInBackground, run == nil, !loading, reload == nil, changeRecovery == nil,
                  snapshot?.history.isCurrent() == false else { return }
        }
        lastActivation = now
        consecutiveChanges = 0
        if run == nil, !loading, reload == nil { schedule(after: debounce) }
    }

    func requestAuthorization() {
        guard isStarted, enabled(), retention() != .disabled, provider.permission == .unknown, !authorizing else { return }
        authorizing = true
        provider.authorize { [weak self] _ in
            guard let self else { return }
            self.authorizing = false
            self.schedule(after: .zero)
        }
    }

    func stopForIndexChange() async {
        changingIndex = true
        stopBackground()
        discardSuspended()
        let activeWindows = Array(windows.values)
        for session in activeWindows {
            guard let scan = session.run else { continue }
            session.run = nil
            session.owner?.cleanupIndexWillChange()
            queueDrain(scan, cancel: true)
        }
        await draining?.value
    }

    private func availabilityChanged() {
        guard requiresExclusiveIndex, !terminating, !changingIndex else { return }
        stopBackground()
        snapshot = nil
        revalidateManagedWindows()
        statusText = cleanupText("backgroundLibraryChanged")
        scheduleAvailabilityRecovery()
    }

    private func settingsChanged(_ notification: Notification) {
        if notification.name == SettingsWindowController.didChange {
            guard notification.userInfo?["what"] as? String == ViewerSettingsChange.sort.rawValue,
                  observedSort != sort() else { return }
            observedSort = sort()
        }
        if notification.name == CleanupStorage.didChangeIndex { changingIndex = false }
        snapshot = nil
        incompleteAttempts = 0
        consecutiveChanges = 0
        stopBackground()
        // A completed window keeps its own order. On a settings change it may
        // need to hand off the index or rearm a cancelled local-resource retry.
        if requiresExclusiveIndex, !changingIndex {
            for session in windows.values where session.managed && !session.releasedIndex {
                if let owner = session.owner, let scan = session.run, scan.finished, scan.valid, scan.historyCurrent {
                    reviewFinished(scan, owner: owner)
                }
            }
        }
        schedule(after: .zero)
    }

    private func eligibility() -> String? {
        guard isStarted, !terminating, !changingIndex else { return nil }
        guard enabled(), retention() != .disabled else {
            stopBackground()
            stopAvailabilityObservation()
            snapshot = nil
            statusText = nil
            if observingLibrary, canScanInBackground { provider.stop(); observingLibrary = false }
            return nil
        }
        guard provider.isAvailable else {
            stopBackground()
            snapshot = nil
            statusText = cleanupText("backgroundLibraryChanged")
            scheduleAvailabilityRecovery()
            return nil
        }
        guard provider.permission == .allowed, !provider.hasLimitedAccess else {
            stopBackground()
            snapshot = nil
            progress = nil
            lastActivation = nil
            statusText = cleanupText(provider.hasLimitedAccess ? "backgroundLimited" : "backgroundPermission")
            return nil
        }
        guard let identifier = provider.cleanupNamespace, !identifier.isEmpty else {
            stopBackground()
            snapshot = nil
            progress = nil
            statusText = cleanupText("backgroundLibraryChanged")
            // PhotoKit may be available before the system library has an ID.
            scheduleChangeRecovery()
            return nil
        }
        if let library, library != identifier {
            stopBackground()
            snapshot = nil
            progress = nil
            consecutiveChanges = 0
            incompleteAttempts = 0
            statusText = cleanupText("backgroundLibraryChanged")
            self.library = identifier
            // The switch may only be discovered by the previous load's callback.
            // That callback must discard its result and cannot start the new run.
            if canScanInBackground { schedule(after: debounce) }
            return identifier
        }
        library = identifier
        return identifier
    }

    private func schedule(after delay: Duration) {
        reload?.cancel()
        guard isStarted, !terminating, !changingIndex else { return }
        reload = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.reload = nil
            await self.startIfEligible()
        }
    }

    func scheduleAvailabilityRecovery() {
        guard availabilityRetry == nil, requiresExclusiveIndex, !terminating, !changingIndex else { return }
        availabilityRetry = Task { [weak self] in
            do { try await Task.sleep(for: self?.availabilityRetryDelay ?? .seconds(1)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.availabilityRetry = nil
            guard self.isStarted, !self.terminating else { return }
            guard self.provider.isAvailable else {
                self.scheduleAvailabilityRecovery()
                return
            }
            self.schedule(after: .zero)
        }
    }

    private func observeLibraryIfNeeded() {
        guard !observingLibrary else { return }
        observingLibrary = true
        provider.observe { [weak self] _ in self?.libraryChanged() }
    }

    private func startIfEligible() async {
        revalidateManagedWindows()
        guard let library = eligibility() else { return }
        observeAvailabilityIfNeeded()
        guard canScanInBackground, !loading, run == nil else { return }
        observeLibraryIfNeeded()
        let order = sort()
        if let snapshot, snapshot.sort == order, snapshot.revision == CleanupStorage.indexRevision,
           snapshot.history.isCurrent() {
            reportSnapshot(unavailable: snapshot.unavailable)
            return
        }
        discardSuspended()
        let token = generation
        await draining?.value
        guard token == generation, !Task.isCancelled, canScanInBackground, !loading, run == nil,
              eligibility() == library, sort() == order else { return }
        changeRecovery?.cancel()
        changeRecovery = nil
        incompleteRetry?.cancel()
        incompleteRetry = nil
        loading = true
        statusText = cleanupText("backgroundSyncing")
        provider.load(albumID: nil, sort: order) { [weak self] _, assets in
            guard let self, token == self.generation else { return }
            self.loading = false
            guard self.eligibility() == library, self.canScanInBackground else { return }
            guard let history = assets.cleanupHistory, history.libraryIdentifier == library,
                  !history.token.isEmpty, history.isCurrent() else {
                self.retryChange()
                return
            }
            let title = L10n.t("photoLibrary.allPhotos", "所有照片")
            let scan = CleanupRun(.photos(self.provider, assets, title, nil, false), full: false, index: self.index)
            self.follow(scan, history: history, sort: order)
#if DEBUG
            self.debugStarted?(scan)
#endif
            scan.start()
        }
    }

    private static let maxConsecutiveChanges = 5

    // The parent viewer may filter out changes outside its album. A window
    // can still own All Photos while its previous index ticket is draining.
    private func revalidateManagedWindows() {
        guard requiresExclusiveIndex, !terminating, !changingIndex else { return }
        for session in windows.values where session.managed {
            session.owner?.revalidateCleanupLibrary(accessOnly: session.releasedIndex)
        }
    }

    private func libraryChanged() {
        revalidateManagedWindows()
        guard eligibility() != nil, canScanInBackground, !loading,
              runHistory?.isCurrent() != true, snapshot?.history.isCurrent() != true else { return }
        if run != nil { retryChange() }
        else if reload == nil, consecutiveChanges < Self.maxConsecutiveChanges { schedule(after: debounce) }
    }

    private func retryChange() {
        stopBackground()
        if consecutiveChanges < Self.maxConsecutiveChanges { consecutiveChanges += 1 }
        guard consecutiveChanges < Self.maxConsecutiveChanges else {
            statusText = cleanupText("backgroundHistoryUnavailable")
            scheduleChangeRecovery()
            return
        }
        statusText = cleanupText("backgroundSyncing")
        let multiplier = 1 << max(0, consecutiveChanges - 1)
        schedule(after: debounce * multiplier)
    }

    private func scheduleChangeRecovery() {
        changeRecovery?.cancel()
        guard isStarted, !terminating, !changingIndex, enabled(), retention() != .disabled else { return }
        changeRecovery = Task { [weak self] in
            do { try await Task.sleep(for: self?.changeRecoveryDelay ?? .seconds(60)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.changeRecovery = nil
            guard self.isStarted, !self.terminating, !self.changingIndex, self.canScanInBackground else { return }
            self.consecutiveChanges = 0
            if self.run == nil, !self.loading, self.reload == nil { self.schedule(after: .zero) }
        }
    }

    private func reportSnapshot(unavailable: Int) {
        if unavailable == 0 {
            incompleteAttempts = 0
            statusText = cleanupText("backgroundReady")
        } else {
            statusText = L10n.f("cleanup.ui.unavailableCount", "无法核对 (%d)", unavailable)
            scheduleIncompleteRetry()
        }
    }

    // Local previews and originals can become readable without advancing the
    // Photos history token. Back off when they remain in iCloud or storage fails.
    private func scheduleIncompleteRetry() {
        guard incompleteRetry == nil, requiresExclusiveIndex, !terminating, !changingIndex else { return }
        let delay = changeRecoveryDelay * (1 << incompleteAttempts)
        incompleteAttempts = min(incompleteAttempts + 1, 5)
        incompleteRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.incompleteRetry = nil
            guard self.requiresExclusiveIndex, !self.changingIndex, !self.terminating else { return }
            if let session = self.windows.values.first(where: { $0.managed && !$0.releasedIndex }) {
                guard let owner = session.owner, let scan = session.run, scan.finished, !scan.stopped else { return }
                if !owner.retryIncompleteReview() { self.scheduleIncompleteRetry() }
            } else if self.canScanInBackground, self.run == nil, !self.loading {
                // Skip the in-memory shortcut once. The disk snapshot still
                // supplies all matching analyses and the last committed token.
                self.snapshot = nil
                if self.reload == nil { self.schedule(after: .zero) }
            }
        }
    }

    private func follow(_ scan: CleanupRun, history: CleanupHistory, sort: LibrarySortOrder) {
        // A window may hand back a completed scan before the deferred app startup runs.
        observeAvailabilityIfNeeded()
        observeLibraryIfNeeded()
        run = scan
        runHistory = history
        runSort = sort
        runRevision = CleanupStorage.indexRevision
        scan.pendingReview.cancel()
        scan.setBackground(true)
        scan.update = { [weak self, weak scan] _ in
            guard let self, let scan, self.run === scan else { return }
            self.recordProgress(scan)
        }
        scan.paused = false
        recordProgress(scan)
    }

    private func recordProgress(_ scan: CleanupRun) {
        progress = Progress(checked: scan.completed, total: scan.total, analyzed: scan.analyzed,
                            reused: scan.reused, changes: scan.refreshedCount)
        if scan.finished, scan.snapshotPersisted, let history = runHistory, let order = runSort, let revision = runRevision {
            snapshot = (history, order, revision, scan.unavailable)
            consecutiveChanges = 0
            reportSnapshot(unavailable: scan.unavailable)
            releaseBackground(cancel: false)
        } else if scan.stopped || scan.finished {
            guard eligibility() != nil, run === scan else { return }
            if !scan.historyCurrent {
                retryChange()
            } else {
                statusText = cleanupText("backgroundIndexUnavailable")
                releaseBackground(cancel: false)
                scheduleIncompleteRetry()
            }
        } else if let sync = scan.syncProgress {
            statusText = sync.text
        } else if let count = scan.refreshedCount {
            statusText = L10n.f("cleanup.ui.backgroundSyncingCount", "正在同步 %d 项变更", count)
        } else {
            statusText = cleanupText(scan.enumerating ? "backgroundBuilding" : "backgroundSyncing")
        }
    }

    func openWindow(_ owner: CleanupWindowController, source: CleanupSource, sort: LibrarySortOrder, full: Bool) async -> WindowAccess {
        let id = ObjectIdentifier(owner)
        let allPhotos = source.cleanupHistory
        let identifier = allPhotos?.libraryIdentifier
        if requiresExclusiveIndex,
           windows.contains(where: { $0.key != id && $0.value.owner != nil }) {
            return .busy
        }
        let sameLibrary = requiresExclusiveIndex && !full && sort == self.sort() &&
            allPhotos != nil && eligibility() == identifier
        let managed = sameLibrary && allPhotos?.isCurrent() == true
        // Keep an All Photos claim until the window closes, even if it later
        // changes to a narrower scope.
        let claimedLibrary = windows[id]?.library ?? identifier
        if sameLibrary, let scan = run, runSort == sort, runRevision == CleanupStorage.indexRevision,
           scan.valid, scan.historyCurrent, scan.namespace == source.namespace, !scan.indexFailed {
            let session = WindowSession(owner, library: claimedLibrary, sort: sort, managed: true,
                                        revision: CleanupStorage.indexRevision)
            windows[id] = session
            run = nil
            runHistory = nil
            runSort = nil
            runRevision = nil
            scan.update = nil
            scan.setBackground(false)
            session.run = scan
            return .managed(scan, snapshot: false)
        }
        let session = WindowSession(owner, library: claimedLibrary, sort: sort, managed: managed,
                                    revision: CleanupStorage.indexRevision)
        windows[id] = session
        stopBackground()
        if requiresExclusiveIndex { discardSuspended() }
        if managed {
            observeLibraryIfNeeded()
            consecutiveChanges = 0
            if statusText == cleanupText("backgroundHistoryUnavailable") ||
               statusText == cleanupText("backgroundLibraryChanged") {
                statusText = nil
            }
        }
        await draining?.value
        guard windows[id] === session, !terminating, !Task.isCancelled else { return .busy }
        let saved = snapshot?.sort == sort && snapshot?.revision == CleanupStorage.indexRevision &&
            snapshot?.history.libraryIdentifier == identifier
        return managed && requiresExclusiveIndex ? .managed(nil, snapshot: saved) : .independent
    }

    func attachWindowRun(_ scan: CleanupRun, owner: CleanupWindowController) {
        windows[ObjectIdentifier(owner)]?.run = scan
    }

    func reviewFinished(_ scan: CleanupRun, owner: CleanupWindowController) {
        guard let session = windows[ObjectIdentifier(owner)], session.run === scan else { return }
        guard session.managed, session.sort == sort() else { releaseWindowIndex(owner); return }
        guard requiresExclusiveIndex, !changingIndex else { return }
        if scan.snapshotPersisted { reportSnapshot(unavailable: scan.unavailable) }
        else {
            statusText = cleanupText("backgroundIndexUnavailable")
            scheduleIncompleteRetry()
        }
    }

    // Finished independent reviews keep their window reservation, but can
    // release the index until the user requests another scan.
    func releaseWindowIndex(_ owner: CleanupWindowController) {
        guard let session = windows[ObjectIdentifier(owner)], !session.releasedIndex,
              !session.managed || (session.sort != sort() && session.run?.finished == true) else { return }
        if let scan = session.run {
            guard scan.finished || scan.stopped else { return }
            session.run = nil
            // Keep the update callback for pending review checks after completion.
            if !scan.finished { queueDrain(scan, cancel: false) }
            if scan.isFullVerification { snapshot = nil }
        }
        session.releasedIndex = true
        if canScanInBackground && requiresExclusiveIndex { schedule(after: debounce) }
    }

    func drainWindowRun(_ owner: CleanupWindowController) async {
        if let session = windows[ObjectIdentifier(owner)], let scan = session.run {
            session.run = nil
            queueDrain(scan, cancel: true)
        }
        await draining?.value
    }

    func closeWindow(_ owner: CleanupWindowController, returning scan: CleanupRun?, suspended review: CleanupLibraryReview? = nil) {
        guard let session = windows.removeValue(forKey: ObjectIdentifier(owner)) else { return }
        if let review, !requiresExclusiveIndex {
            suspended.removeAll { $0.review == nil || $0.review === review }
            suspended.append(SuspendedReview(review: review))
        } else if windows.isEmpty, session.managed, let scan, session.run === scan,
                  let history = scan.source.cleanupHistory, eligibility() == history.libraryIdentifier,
                  session.sort == sort(), session.revision == CleanupStorage.indexRevision,
                  scan.valid, scan.historyCurrent, !scan.stopped, !scan.isFullVerification, !scan.indexFailed {
            follow(scan, history: history, sort: session.sort)
            return
        } else if let scan = session.run {
            queueDrain(scan, cancel: true)
        }
        if canScanInBackground, run == nil, !loading {
            consecutiveChanges = 0
            schedule(after: debounce)
        }
    }

    private func discardSuspended() {
        for holder in suspended {
            if let scan = holder.review?.discard() { queueDrain(scan, cancel: false) }
        }
        suspended.removeAll()
    }

    private func stopBackground() {
        generation = UUID()
        reload?.cancel()
        reload = nil
        availabilityRetry?.cancel()
        availabilityRetry = nil
        changeRecovery?.cancel()
        changeRecovery = nil
        incompleteRetry?.cancel()
        incompleteRetry = nil
        loading = false
        releaseBackground(cancel: true)
    }

    private func observeAvailabilityIfNeeded() {
        guard !observingAvailability else { return }
        observingAvailability = true
        provider.observeAvailability { [weak self] in
            Task { @MainActor in self?.availabilityChanged() }
        }
    }

    private func stopAvailabilityObservation() {
        guard observingAvailability else { return }
        provider.stopAvailabilityObservation()
        observingAvailability = false
    }

    private func releaseBackground(cancel: Bool) {
        if let run { queueDrain(run, cancel: cancel) }
        run = nil
        runHistory = nil
        runSort = nil
        runRevision = nil
    }

    private func queueDrain(_ scan: CleanupRun, cancel: Bool) {
        scan.update = nil
        if cancel { scan.cancel() }
        let previous = draining, token = UUID()
        drainGeneration = token
        draining = Task { [weak self] in
            await previous?.value
            await scan.waitForCompletion()
            if self?.drainGeneration == token { self?.draining = nil }
        }
    }

    /// Call only after write and draft guards have agreed to quit.
    func finishBeforeTermination(timeout: Duration = .seconds(2.5), reply: @escaping () -> Void) -> Bool {
        guard isStarted else { return false }
        terminating = true
        stopBackground()
        discardSuspended()
        for session in windows.values {
            if let scan = session.run { queueDrain(scan, cancel: true) }
        }
        windows.removeAll()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        stopAvailabilityObservation()
        if observingLibrary { provider.stop() }
        guard let draining else { return false }
        var answered = false
        func finish() {
            guard !answered else { return }
            answered = true
            reply()
        }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            finish()
        }
        Task {
            await draining.value
            deadline.cancel()
            finish()
        }
        return true
    }

    deinit { pressureSource?.cancel() }
}

extension CleanupSource {
    fileprivate var cleanupHistory: CleanupHistory? {
        guard case let .photos(provider, assets, _, nil, false) = self,
              provider.permission == .allowed, !provider.hasLimitedAccess,
              let history = assets.cleanupHistory, history.scope == "all" || history.scope.hasPrefix("all:") else { return nil }
        return history
    }
}
