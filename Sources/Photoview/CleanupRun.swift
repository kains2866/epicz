import AppKit
import CleanupCore
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

/// Owned by one viewer snapshot. Only the original scope can resume directly.
/// A new snapshot rebuilds groups from versioned entries, never from a count.
@MainActor final class CleanupLibraryReview {
    let source: CleanupSource
    let index: CleanupIndex?
    private var saved: CleanupRun?
    private var manuallyPaused = false
    private var expiry: Task<Void, Never>?
    var canResume: Bool { saved?.canResume == true }

    init(source: CleanupSource, index: CleanupIndex? = nil) {
        self.source = source
        self.index = index
    }

    func suspend(_ run: CleanupRun) {
        guard run.canResume else { run.cancel(); return }
        run.update = nil
        manuallyPaused = run.paused
        if !run.finished { run.paused = true }
        saved = run
        // Bound the lifetime of the large in-memory visual search tables.
        expiry = Task { [weak self, weak run] in
            do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            run?.cancel()
            self?.saved = nil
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
    private(set) var matches = [CleanupMatch]()
    private(set) var missing = Set<String>()
    private(set) var finished = false
    private(set) var stopped = false
    private var pauseWaiter: CheckedContinuation<Void, Never>?
    var paused = false {
        didSet {
            if paused { saveCompleted() } else { wake() }
            updateActivity()
        }
    }
    private func wake() {
        pauseWaiter?.resume()
        pauseWaiter = nil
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
    private var ticket: CleanupIndex.Ticket?
    private let index: CleanupIndex
    private let persist: Bool
    private let indexRevision = CleanupStorage.indexRevision
    private var persistentIndex = false
    var canResume: Bool {
        persistentIndex && !indexFailed && indexRevision == CleanupStorage.indexRevision && valid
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
        self.persist = source.namespace != nil && (index != nil || !QuietTest.on)
        namespace = source.namespace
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
            let lease = await index.begin(namespace: namespace ?? UUID().uuidString, persistent: persist)
            ticket = lease
            persistentIndex = lease.persistent
            indexFailed = lease.unavailable
            await enumerate()
            if valid && !Task.isCancelled {
                saveCompleted()
            }
            await saving?.value
            if valid && !Task.isCancelled {
                finished = true
                update?(true)
            }
            await index.end(lease)
            ticket = nil
        }
        updateActivity()
    }

    private func ready() async -> Bool {
        while paused && accessible && !Task.isCancelled {
            await withCheckedContinuation { pauseWaiter = $0 }
        }
        return accessible && !Task.isCancelled
    }

    private func enumerate() async {
        switch source {
        case let .folder(folder):
            let units = folder.cleanupUnits()
            total = units.count
            var videos = Set(folder.items.map(\.url).filter(Video.isVideo))
            let known = folder.knownPhotoFiles
            let inventory = await Task.detached { CleanupFolderResources.Inventory(knownPhotoFiles: known) }.value
            for unit in units {
                guard await ready() else { return }
                guard let photo = await CleanupPhoto.read(unit, inventory: inventory) else {
                    let id = unit.primary.absoluteString
                    missing.insert(id)
                    for pending in session.append(id: id, candidate: nil) { session.verify(id: pending, digest: nil) }
                    await publish()
                    continue
                }
                guard photos[photo.id] == nil else { total -= 1; continue }
                videos.subtract(photo.file?.urls ?? [])
                await process(photo, candidate: photo.file?.candidate)
            }
            for _ in videos { session.skipVideo() }
        case let .photos(provider, assets, _, _, _):
            var items = [LibraryImageItem]()
            for i in 0..<assets.count {
                if i.isMultiple(of: 128) { await Task.yield(); guard await ready() else { return } }
                let item = assets.item(at: i)
                if item.isVideo { session.skipVideo() } else { items.append(item) }
            }
            total = items.count
            for item in items {
                guard await ready() else { return }
                let bucket = await provider.reviewCandidate(for: item)
                guard await ready() else { return }
                let stamp = item.modificationDate.map { String($0.timeIntervalSinceReferenceDate) } ?? UUID().uuidString
                let version = "\(stamp)/\(item.pixelSize)/\(item.hasAdjustments)/\(item.isLivePhoto)/\(bucket ?? "?")"
                let key = CleanupKey(id: (namespace ?? "session") + ":" + item.id, version: version)
                let name: String? = await withCheckedContinuation { continuation in
                    provider.analysisFilename(for: item) { continuation.resume(returning: $0) }
                }
                let photo = CleanupPhoto(key: key, file: nil, unit: nil, asset: item, name: name ?? item.id,
                                         pixels: item.pixelSize, date: item.captureDate)
                await process(photo, candidate: bucket)
            }
        }
    }

    private func process(_ original: CleanupPhoto, candidate: String?) async {
        guard await ready(), photos[original.id] == nil else { return }
        var photo = original
        let id = photo.id
        let version = "v2-\(CleanupScanner.metricsVersion)-\(CleanupScanner.printRevision)-" + photo.key.version
        var features: CleanupFeatures?
        if let ticket, let data = try? await index.load(id: id, version: version, ticket: ticket) {
            features = try? PropertyListDecoder().decode(CleanupFeatures.self, from: data)
        }
        let cacheHit = features != nil
        if features == nil, await ready(), let image = await photo.image(Int(CleanupScanner.analysisMaxPixel), provider: source.provider) {
            guard await ready() else { return }
            analyzed += 1
            features = await CleanupFeatures.analyze(image)
        }
        guard await ready() else { return }
        if let features {
            photo.quality = CleanupResult.quality(features.metrics)
            photo.blurry = CleanupResult.isBlurry(features.metrics)
            photo.closed = !features.metrics.closedFaces.isEmpty
        } else { missing.insert(id) }
        photos[id] = photo
        order.append(id)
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
            if !full, prior.asset != nil, let ticket,
               let cached = try? await index.load(id: hashID, version: prior.key.version, ticket: ticket),
               cached.count == 64, let saved = String(data: cached, encoding: .utf8), saved.allSatisfy(\.isHexDigit) {
                digest = saved
            } else if let asset = prior.asset, let provider = source.provider {
                guard await ready() else { return }
                digest = await provider.reviewIdentity(for: asset)?.stableDigest
                if let digest { entries.append(.init(id: hashID, version: prior.key.version, data: Data(digest.utf8))) }
            } else { digest = await prior.fileDigest() }
            guard await ready() else { return }
            session.verify(id: target, digest: digest)
            photos[target]?.digest = digest
            if let digest { await engine.markVerified(id: target, digest: digest) }
            else { missing.insert(target) }
        }
        if var features {
            let edges = await engine.insert(id: id, version: version, features: features, date: photo.date, pixels: photo.pixels,
                                            digest: photos[id]?.digest, favorite: photo.asset?.isFavorite ?? false,
                                            rating: photo.asset?.nativeRating ?? 0) { [weak self] id, size in
                guard let self, await self.ready() else { return nil }
                return await self.photos[id]?.image(size, provider: self.source.provider)
            }
            guard await ready() else { return }
            matches += edges
            features.comparisons = await engine.takeComparisons()
            if let data = try? PropertyListEncoder().encode(features) {
                entries.append(.init(id: id, version: version, data: data))
            }
        }
        guard await ready() else { return }
        if cacheHit { reused += 1 }
        pending += entries
        await publish()
    }

    private func publish() async {
        completed = session.checked
        verified = session.verified
        unavailable = missing.count
        if session.batchComplete || (ticket?.persistent == true && pending.count >= 64) {
            saveCompleted()
            await saving?.value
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
        guard let ticket, !pending.isEmpty, valid else { return }
        let entries = pending, checkpoint = completed, scope = self.scope
        pending.removeAll(keepingCapacity: true)
        let previous = saving
        saving = Task { [weak self, index] in
            await previous?.value
            do { try await index.commit(entries, scope: scope, checkpoint: checkpoint, ticket: ticket) }
            catch { self?.indexFailed = true }
        }
    }
}
