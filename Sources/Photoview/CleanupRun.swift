import AppKit
import CleanupCore
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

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
    var paused = false
    var update: ((Bool) -> Void)?
    private var task: Task<Void, Never>?
    private var lastUpdate = Date.distantPast
    private var pending = [CleanupIndex.Entry]()
    private let full: Bool
    private var ticket: CleanupIndex.Ticket?
    private let index = CleanupStorage.index
    private var scope: String { source.title + (source.album?.id ?? "") + ":\(total)" }
    private var accessible: Bool { !stopped && (source.provider?.permission ?? .allowed) == .allowed }
    var valid: Bool { accessible && source.namespace == namespace }

    init(_ source: CleanupSource, full: Bool) {
        self.source = source
        namespace = source.namespace
        self.full = full
        session = CleanupScanSession(fullVerification: full)
        total = source.count
    }

    func cancel() {
        stopped = true
        task?.cancel()
        update = nil
    }

    func start() {
        task = Task(priority: .utility) {
            let lease = await index.begin(namespace: namespace ?? UUID().uuidString, persistent: namespace != nil && !QuietTest.on)
            ticket = lease
            await enumerate()
            if valid && !Task.isCancelled {
                await flush()
                finished = true
                update?(true)
            }
            await index.end(lease)
            ticket = nil
        }
    }

    private func ready() async -> Bool {
        while paused && accessible && !Task.isCancelled { try? await Task.sleep(nanoseconds: 50_000_000) }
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
        let version = "v1-\(CleanupScanner.metricsVersion)-\(CleanupScanner.printRevision)-" + photo.key.version
        var features: CleanupFeatures?
        if let ticket, let data = try? await index.load(id: id, version: version, ticket: ticket) {
            features = try? PropertyListDecoder().decode(CleanupFeatures.self, from: data)
        }
        if features == nil, let image = await photo.image(Int(CleanupScanner.analysisMaxPixel), provider: source.provider) {
            features = await CleanupFeatures.analyze(image)
        }
        guard await ready() else { return }
        if let features {
            photo.quality = CleanupResult.quality(features.metrics)
            photo.blurry = CleanupResult.isBlurry(features.metrics)
            photo.closed = !features.metrics.closedFaces.isEmpty
            if let data = try? PropertyListEncoder().encode(features) {
                pending.append(.init(id: id, version: version, data: data))
            }
        } else { missing.insert(id) }
        photos[id] = photo
        order.append(id)
        if candidate == nil && !full { missing.insert(id) }
        for target in session.append(id: id, candidate: candidate) {
            guard await ready(), let prior = photos[target] else { return }
            let digest: String?
            if let asset = prior.asset, let provider = source.provider {
                digest = await provider.reviewIdentity(for: asset)?.stableDigest
            } else { digest = await prior.fileDigest() }
            guard await ready() else { return }
            session.verify(id: target, digest: digest)
            photos[target]?.digest = digest
            if let digest { await engine.markVerified(id: target, digest: digest) }
            else { missing.insert(target) }
        }
        if let features {
            let edges = await engine.insert(id: id, features: features, date: photo.date, pixels: photo.pixels,
                                            digest: photos[id]?.digest, favorite: photo.asset?.isFavorite ?? false,
                                            rating: photo.asset?.nativeRating ?? 0) { [weak self] id, size in
                guard let self, await self.ready() else { return nil }
                return await self.photos[id]?.image(size, provider: self.source.provider)
            }
            guard await ready() else { return }
            matches += edges
        }
        await publish()
    }

    private func publish() async {
        if session.batchComplete { await flush() }
        if session.batchComplete || Date().timeIntervalSince(lastUpdate) > 0.25 {
            guard valid else { cancel(); return }
            lastUpdate = Date()
            update?(session.batchComplete)
        }
    }

    private func flush() async {
        guard let ticket, valid else { return }
        // Replay always checks each key and version. An old cursor alone cannot
        // prove that an album still has the same members in the same order.
        try? await index.commit(pending, scope: scope, checkpoint: session.checked, ticket: ticket)
        pending.removeAll(keepingCapacity: true)
    }
}
