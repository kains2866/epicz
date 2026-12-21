import AppKit

private final class ThumbnailLoaderBox: @unchecked Sendable {
    let loader: ImageLoader
    init(_ loader: ImageLoader) { self.loader = loader }
}

/// One pool per immutable projection. A request occupies a slot until its final callback.
@MainActor
final class ThumbnailGalleryRequests {
    struct Key: Hashable { let index: Int; let pixels: CGFloat }
    enum Preview {
        case image(CGImage, final: Bool), cloud, failure, timedOut, cancelled
        // Access or asset identity changed. Even a previously delivered draft must go.
        case invalidated
    }
    private final class Ticket {
        var cancel: (() -> Void)?
        var cancellationRequested = false
        var timeout: DispatchWorkItem?
        var validations = [DispatchWorkItem]()
        var subscribers = [UUID: (Preview) -> Void]()
    }
    private let snapshot: GallerySnapshot
    private let timeoutInterval: TimeInterval
    private var tickets = [Key: Ticket]()
    // A scrolled-off item may be rebound to another cell in this same snapshot.
    private var failures = [Int: Preview]()
    private var pending = [Key]()
    private var active = Set<Key>()
    private var neighborhood = Set<Key>()
    private var lastPreload: (indices: [Int], edge: CGFloat, fill: Bool)?
    private var refillScheduled = false
    private final class CachedPhoto {
        let key: Key
        let image: CGImage
        init(_ key: Key, _ image: CGImage) { self.key = key; self.image = image }
    }
    private let photos = NSCache<NSNumber, CachedPhoto>()
    private let limit = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
    private var pumping = false
    var inFlight: Int { active.count }
    #if DEBUG
    var soakCounts: [String: Int] {
        ["queued": pending.count, "running": active.count, "cancelling": cancelledOutstanding.count]
    }
    private var cancelledOutstanding = Set<UUID>()
    #endif

    init(_ snapshot: GallerySnapshot, timeoutInterval: TimeInterval = URLSessionConfiguration.default.timeoutIntervalForRequest) {
        self.snapshot = snapshot
        self.timeoutInterval = timeoutInterval
        photos.totalCostLimit = 32 * 1024 * 1024
        photos.countLimit = 96
    }

    func request(_ key: Key, force: Bool = false, receive: @escaping (Preview) -> Void) -> () -> Void {
        if force { failures[key.index] = nil; photos.removeObject(forKey: NSNumber(value: key.index)) }
        if let failure = failures[key.index] {
            receive(failure)
            return {}
        }
        let id = UUID()
        let ticket = tickets[key] ?? Ticket()
        ticket.subscribers[id] = receive
        if tickets[key] == nil {
            tickets[key] = ticket
            pending.append(key)
            pump()
        } else if !active.contains(key) {
            // A speculative request has become visible.
            pump()
        }
        return { [weak self, weak ticket] in
            guard let self, let ticket, self.tickets[key] === ticket else { return }
            ticket.subscribers[id] = nil
            if ticket.subscribers.isEmpty {
                self.end(key, ticket, cancel: true, refill: false)
                // AppKit retires cells one by one. Don't start obsolete work between removals.
                guard !self.refillScheduled else { return }
                self.refillScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.refillScheduled = false
                    self?.pump()
                }
            }
        }
    }

    func preload(_ indices: [Int], edge: CGFloat, fill: Bool, focus: Int) {
        if let i = pending.firstIndex(where: { $0.index == focus && tickets[$0]?.subscribers.isEmpty == false }) {
            pending.insert(pending.remove(at: i), at: 0)
        }
        // During pixel scrolling the same rows stay ahead for many frames.
        if let lastPreload, lastPreload == (indices, edge, fill) { return }
        lastPreload = (indices, edge, fill)
        let keys = indices.map { index -> Key in
            var dimensions = CGSize.zero
            if fill {
                switch snapshot {
                case .folder(let files, _): dimensions = files[index].pixelSize ?? .zero
                case .photos(let assets, _, _): dimensions = assets.item(at: index).pixelSize
                }
            }
            return Key(index: index, pixels: ThumbnailGalleryItem.targetPixels(edge: edge, fill: fill, dimensions: dimensions))
        }
        let next = Set(keys)
        for key in neighborhood.subtracting(next) {
            if let ticket = tickets[key], ticket.subscribers.isEmpty {
                end(key, ticket, cancel: true, refill: false)
            }
        }
        for key in keys where !neighborhood.contains(key) && tickets[key] == nil && failures[key.index] == nil {
            tickets[key] = Ticket()
            pending.append(key)
        }
        neighborhood = next
        pump()
    }

    func cancelAll() {
        failures.removeAll()
        neighborhood.removeAll()
        lastPreload = nil
        photos.removeAllObjects()
        pending.removeAll()
        for (key, ticket) in tickets { end(key, ticket, cancel: true) }
    }

    private func end(_ key: Key, _ ticket: Ticket, cancel: Bool, refill: Bool = true) {
        guard tickets[key] === ticket else { return }
        tickets[key] = nil
        active.remove(key)
        pending.removeAll { $0 == key }
        ticket.timeout?.cancel()
        for work in ticket.validations { work.cancel() }
        if cancel {
            ticket.cancellationRequested = true
            ticket.cancel?()
        }
        if refill { pump() }
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while active.count < limit, !pending.isEmpty {
            let visible = pending.firstIndex { tickets[$0]?.subscribers.isEmpty == false }
            if visible == nil && active.count >= min(2, limit - 1) { break }
            let key = pending.remove(at: visible ?? 0)
            guard let ticket = tickets[key] else { continue }
            active.insert(key)
            let deliver: (Preview) -> Void = { [weak self, weak ticket] result in
                guard let self, let ticket, self.tickets[key] === ticket else { return }
                switch result {
                case .image(_, final: false): break
                case .cloud, .failure:
                    if !ticket.subscribers.isEmpty { self.failures[key.index] = result }
                    self.end(key, ticket, cancel: false)
                default:
                    self.failures[key.index] = nil
                    self.end(key, ticket, cancel: false)
                }
                for receive in ticket.subscribers.values { receive(result) }
            }
            guard (0..<snapshot.count).contains(key.index) else { deliver(.invalidated); continue }
            switch snapshot {
            case .folder(let files, let queue):
                let file = files[key.index]
                let loader = ThumbnailLoaderBox(ImageLoader.shared)
                if let hit = loader.loader.cachedThumb(for: file.url, stamp: file.thumbnailStamp, minimum: key.pixels) {
                    deliver(.image(hit, final: true)); continue
                }
                let op = BlockOperation()
                op.addExecutionBlock { [weak op] in
                    guard op?.isCancelled == false else { return }
                    let result = loader.loader.thumb(for: file.url, targetPixel: key.pixels, stamp: file.thumbnailStamp)
                    DispatchQueue.main.async { [weak op] in
                        guard op?.isCancelled == false else { deliver(.cancelled); return }
                        deliver(result.map { .image($0, final: true) } ?? .failure)
                    }
                }
                ticket.cancel = { op.cancel() }
                op.completionBlock = { [weak op] in
                    if op?.isCancelled == true { DispatchQueue.main.async { deliver(.cancelled) } }
                }
                queue.addOperation(op)
            case .photos(let assets, let source, _):
                #if DEBUG
                let probe = UUID()
                #endif
                guard source.permission == .allowed else { deliver(.invalidated); continue }
                let asset = assets.item(at: key.index)
                let timeout = DispatchWorkItem { [weak self, weak ticket, weak source] in
                    guard let self, let ticket, self.tickets[key] === ticket else { return }
                    self.end(key, ticket, cancel: true)
                    // Validation itself may be stalled. Drop any unverified pixels without another fetch.
                    let allowed = source?.permission == .allowed
                    if allowed && !ticket.subscribers.isEmpty { self.failures[key.index] = .timedOut }
                    for receive in ticket.subscribers.values { receive(allowed ? .timedOut : .invalidated) }
                }
                ticket.timeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + timeoutInterval, execute: timeout)
                let size = CGSize(width: key.pixels, height: key.pixels)
                let validated: (LibraryImageResult, Bool) -> Void = { [weak self, weak source, weak ticket] result, valid in
                    guard let self, let ticket, self.tickets[key] === ticket else { return }
                    guard valid, source?.permission == .allowed else {
                        self.photos.removeObject(forKey: NSNumber(value: key.index))
                        if case .image(_, final: false) = result {
                            self.end(key, ticket, cancel: true)
                            for receive in ticket.subscribers.values { receive(.invalidated) }
                            return
                        }
                        deliver(.invalidated); return
                    }
                    switch result {
                    case let .image(image, final):
                        if final {
                            self.photos.setObject(CachedPhoto(key, image), forKey: NSNumber(value: key.index),
                                                  cost: image.bytesPerRow * image.height)
                        }
                        deliver(.image(image, final: final))
                    case .cloud: deliver(.cloud)
                    case .failure: deliver(.failure)
                    }
                }
                let receive: (LibraryImageResult) -> Void = { [weak self, weak source, weak ticket] result in
                    #if DEBUG
                    if case .image(_, final: false) = result {} else { self?.cancelledOutstanding.remove(probe) }
                    #endif
                    guard let self, let ticket, self.tickets[key] === ticket, let source else { return }
                    if let work = source.validateGalleryItem(asset, completion: { validated(result, $0) }) {
                        ticket.validations.append(work)
                    }
                }
                if let hit = photos.object(forKey: NSNumber(value: key.index)), hit.key.pixels >= key.pixels {
                    receive(.image(hit.image, final: true))
                    continue
                }
                let request = source.request(item: asset, size: size, network: false, progress: { _ in }, completion: receive)
                // PhotoKit may deliver a degraded image before returning the request ID.
                if ticket.cancellationRequested { source.cancel(request) }
                else { ticket.cancel = { [weak source, weak self] in
                    #if DEBUG
                    if self?.trackCancellations == true { self?.cancelledOutstanding.insert(probe) }
                    #endif
                    source?.cancel(request)
                } }
            }
        }
    }
    #if DEBUG
    var trackCancellations = false
    #endif
}
