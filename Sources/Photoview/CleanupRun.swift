import AppKit
import CleanupCore
import OSLog
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

/// Owned by one viewer snapshot. Only the original scope can resume directly.
/// A new snapshot rebuilds groups from versioned entries, never from a count.
@MainActor final class CleanupLibraryReview {
    private(set) var source: CleanupSource
    let index: CleanupIndex?
    private var saved: CleanupRun?
    private var manuallyPaused = false
    private(set) var entire = false
    private(set) var full = false
    private var expiry: Task<Void, Never>?
    var canResume: Bool { saved?.canResume == true }

    init(source: CleanupSource, index: CleanupIndex? = nil) {
        self.source = source
        self.index = index
    }

    func suspend(_ run: CleanupRun, entire: Bool = false, full: Bool = false) {
        discard()
        guard run.canResume else { run.cancel(); return }
        // Compare the browser with the refreshed album/search on activation.
        // A whole-library scan still needs that original scope as a way back.
        if !entire { source = run.source }
        self.entire = entire
        self.full = full
        run.update = nil
        run.pendingReview.cancel()
        manuallyPaused = run.paused
        if !run.finished { run.paused = true }
        saved = run
        // Bound the lifetime of the large in-memory visual search tables.
        expiry = Task { [weak self, weak run] in
            do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            guard self?.saved === run else { return }
            self?.discard()
        }
    }

    func take() -> CleanupRun? {
        expiry?.cancel()
        expiry = nil
        defer { saved = nil }
        guard let saved, saved.canResume else { saved?.cancel(); return nil }
        saved.paused = manuallyPaused && !saved.finished
        return saved
    }

    @discardableResult func discard() -> CleanupRun? {
        expiry?.cancel()
        expiry = nil
        let run = saved
        saved = nil
        run?.cancel()
        return run
    }
}

@MainActor final class CleanupRun {
    let source: CleanupSource
    let namespace: String?
    private var engine: CleanupVisualEngine?
    private var visualEngine: CleanupVisualEngine {
        if let engine { return engine }
        let engine = CleanupVisualEngine()
        self.engine = engine
        return engine
    }
#if DEBUG
    var debugEvent: ((String) -> Void)?
    var debugScaleFeatures: CleanupFeatures?
    private weak var incrementalEngine: CleanupVisualEngine?
    private var committing = 0
    var debugPending: Int { pending.count + committing }
    var debugVisual: (features: Int, archiveBytes: Int64) {
        (incrementalEngine ?? engine)?.diagnostics.withLock { $0 } ?? (features: 0, archiveBytes: Int64(0))
    }
#endif
    private(set) var session: CleanupScanSession
    private(set) var total = 0
    private(set) var order = [String]()
    private(set) var photos = [String: CleanupPhoto]()
    // A card preview must account for retained owners outside its group without scanning the library.
    private(set) var companionOwners = [String: [String]]()
    private(set) var matches = [CleanupMatch]()
    private(set) var missing = Set<String>()
    private(set) var finished = false
    private(set) var stopped = false
    private var pauseWaiters = [CheckedContinuation<Void, Never>]()
    var paused = false {
        didSet {
            if paused { saveCompleted() }
            wake()
            updateActivity()
        }
    }
    private func wake() {
        budgetTimer?.cancel()
        budgetTimer = nil
        for waiter in pauseWaiters { waiter.resume() }
        pauseWaiters.removeAll(keepingCapacity: true)
    }
    private var activity: NSObjectProtocol?
    private var background = false
    private var backgroundBudget = BackgroundBudget()
    private var budgetTimer: Task<Void, Never>?
    var budgetNow: () -> Double = { ProcessInfo.processInfo.systemUptime }
    func setBackground(_ value: Bool) {
        guard background != value else { return }
        background = value
        wake()
        updateActivity()
    }

    func receiveMemoryPressure(_ pressure: BackgroundBudget.Pressure) {
        backgroundBudget.receive(pressure, at: budgetNow())
        wake()
    }

    private func waitForBackgroundBudget() async -> Bool {
        var throttleStart: Double?
        while !Task.isCancelled && !stopped {
            let now = budgetNow()
            let deadline: Double?
            switch backgroundBudget.delay(at: now, background: background, paused: paused) {
            case .run: return true
            case .slow(let milliseconds):
                let start = throttleStart ?? now
                throttleStart = start
                let due = start + Double(milliseconds) / 1000
                if now >= due { return true }
                deadline = due
            case .hold:
                throttleStart = nil
                deadline = paused ? nil : backgroundBudget.recoveryDeadline(at: now)
            }
            // Only the serial scan consumer enters this gate. cancel(), pressure
            // changes and handoff all disarm the same one-shot timer via wake().
            await withCheckedContinuation { waiter in
                pauseWaiters.append(waiter)
                if let deadline {
                    budgetTimer = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(deadline - now)) } catch { return }
                        guard !Task.isCancelled else { return }
                        self?.wake()
                    }
                }
            }
        }
        return false
    }

    private var activeSince: TimeInterval?
    private var elapsed: TimeInterval = 0
    var elapsedSeconds: Int {
        Int(elapsed + (activeSince.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0))
    }

    private func updateActivity() {
        if paused || stopped || finished || task == nil {
            if let activeSince { elapsed += ProcessInfo.processInfo.systemUptime - activeSince }
            activeSince = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
        } else {
            if activeSince == nil { activeSince = ProcessInfo.processInfo.systemUptime }
            if background, let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            } else if !background && activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                reason: "Review local photos for cleanup")
            }
        }
    }
    var update: ((Bool) -> Void)?
    private var task: Task<Void, Never>?
    private var lastUpdate = Date.distantPast
    private var pending = [CleanupIndex.Entry]()
    // A candidate can be in the session while its original or comparisons are still pending.
    private(set) var completed = 0
    private(set) var verified = 0
    private(set) var unavailable = 0
    private var saving: Task<Void, Never>?
    private let full: Bool
    private let maintainSnapshot: Bool
    var isFullVerification: Bool { full }
    var isExecuting: Bool { task != nil }
    private(set) var snapshotPersisted = false
    // A prefetch can outlive a settings change. Never put its payload into a
    // replacement index, or let an old failure invalidate a newer ticket.
    private final class Lease: Sendable {
        let ticket: CleanupIndex.Ticket
        let revision: UUID

        init(_ ticket: CleanupIndex.Ticket, revision: UUID) {
            self.ticket = ticket
            self.revision = revision
        }
    }
    private var lease: Lease?
    private let index: CleanupIndex
    private let persist: Bool
    private var indexNamespace: String?
    private var activeLease: Lease? {
        guard let lease, lease.ticket.persistent, !indexFailed,
              lease.revision == CleanupStorage.indexRevision else { return nil }
        return lease
    }
    var canResume: Bool { activeLease != nil && valid && historyCurrent }
    let pendingReview = CleanupPendingReview()
    func photoForReview(_ id: String) -> CleanupPhoto? { photos[id] ?? pendingReview.photos[id] }
    private(set) var restoring = false
    private(set) var refreshedCount: Int?
    // Snapshot counts describe the preview. Each subsequent pass has its own workload.
    struct SyncProgress {
        enum Phase: String { case syncChanges, syncOriginals, syncPreparing, syncVisual, syncSaving }
        let phase: Phase
        let completed: Int
        let total: Int
        var text: String {
            let title = cleanupText(phase.rawValue)
            return total > 0 ? "\(title) \(completed) / \(total)" : title
        }
    }
    private(set) var syncProgress: SyncProgress?

    private func reportSync(_ phase: SyncProgress.Phase, _ completed: Int = 0, _ total: Int = 0, preview: Bool = false) {
        guard !stopped else { return }
        let changed = syncProgress?.phase != phase
        syncProgress = SyncProgress(phase: phase, completed: completed, total: total)
        if preview || changed || (total > 0 && completed == total) || Date().timeIntervalSince(lastUpdate) >= 0.25 {
            lastUpdate = Date()
            update?(preview)
        }
    }
    private(set) var rebuilding = false
    private(set) var enumerating = false
    private(set) var restored = 0
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "epicz", category: "Cleanup")
    func logProgress(_ reason: String) {
        let mode = refreshedCount != nil ? "snapshot" : rebuilding ? "rebuild" : full ? "verify" : "scan"
        Self.log.info("\(reason, privacy: .public) mode=\(mode, privacy: .public) checked=\(self.completed) restored=\(self.restored) reused=\(self.reused) analyzed=\(self.analyzed) unavailable=\(self.unavailable)")
    }
    private var capture: CleanupSavedLibrary?
    private let history: CleanupHistory?
    var historyCurrent: Bool {
        guard let history else { return true }
        guard case let .photos(provider, assets, _, _, _) = source, provider.isAvailable, !provider.hasLimitedAccess,
              let live = assets.cleanupHistory, live.token == history.token, live.scope == history.scope,
              live.libraryIdentifier == history.libraryIdentifier, namespace == "photos:" + history.libraryIdentifier else { return false }
        return live.isCurrent()
    }
    var indexDisabled: Bool {
        guard let lease, lease.revision == CleanupStorage.indexRevision else { return CleanupStorage.retention == .disabled }
        return !lease.ticket.persistent && !lease.ticket.unavailable
    }
    private(set) var indexFailed = false
    private(set) var analyzed = 0
    private(set) var reused = 0
    private var scope: String { history?.scope ?? (source.title + (source.album?.id ?? "") + ":\(total)") }
    private var accessible: Bool {
        !stopped && (source.provider?.permission ?? .allowed) == .allowed &&
            (source.provider?.isAvailable ?? true)
    }
    var valid: Bool { accessible && source.namespace == namespace }

    init(_ source: CleanupSource, full: Bool, index: CleanupIndex? = nil, maintainSnapshot: Bool = true) {
        self.source = source
        self.maintainSnapshot = maintainSnapshot
        self.index = index ?? CleanupStorage.index
        namespace = source.namespace
        if case let .photos(_, assets, _, nil, false) = source { history = assets.cleanupHistory }
        else { history = nil }
        self.persist = namespace != nil && (index != nil || !QuietTest.on)
        self.full = full
        session = CleanupScanSession(fullVerification: full)
        total = source.scanCount
    }

    func cancel() {
        pendingReview.cancel()
        saveCompleted()
        stopped = true
        syncProgress = nil
        wake()
        updateActivity()
        task?.cancel()
        update = nil
    }

    func waitForCompletion() async {
        await task?.value
        await saving?.value
    }

    func start(rechecking: Bool = false) {
        rebuilding = rechecking
        task = Task(priority: background ? .background : .utility) {
            defer { task = nil; updateActivity() }
            if persist {
                switch source {
                case let .folder(folder):
                    if let url = folder.folderURL { indexNamespace = await CleanupSource.folderIndexNamespace(url) }
                case .photos: indexNamespace = namespace
                }
                await refreshIndex()
            }
            if historyCurrent, !background || activeLease != nil { await scanLibraryOrEnumerate() }
            if await ready() { saveCompleted() }
            await saving?.value
            if await ready() { await refreshIndex() }
            if let lease { await index.end(lease.ticket) }
            syncProgress = nil
            if await ready(), valid, historyCurrent, !background || snapshotPersisted {
                restoring = false
                finished = true
                logProgress("finished")
                engine = nil
                update?(true)
            } else if !stopped {
                stopped = true
                update?(true)
            }
        }
        updateActivity()
    }

    // Only the ordered consumer opens tickets. Loads and saves report revocation
    // here, even if Settings has not published the new revision yet.
    private func refreshIndex() async {
        guard let indexNamespace, lease?.revision != CleanupStorage.indexRevision else { return }
        await saving?.value
        if let lease { await index.end(lease.ticket) }
        pending.removeAll(keepingCapacity: true)
        guard await ready(), valid else { return }
        let revision = CleanupStorage.indexRevision
        let ticket = await index.begin(namespace: indexNamespace)
        lease = Lease(ticket, revision: revision)
        indexFailed = ticket.unavailable
    }

    private func handleIndexError(_ error: Error, for lease: Lease) {
        guard self.lease === lease else { return }
        if case CleanupIndex.Failure.invalidated = error { self.lease = nil }
        else { indexFailed = true }
        pending.removeAll(keepingCapacity: true)
    }

    private nonisolated func load(id: String, version: String, lease: Lease) async -> Data? {
        do { return try await index.load(id: id, version: version, ticket: lease.ticket) }
        catch { await handleIndexError(error, for: lease); return nil }
    }

    private func ready() async -> Bool {
        while paused && accessible && !Task.isCancelled {
            await withCheckedContinuation { pauseWaiters.append($0) }
        }
        return accessible && !Task.isCancelled && (!background || (!indexFailed && source.provider?.hasLimitedAccess == false))
    }

    private func enumerate() async {
        guard await ready(), valid else { return }
        enumerating = true
        // Revoke any preview before walking the new scope, even an empty one.
        if history != nil { update?(false) }
        let input: (Int) -> Input
        let workers: Int
        var videos = Set<URL>()
        switch source {
        case let .folder(folder):
            let units = folder.cleanupUnits()
            total = units.count
            videos = Set(folder.items.map(\.url).filter(Video.isVideo))
            let known = folder.knownPhotoFiles
            workers = await CleanupSource.workerCount(for: folder.folderURL)
            let inventory = await Task.detached { CleanupFolderResources.Inventory(knownPhotoFiles: known) }.value
            input = { .folder(units[$0], inventory) }
        case let .photos(_, assets, _, _, _):
            var items = [LibraryImageItem]()
            for i in 0..<assets.count {
                if i.isMultiple(of: 128) { await Task.yield(); guard await ready() else { return } }
                let item = assets.item(at: i)
                if capture != nil, let namespace {
                    let id = namespace + ":" + item.id
                    capture?.ids.append(id)
                    if item.isVideo { capture?.videoIDs.insert(id) }
                }
                if item.isVideo { session.skipVideo() } else { items.append(item) }
            }
            if let history, history.dateSort != nil, let namespace {
                history.orderTies(&items)
                if capture != nil { capture?.orderPhotos(items, prefix: namespace + ":") }
            }
            total = items.count
            workers = await CleanupSource.workerCount(for: nil)
            input = { .asset(items[$0]) }
        }

        // Bound the entire window, including completed results waiting behind a
        // slow read. Only this consumer mutates the session or the visual index.
        let count = total
        await withTaskGroup(of: (Int, Prepared?).self) { group in
            defer { group.cancelAll() }
            var next = 0, scheduled = 0
            var buffered = [Int: Prepared?]()
            while next < count {
                guard await ready() else { return }
                await refreshIndex()
                guard await ready() else { return }
                // Keep the opening Photos requests serial for immediate close /
                // resume. Never request past a batch that may pause in update().
                let width = background || (source.provider != nil && next < 3) ? 1 : workers
                let remaining = CleanupScanSession.batchSize - completed % CleanupScanSession.batchSize
                let limit = min(count, next + min(remaining, width))
                while scheduled < limit {
                    guard await waitForBackgroundBudget() else { return }
                    let offset = scheduled, item = input(offset), lease = activeLease
                    group.addTask { [self] in (offset, await prepare(item, lease: lease)) }
                    scheduled += 1
                }
                while buffered[next] == nil {
                    guard let (offset, result) = await group.next(), await ready() else { return }
                    buffered.updateValue(result, forKey: offset)
                }
                if let prepared = buffered.removeValue(forKey: next) ?? nil {
                    if photos[prepared.photo.id] == nil {
                        videos.subtract(prepared.photo.file?.urls ?? [])
                        await process(prepared)
                    } else { total -= 1 }
                } else {
                    let id: String
                    switch input(next) {
                    case let .folder(unit, _): id = unit.primary.absoluteString
                    case let .asset(item): id = (namespace ?? "photos") + ":" + item.id
                    }
                    missing.insert(id)
                    for target in session.append(id: id, candidate: nil) { session.verify(id: target, digest: nil) }
                    await publish()
                }
                next += 1
            }
        }
        for _ in videos { session.skipVideo() }
    }

    private enum Input {
        case folder(CleanupUnit, CleanupFolderResources.Inventory)
        case asset(LibraryImageItem)
    }

    private struct Prepared {
        let photo: CleanupPhoto
        let candidate: String?
        let version: String
        let features: CleanupFeatures?
        let cacheHit: Bool
        let lease: Lease?
    }

    func readAsset(_ item: LibraryImageItem, respectPause: Bool = true, includeName: Bool = true) async -> (CleanupPhoto, String?)? {
        guard let provider = source.provider, accessible else { return nil }
        if respectPause, !(await ready()) { return nil }
        let (bucket, name) = await provider.reviewMetadata(for: item, includeName: includeName)
        if respectPause, !(await ready()) { return nil }
        guard accessible, !Task.isCancelled else { return nil }
        let stamp = item.modificationDate.map { String($0.timeIntervalSinceReferenceDate) } ?? UUID().uuidString
        let version = "\(stamp)/\(item.pixelSize)/\(item.hasAdjustments)/\(item.isLivePhoto)/\(bucket ?? "?")"
        let key = CleanupKey(id: (namespace ?? "session") + ":" + item.id, version: version)
        let photo = CleanupPhoto(key: key, file: nil, unit: nil, asset: item, name: name ?? item.id,
                                 pixels: item.pixelSize, date: item.captureDate)
        return (photo, bucket)
    }

    private func analysisImage(_ photo: CleanupPhoto) async -> CGImage? {
        guard await ready() else { return nil }
        return await photo.image(Int(CleanupScanner.analysisMaxPixel), provider: source.provider)
    }

    private nonisolated func prepare(_ input: Input, lease: Lease?) async -> Prepared? {
        let photo: CleanupPhoto, candidate: String?
        switch input {
        case let .folder(unit, inventory):
            guard !Task.isCancelled, let file = await CleanupPhoto.read(unit, inventory: inventory) else { return nil }
            photo = file
            candidate = file.file?.candidate
        case let .asset(item):
            guard let asset = await readAsset(item) else { return nil }
            (photo, candidate) = asset
        }
        let version = Self.featureVersion(photo)
        var features: CleanupFeatures?
        if let lease, let data = await load(id: photo.id, version: version, lease: lease) {
            features = try? PropertyListDecoder().decode(CleanupFeatures.self, from: data)
        }
        let cacheHit = features != nil
#if DEBUG
        if !cacheHit { features = await debugScaleFeatures }
#endif
        if features == nil, let image = await analysisImage(photo) {
            guard await ready() else { return nil }
            features = await CleanupFeatures.analyze(image)
        }
        return Prepared(photo: photo, candidate: candidate, version: version, features: features, cacheHit: cacheHit, lease: lease)
    }

    private nonisolated static func featureVersion(_ photo: CleanupPhoto) -> String {
        "v2-\(CleanupScanner.metricsVersion)-\(CleanupScanner.printRevision)-" + photo.key.version
    }

    private func describe(_ prepared: Prepared) -> (CleanupPhoto, String?) {
        var photo = prepared.photo
        if let features = prepared.features {
            photo.quality = CleanupResult.quality(features.metrics)
            photo.blurry = CleanupResult.isBlurry(features.metrics)
            photo.closed = !features.metrics.closedFaces.isEmpty
        }
        var bucket = prepared.candidate
        if photo.asset != nil, let candidate = prepared.candidate, let preview = prepared.features?.signature?.previewKey {
            bucket = candidate + "|" + preview
        }
        return (photo, bucket)
    }

    private func process(_ prepared: Prepared) async {
        guard await ready() else { return }
        let (photo, bucket) = describe(prepared)
        let id = photo.id, version = prepared.version, features = prepared.features
        let lease = prepared.lease
        if features == nil || (bucket == nil && !full) { missing.insert(id) }
        photos[id] = photo
        order.append(id)
        for resource in photo.file?.companionIDs ?? [] { companionOwners[resource, default: []].append(id) }
        if capture != nil, let asset = photo.asset {
            capture?.entries[id] = .init(photo, asset: asset, bucket: bucket, features: features)
        }
        var entries = [CleanupIndex.Entry]()
        for target in session.append(id: id, candidate: bucket) {
            guard await ready(), let prior = photos[target] else { return }
            let digest: String?
            let hashID = "sha256:" + target
            if let asset = prior.asset, let provider = source.provider {
                var saved: String?
                if let lease, activeLease === lease,
                   let cached = await load(id: hashID, version: prior.key.version, lease: lease),
                   cached.count == 64, let value = String(data: cached, encoding: .utf8), value.allSatisfy(\.isHexDigit) {
                    saved = value
                }
                if !full, let saved { digest = saved }
                else {
                    guard await ready() else { return }
                    digest = await provider.reviewIdentity(for: asset)?.stableDigest
                    if let lease, activeLease === lease, digest != saved, !Task.isCancelled {
                        entries.append(.init(id: hashID, version: prior.key.version, data: Data((digest ?? "").utf8),
                                             invalidatesSnapshot: full && saved != nil))
                    }
                }
            } else { digest = await prior.fileDigest() }
            guard await ready() else { return }
            session.verify(id: target, digest: digest)
            photos[target]?.digest = digest
            capture?.entries[target]?.digest = digest
            if let digest { await visualEngine.markVerified(id: target, digest: digest) }
            else { missing.insert(target) }
        }
        if let features {
            let result = await visualEngine.insert(id: id, version: version, features: features, date: photo.date, pixels: photo.pixels,
                                            digest: photos[id]?.digest, favorite: photo.asset?.isFavorite ?? false,
                                            rating: photo.asset?.nativeRating ?? 0) { [weak self] id, size in
                guard let self, await self.ready() else { return nil }
                return await self.photos[id]?.image(size, provider: self.source.provider)
            }
            guard await ready() else { return }
            matches += result.matches
            capture?.entries[id]?.retryPair = result.retry
            if let lease, activeLease === lease, !prepared.cacheHit || !result.comparisons.isEmpty,
               let entry = await features.entry(id: id, version: version, adding: result.comparisons) {
                entries.append(entry)
            }
        }
        guard await ready() else { return }
        if prepared.cacheHit { reused += 1 }
        else if features != nil { analyzed += 1 }
        if let lease, activeLease === lease { pending += entries }
        await publish()
    }

    private func publish() async {
        completed = session.checked
        verified = session.verified
        unavailable = missing.count
#if DEBUG
        if completed == 1 { debugEvent?("firstItem") }
        if session.batchComplete || completed == total { debugEvent?("batchEnd") }
#endif
        if session.batchComplete || pending.count >= 64 {
            saveCompleted()
            await saving?.value
            guard await ready() else { return }
        }
        if session.batchComplete || Date().timeIntervalSince(lastUpdate) > 0.25 {
            guard valid else { update?(false); cancel(); return }
            lastUpdate = Date()
            update?(session.batchComplete)
        }
    }

    // A cancellation can arrive between appending a candidate and finishing its
    // comparisons. Only commit complete entries, outside the cancelled scan task.
    private func saveCompleted() {
        guard let lease = activeLease, !pending.isEmpty, valid else { return }
        let entries = pending, checkpoint = completed, scope = self.scope
        pending.removeAll(keepingCapacity: true)
        let previous = saving
#if DEBUG
        committing += entries.count
#endif
        saving = Task { [weak self, index] in
#if DEBUG
            defer { self?.committing -= entries.count }
#endif
            await previous?.value
            do { try await index.commit(entries, scope: scope, checkpoint: checkpoint, ticket: lease.ticket) }
            catch { self?.handleIndexError(error, for: lease) }
        }
    }
}

extension CleanupRun {
    private func scanLibraryOrEnumerate() async {
        guard maintainSnapshot, !full, let history, let namespace,
              case let .photos(_, assets, _, _, _) = source else { return await enumerate() }
        guard let lease = activeLease else {
            logProgress(indexFailed ? "index-unavailable" : "index-disabled")
            return await enumerate()
        }
        let scope = "cleanup-1/\(CleanupScanner.metricsVersion)/\(CleanupScanner.printRevision)/\(history.scope)"
        let previous: CleanupSnapshot?
#if DEBUG
        debugEvent?("snapshotReadStart")
#endif
        do { previous = try await index.snapshot(ticket: lease.ticket) }
        catch { handleIndexError(error, for: lease); rebuilding = true; logProgress("snapshot-read-failed"); return await enumerate() }
#if DEBUG
        debugEvent?("snapshotReadEnd")
#endif
        let prefix = namespace + ":"
        let next: CleanupSavedLibrary
        var reusedContents: Data?
        if let previous, previous.scope == scope,
           let delta = await history.delta(previous.token),
           let saved = await CleanupSavedLibrary.decode(previous.contents, prefix: prefix),
           let updated = await synchronize(saved, delta: delta, assets: assets, prefix: prefix, lease: lease) {
            rebuilding = false
            // A warm read must not dirty SQLite or copy the original payload.
            if !restoring && previous.token == history.token {
                snapshotPersisted = true
                return
            }
            next = updated
            if !restoring { reusedContents = previous.contents }
            reportSync(.syncSaving)
        } else {
            syncProgress = nil
            guard await ready(), valid, historyCurrent else { return }
            if restoring {
                session = CleanupScanSession()
                photos = [:]; order = []; missing = []; matches = []
                completed = 0; verified = 0; unavailable = 0; reused = 0; analyzed = 0
                restoring = false
                restored = 0
            }
            refreshedCount = nil
            rebuilding = true
            logProgress(previous == nil ? "no-snapshot" : "snapshot-incompatible")
            capture = activeLease === lease ? CleanupSavedLibrary() : nil
            await enumerate()
            defer { capture = nil }
            guard await ready(), var saved = capture, saved.ids.count == assets.count,
                  saved.entries.count == total, completed == total else { logProgress("snapshot-incomplete"); return }
            saved.matches = matches
            next = saved
        }
        saveCompleted()
        await saving?.value
        guard activeLease === lease, await ready(), valid, historyCurrent else { logProgress("snapshot-invalidated"); return }
        do {
#if DEBUG
            debugEvent?("snapshotWriteStart")
#endif
            let data: Data
            if let reusedContents {
                data = reusedContents
            } else {
                data = try await next.encoded()
            }
#if DEBUG
            debugEvent?("snapshotEncoded")
#endif
            guard await ready(), activeLease === lease, valid, historyCurrent else { logProgress("snapshot-invalidated"); return }
            let snapshot = CleanupSnapshot(scope: scope, token: history.token, contents: data)
            snapshotPersisted = try await index.publish(snapshot, replacing: previous, ticket: lease.ticket)
#if DEBUG
            debugEvent?("snapshotWriteEnd")
#endif
            logProgress(snapshotPersisted ? "snapshot-saved" : "newer-snapshot-present")
        } catch { if !Task.isCancelled { logProgress("snapshot-write-failed"); handleIndexError(error, for: lease) } }
    }

    private func adopt(_ result: CleanupSavedLibrary.Result, matches: [CleanupMatch]) {
        photos = result.photos
        order = result.order
        session = result.session
        missing = result.missing
        self.matches = matches
        // A preview excludes pending changes. Keep the current library's photo total.
        completed = order.count
        verified = session.verified
        unavailable = missing.count
        restored = max(0, result.analyzedCount - analyzed - reused)
    }

    private func project(_ saved: CleanupSavedLibrary, excluding ids: Set<String> = []) async -> CleanupSavedLibrary.Result {
#if DEBUG
        debugEvent?("snapshotProject")
#endif
        return await saved.project(excluding: ids)
    }

    private func synchronize(_ saved: CleanupSavedLibrary, delta: CleanupDelta, assets: LibraryAssets,
                             prefix: String, lease: Lease) async -> CleanupSavedLibrary? {
        guard await ready(), valid, historyCurrent, activeLease === lease else { return nil }
        let changed = delta.touched
        var changes = changed
        for entry in saved.entries.values where !entry.analyzed || entry.bucket == nil || entry.asset.modificationDate == nil {
            changes.insert(entry.asset.id)
        }
        let removal = changes.count == changed.count && saved.canRemoveOnly(delta, prefix: prefix, count: assets.count)
        let positions = changes.isEmpty || removal ? [:] : assets.positions(of: Array(changes))
        let touched = Set(changes.map { prefix + $0 })
        let remaining = saved.ids.filter { !touched.contains($0) }
        guard remaining.count + positions.count == assets.count, Set(positions.values).count == positions.count,
              positions.allSatisfy({ (0..<assets.count).contains($0.key) && changes.contains($0.value) }) else { return nil }
        let before = await project(saved)
        guard await ready(), valid, historyCurrent, activeLease === lease else { return nil }
        let nextIDs: [String]
        if positions.isEmpty {
            nextIDs = remaining
        } else {
            var unchanged = remaining.makeIterator()
            nextIDs = (0..<assets.count).compactMap { i in positions[i].map { prefix + $0 } ?? unchanged.next() }
        }
        let sortedPositions = positions.keys.sorted()
        // PhotoKit persistent change updates often fire for internal metadata (face/scene
        // analysis, Memories, iCloud sync) that leaves every Cleanup-visible field untouched.
        // Skip those no-op updates before fetching PHAssetResource or dirtying visual buckets.
        // Pending digests and retryPair entries are still added to `dirty` below so originals
        // and deferred pair verifications continue to retry without re-reading asset metadata.
        var skippedUpdates = Set<String>()
        var pendingItems: [(position: Int, raw: String, item: LibraryImageItem)]?
        if delta.exactCategories, !sortedPositions.isEmpty {
            var active = [(position: Int, raw: String, item: LibraryImageItem)]()
            for (offset, position) in sortedPositions.enumerated() {
                if offset.isMultiple(of: 128) {
                    await Task.yield()
                    guard await ready(), activeLease === lease else { return nil }
                }
                guard let raw = positions[position] else { return nil }
                let item = assets.item(at: position)
                let id = prefix + raw
                let pureUpdate = item.id == raw && !delta.inserted.contains(raw) && !delta.deleted.contains(raw)
                if pureUpdate {
                    if item.isVideo, saved.videoIDs.contains(id) {
                        skippedUpdates.insert(raw)
                        continue
                    }
                    if !item.isVideo, let entry = saved.entries[id],
                       entry.analyzed, entry.bucket != nil, entry.asset.modificationDate != nil,
                       entry.asset == item {
                        skippedUpdates.insert(raw)
                        continue
                    }
                }
                active.append((position, raw, item))
            }
            pendingItems = active
        }
        let effectiveChanges = skippedUpdates.isEmpty ? changes : changes.subtracting(skippedUpdates)
        let changeDirty = Set(effectiveChanges.map { prefix + $0 })
        var retryPairs = Set<String>()
        for (id, entry) in saved.entries where entry.retryPair { retryPairs.insert(id) }
        var dirty = changeDirty.union(retryPairs)
        dirty.formUnion(before.needsDigest)
        refreshedCount = skippedUpdates.isEmpty ? changed.count : changed.subtracting(skippedUpdates).count
        if dirty.isEmpty && nextIDs == saved.ids {
            adopt(before, matches: saved.matches)
            return saved
        }

        // Exclude edited, hidden and removed assets before exposing any prior
        // group. This preview cannot authorize a review decision or deletion.
        let preview = await project(saved, excluding: dirty)
        guard await ready(), valid, historyCurrent, activeLease === lease else { return nil }
        restoring = true
        adopt(preview, matches: saved.matches.filter { !dirty.contains($0.a) && !dirty.contains($0.b) })
#if DEBUG
        debugEvent?("snapshotPreview")
#endif
        let workCount = pendingItems?.count ?? sortedPositions.count
        reportSync(workCount == 0 ? .syncPreparing : .syncChanges, 0, workCount, preview: true)

        var next = saved
        next.ids = nextIDs
        for raw in effectiveChanges {
            next.entries.removeValue(forKey: prefix + raw)
            next.videoIDs.remove(prefix + raw)
        }
        // Feature prints are large. Flush bounded batches and read them back
        // by version only if a query actually needs the print.
        for offset in 0..<workCount {
            guard await ready(), activeLease === lease else { return nil }
            let item: LibraryImageItem
            let expectedID: String
            if let pendingItems {
                (_, expectedID, item) = pendingItems[offset]
            } else {
                let position = sortedPositions[offset]
                guard let raw = positions[position] else { return nil }
                expectedID = raw
                item = assets.item(at: position)
            }
            guard item.id == expectedID else { return nil }
            if item.isVideo {
                next.videoIDs.insert(prefix + item.id)
                reportSync(.syncChanges, offset + 1, workCount)
                continue
            }
            guard await waitForBackgroundBudget(), await ready(), activeLease === lease,
                  let input = await prepare(.asset(item), lease: lease), await ready() else { return nil }
            let (photo, bucket) = describe(input)
            next.entries[photo.id] = .init(photo, asset: item, bucket: bucket, features: input.features)
            if input.cacheHit { reused += 1 }
            else if let features = input.features {
                guard let entry = await features.entry(id: photo.id, version: input.version, adding: [:]) else { return nil }
                analyzed += 1
                pending.append(entry)
            }
            if pending.count >= 64 { saveCompleted(); await saving?.value }
            reportSync(.syncChanges, offset + 1, workCount)
        }
        reportSync(.syncPreparing)
        saveCompleted()
        await saving?.value
        if let history, history.dateSort != nil {
            var items = next.ids.compactMap { next.entries[$0]?.asset }
            history.orderTies(&items)
            next.orderPhotos(items, prefix: prefix)
        }
        // A removed separator may join date ties. Reuse the preview only if
        // it contains every survivor in final order and has no pending work.
        var after: CleanupSavedLibrary.Result
        if removal, dirty.count == changed.count, before.needsDigest.isEmpty, !before.ambiguous,
           preview.needsDigest.isEmpty, !preview.ambiguous, next.ids == remaining {
            after = preview
        } else {
            after = await project(next)
        }
        var resolvedDigests = Set<String>()
        if !after.needsDigest.isEmpty {
            reportSync(.syncOriginals, 0, after.needsDigest.count)
            for (offset, id) in after.needsDigest.enumerated() {
                guard await waitForBackgroundBudget(), await ready(), activeLease === lease, let photo = after.photos[id],
                      let asset = photo.asset, let provider = source.provider else { return nil }
                let cacheID = "sha256:" + id
                if let data = await load(id: cacheID, version: photo.key.version, lease: lease), data.count == 64,
                   let digest = String(data: data, encoding: .utf8), digest.allSatisfy(\.isHexDigit) {
                    next.entries[id]?.digest = digest
                    resolvedDigests.insert(id)
                } else if let digest = await provider.reviewIdentity(for: asset)?.stableDigest {
                    next.entries[id]?.digest = digest
                    resolvedDigests.insert(id)
                    pending.append(.init(id: cacheID, version: photo.key.version, data: Data(digest.utf8)))
                }
                reportSync(.syncOriginals, offset + 1, after.needsDigest.count)
            }
            if !resolvedDigests.isEmpty {
                reportSync(.syncPreparing)
                after = await project(next)
            }
        }
        let queryDirty = changeDirty.union(retryPairs).union(resolvedDigests)
        if queryDirty.isEmpty && next.ids == saved.ids {
            restoring = false
            adopt(before, matches: saved.matches)
            return saved
        }
#if DEBUG
        debugEvent?("snapshotQueries")
#endif
        guard await ready(), activeLease === lease,
              let queries = await next.queries(previous: saved, before: before, after: after, changed: queryDirty) else { return nil }
        guard await compareChanges(queries, library: &next, after: after, lease: lease) else { return nil }
        return next
    }

    private func compareChanges(_ queries: [CleanupSavedLibrary.Query], library next: inout CleanupSavedLibrary,
                                after: CleanupSavedLibrary.Result, lease: Lease) async -> Bool {
        let visual = CleanupVisualEngine()
#if DEBUG
        incrementalEngine = visual
#endif
        var restored = Set<String>()
        var pairs = Dictionary(grouping: next.matches, by: \.b)
        if !queries.isEmpty { reportSync(.syncVisual, 0, queries.count) }
        for (offset, query) in queries.enumerated() {
            guard await waitForBackgroundBudget(), await ready(), activeLease === lease else { return false }
            let id = query.id
            pairs[id] = nil
            next.entries[id]?.retryPair = false
            guard !query.peers.isEmpty else {
                reportSync(.syncVisual, offset + 1, queries.count)
                continue
            }
            var current: CleanupFeatures?
            for peer in query.peers.union([id]) where peer == id || !restored.contains(peer) {
                guard let photo = after.photos[peer] else { return false }
                let version = Self.featureVersion(photo)
#if DEBUG
                debugEvent?("snapshotFeatureRead")
#endif
                guard let data = await load(id: peer, version: version, lease: lease),
                      let features = try? PropertyListDecoder().decode(CleanupFeatures.self, from: data) else { return false }
                if peer == id { current = features }
                if restored.insert(peer).inserted { await visual.restore(photo, version: version, features: features) }
            }
            guard let current, let photo = after.photos[id] else { return false }
            let photos = after.photos
#if DEBUG
            debugEvent?("snapshotCompare")
#endif
            let result = await visual.compare(id: id, features: current, hits: query.hits, nearby: query.nearby) { [weak self] key, size in
                guard let self, await self.ready() else { return nil }
                return await photos[key]?.image(size, provider: self.source.provider)
            }
            pairs[id] = result.matches
            next.entries[id]?.retryPair = result.retry
            if !result.comparisons.isEmpty,
               let entry = await current.entry(id: id, version: Self.featureVersion(photo), adding: result.comparisons) {
                pending.append(entry)
            }
            if pending.count >= 64 { saveCompleted(); await saving?.value }
            reportSync(.syncVisual, offset + 1, queries.count)
        }
        guard await ready(), valid, historyCurrent, activeLease === lease else { return false }
        let representatives = Set(after.representatives)
        next.matches = after.representatives.flatMap { pairs[$0] ?? [] }.filter { representatives.contains($0.a) }
        adopt(after, matches: next.matches)
#if DEBUG
        debugEvent?("batchEnd")
#endif
        return true
    }
}
