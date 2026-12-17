import AppKit
import CleanupCore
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

    func discard() {
        expiry?.cancel()
        expiry = nil
        saved?.cancel()
        saved = nil
    }
}

@MainActor final class CleanupRun {
    let source: CleanupSource
    let namespace: String?
    private let engine = CleanupVisualEngine()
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
            if paused { saveCompleted() } else { wake() }
            updateActivity()
        }
    }
    private func wake() {
        for waiter in pauseWaiters { waiter.resume() }
        pauseWaiters.removeAll(keepingCapacity: true)
    }
    private var activity: NSObjectProtocol?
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
        } else if activity == nil {
            activeSince = ProcessInfo.processInfo.systemUptime
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                           reason: "Review local photos for cleanup")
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
    var canResume: Bool { activeLease != nil && valid }
    var indexDisabled: Bool {
        guard let lease, lease.revision == CleanupStorage.indexRevision else { return CleanupStorage.retention == .disabled }
        return !lease.ticket.persistent && !lease.ticket.unavailable
    }
    private(set) var indexFailed = false
    private(set) var analyzed = 0
    private(set) var reused = 0
    private var scope: String { source.title + (source.album?.id ?? "") + ":\(total)" }
    private var accessible: Bool { !stopped && (source.provider?.permission ?? .allowed) == .allowed }
    var valid: Bool { accessible && source.namespace == namespace }

    init(_ source: CleanupSource, full: Bool, index: CleanupIndex? = nil) {
        self.source = source
        self.index = index ?? CleanupStorage.index
        namespace = source.namespace
        self.persist = namespace != nil && (index != nil || !QuietTest.on)
        self.full = full
        session = CleanupScanSession(fullVerification: full)
        total = source.count
    }

    func cancel() {
        saveCompleted()
        stopped = true
        wake()
        updateActivity()
        task?.cancel()
        update = nil
    }

    func start() {
        task = Task(priority: .utility) {
            defer { task = nil; updateActivity() }
            if persist {
                switch source {
                case let .folder(folder):
                    if let url = folder.folderURL { indexNamespace = await CleanupSource.folderIndexNamespace(url) }
                case .photos: indexNamespace = namespace
                }
                await refreshIndex()
            }
            await enumerate()
            if await ready() { saveCompleted() }
            await saving?.value
            if await ready() { await refreshIndex() }
            if await ready(), valid {
                finished = true
                update?(true)
            }
            if let lease { await index.end(lease.ticket) }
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
        return accessible && !Task.isCancelled
    }

    private func enumerate() async {
        guard await ready(), valid else { return }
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
                if item.isVideo { session.skipVideo() } else { items.append(item) }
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
                let width = source.provider != nil && next < 3 ? 1 : workers
                let remaining = CleanupScanSession.batchSize - completed % CleanupScanSession.batchSize
                let limit = min(count, next + min(remaining, width))
                while scheduled < limit {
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
                } else if case let .folder(unit, _) = input(next) {
                    let id = unit.primary.absoluteString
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

    private func readAsset(_ item: LibraryImageItem) async -> (CleanupPhoto, String?)? {
        guard let provider = source.provider, await ready() else { return nil }
        let bucket = await provider.reviewCandidate(for: item)
        guard await ready() else { return nil }
        let stamp = item.modificationDate.map { String($0.timeIntervalSinceReferenceDate) } ?? UUID().uuidString
        let version = "\(stamp)/\(item.pixelSize)/\(item.hasAdjustments)/\(item.isLivePhoto)/\(bucket ?? "?")"
        let key = CleanupKey(id: (namespace ?? "session") + ":" + item.id, version: version)
        let name: String? = await withCheckedContinuation { continuation in
            provider.analysisFilename(for: item) { continuation.resume(returning: $0) }
        }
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
        let version = "v2-\(CleanupScanner.metricsVersion)-\(CleanupScanner.printRevision)-" + photo.key.version
        var features: CleanupFeatures?
        if let lease, let data = await load(id: photo.id, version: version, lease: lease) {
            features = try? PropertyListDecoder().decode(CleanupFeatures.self, from: data)
        }
        let cacheHit = features != nil
        if !cacheHit, let image = await analysisImage(photo) {
            guard await ready() else { return nil }
            features = await CleanupFeatures.analyze(image)
        }
        return Prepared(photo: photo, candidate: candidate, version: version, features: features, cacheHit: cacheHit, lease: lease)
    }

    private func process(_ prepared: Prepared) async {
        guard await ready() else { return }
        var photo = prepared.photo
        let id = photo.id, version = prepared.version, features = prepared.features, candidate = prepared.candidate
        let lease = prepared.lease
        if let features {
            photo.quality = CleanupResult.quality(features.metrics)
            photo.blurry = CleanupResult.isBlurry(features.metrics)
            photo.closed = !features.metrics.closedFaces.isEmpty
        } else { missing.insert(id) }
        photos[id] = photo
        order.append(id)
        for resource in photo.file?.companionIDs ?? [] { companionOwners[resource, default: []].append(id) }
        if candidate == nil && !full { missing.insert(id) }
        var bucket = candidate
        if photo.asset != nil, let candidate, let preview = features?.signature?.previewKey {
            bucket = candidate + "|" + preview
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
                    if let lease, activeLease === lease, let digest, digest != saved {
                        entries.append(.init(id: hashID, version: prior.key.version, data: Data(digest.utf8)))
                    }
                }
            } else { digest = await prior.fileDigest() }
            guard await ready() else { return }
            session.verify(id: target, digest: digest)
            photos[target]?.digest = digest
            if let digest { await engine.markVerified(id: target, digest: digest) }
            else { missing.insert(target) }
        }
        if let features {
            let result = await engine.insert(id: id, version: version, features: features, date: photo.date, pixels: photo.pixels,
                                            digest: photos[id]?.digest, favorite: photo.asset?.isFavorite ?? false,
                                            rating: photo.asset?.nativeRating ?? 0) { [weak self] id, size in
                guard let self, await self.ready() else { return nil }
                return await self.photos[id]?.image(size, provider: self.source.provider)
            }
            guard await ready() else { return }
            matches += result.matches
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
        if session.batchComplete || pending.count >= 64 {
            saveCompleted()
            await saving?.value
            guard await ready() else { return }
        }
        if session.batchComplete || Date().timeIntervalSince(lastUpdate) > 0.25 {
            guard valid else { cancel(); return }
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
        saving = Task { [weak self, index] in
            await previous?.value
            do { try await index.commit(entries, scope: scope, checkpoint: checkpoint, ticket: lease.ticket) }
            catch { self?.handleIndexError(error, for: lease) }
        }
    }
}
