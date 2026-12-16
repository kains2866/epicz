import AppKit

/// One pool per immutable projection. A request occupies a slot until its final callback.
@MainActor
final class ThumbnailGalleryRequests {
    struct Key: Hashable { let index: Int; let pixels: CGFloat }
    private final class Ticket {
        var cancel: (() -> Void)?
        var cancellationRequested = false
        var timeout: DispatchWorkItem?
        var subscribers = [UUID: (CGImage?) -> Void]()
    }
    private let snapshot: GallerySnapshot
    private let timeoutInterval: TimeInterval
    private var tickets = [Key: Ticket]()
    private var pending = [Key]()
    private var active = Set<Key>()
    private let limit = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
    private var pumping = false
    var inFlight: Int { active.count }

    init(_ snapshot: GallerySnapshot, timeoutInterval: TimeInterval = URLSessionConfiguration.default.timeoutIntervalForRequest) {
        self.snapshot = snapshot
        self.timeoutInterval = timeoutInterval
    }

    func request(_ key: Key, receive: @escaping (CGImage?) -> Void) -> () -> Void {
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
            let deliver: (CGImage?, Bool) -> Void = { [weak self, weak ticket] image, final in
                guard let self, let ticket, self.tickets[key] === ticket else { return }
                if final { self.end(key, ticket, cancel: false) }
                for receive in ticket.subscribers.values { receive(image) }
            }
            guard (0..<snapshot.count).contains(key.index) else { deliver(nil, true); continue }
            switch snapshot {
            case .folder(let files, let queue):
                let file = files[key.index]
                let loader = ImageLoader.shared
                if let hit = loader.cachedThumb(for: file.url, stamp: file.thumbnailStamp, minimum: key.pixels) {
                    deliver(hit, true); continue
                }
                let op = BlockOperation()
                op.addExecutionBlock { [weak op] in
                    guard op?.isCancelled == false else { return }
                    let result = loader.thumb(for: file.url, targetPixel: key.pixels, stamp: file.thumbnailStamp)
                    DispatchQueue.main.async { deliver(result, true) }
                }
                ticket.cancel = { op.cancel() }
                op.completionBlock = { [weak op] in
                    if op?.isCancelled == true { DispatchQueue.main.async { deliver(nil, true) } }
                }
                queue.addOperation(op)
            case .photos(let assets, let source, _):
                guard source.permission == .allowed else { deliver(nil, true); continue }
                let asset = assets.item(at: key.index)
                let timeout = DispatchWorkItem { [weak self, weak ticket] in
                    guard let self, let ticket, self.tickets[key] === ticket else { return }
                    self.end(key, ticket, cancel: true)
                    for receive in ticket.subscribers.values { receive(nil) }
                }
                ticket.timeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + timeoutInterval, execute: timeout)
                let size = CGSize(width: key.pixels, height: key.pixels)
                let request = source.request(item: asset, size: size, network: false, progress: { _ in }) { [weak self, weak source, weak ticket] result in
                    guard let self, let ticket, self.tickets[key] === ticket else { return }
                    guard let source, source.permission == .allowed, source.isCurrent(asset) else {
                        if case .image(_, final: false) = result {
                            self.end(key, ticket, cancel: true)
                            for receive in ticket.subscribers.values { receive(nil) }
                            return
                        }
                        deliver(nil, true); return
                    }
                    switch result {
                    case let .image(image, final): deliver(image, final)
                    case .cloud, .failure: deliver(nil, true)
                    }
                }
                // PhotoKit may deliver a degraded image before returning the request ID.
                if ticket.cancellationRequested { source.cancel(request) }
                else { ticket.cancel = { [weak source] in source?.cancel(request) } }
            }
        }
    }
}
