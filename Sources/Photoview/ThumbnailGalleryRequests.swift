import AppKit

/// One pool per immutable projection. A request occupies a slot until its final callback.
@MainActor
final class ThumbnailGalleryRequests {
    struct Key: Hashable { let index: Int; let pixels: CGFloat }
    enum Preview {
        case image(CGImage, final: Bool), cloud, failure, cancelled
        // Access or asset identity changed. Even a previously delivered draft must go.
        case invalidated
    }
    private final class Ticket {
        var cancel: (() -> Void)?
        var cancellationRequested = false
        var timeout: DispatchWorkItem?
        var subscribers = [UUID: (Preview) -> Void]()
    }
    private let snapshot: GallerySnapshot
    private let timeoutInterval: TimeInterval
    private var tickets = [Key: Ticket]()
    // A scrolled-off item may be rebound to another cell in this same snapshot.
    private var failures = [Int: Preview]()
    private var pending = [Key]()
    private var active = Set<Key>()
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
    }

    func request(_ key: Key, force: Bool = false, receive: @escaping (Preview) -> Void) -> () -> Void {
        if force { failures[key.index] = nil }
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
        }
        return { [weak self, weak ticket] in
            guard let self, let ticket, self.tickets[key] === ticket else { return }
            ticket.subscribers[id] = nil
            if ticket.subscribers.isEmpty { self.end(key, ticket, cancel: true) }
        }
    }

    func cancelAll() {
        failures.removeAll()
        pending.removeAll()
        for (key, ticket) in tickets { end(key, ticket, cancel: true) }
    }

    private func end(_ key: Key, _ ticket: Ticket, cancel: Bool) {
        guard tickets[key] === ticket else { return }
        tickets[key] = nil
        active.remove(key)
        pending.removeAll { $0 == key }
        ticket.timeout?.cancel()
        if cancel {
            ticket.cancellationRequested = true
            ticket.cancel?()
        }
        pump()
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        while active.count < limit, !pending.isEmpty {
            let key = pending.removeFirst()
            guard let ticket = tickets[key] else { continue }
            active.insert(key)
            let deliver: (Preview) -> Void = { [weak self, weak ticket] result in
                guard let self, let ticket, self.tickets[key] === ticket else { return }
                switch result {
                case .image(_, final: false): break
                case .cloud, .failure:
                    self.failures[key.index] = result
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
                let loader = ImageLoader.shared
                if let hit = loader.cachedThumb(for: file.url, stamp: file.thumbnailStamp, minimum: key.pixels) {
                    deliver(.image(hit, final: true)); continue
                }
                let op = BlockOperation()
                op.addExecutionBlock { [weak op] in
                    guard op?.isCancelled == false else { return }
                    let result = loader.thumb(for: file.url, targetPixel: key.pixels, stamp: file.thumbnailStamp)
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
                    let valid = source?.permission == .allowed && source?.isCurrent(asset) == true
                    if valid { self.failures[key.index] = .failure }
                    for receive in ticket.subscribers.values { receive(valid ? .failure : .invalidated) }
                }
                ticket.timeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + timeoutInterval, execute: timeout)
                let size = CGSize(width: key.pixels, height: key.pixels)
                let request = source.request(item: asset, size: size, network: false, progress: { _ in }) { [weak self, weak source, weak ticket] result in
                    #if DEBUG
                    if case .image(_, final: false) = result {} else { self?.cancelledOutstanding.remove(probe) }
                    #endif
                    guard let self, let ticket, self.tickets[key] === ticket else { return }
                    guard let source, source.permission == .allowed, source.isCurrent(asset) else {
                        if case .image(_, final: false) = result {
                            self.end(key, ticket, cancel: true)
                            for receive in ticket.subscribers.values { receive(.invalidated) }
                            return
                        }
                        deliver(.invalidated); return
                    }
                    switch result {
                    case let .image(image, final): deliver(.image(image, final: final))
                    case .cloud: deliver(.cloud)
                    case .failure: deliver(.failure)
                    }
                }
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
