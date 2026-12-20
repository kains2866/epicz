import AppKit
import CleanupCore

/// Per comparison window. Only screen previews survive navigation, never a row's
/// full set of high-resolution images or a failed read.
@MainActor final class CleanupPreviewBuffer {
    struct DebugStats {
        fileprivate(set) var started = 0
        fileprivate(set) var droppedBeforeStart = 0
        fileprivate(set) var maxRunning = 0
    }
    typealias Loader = @MainActor (CleanupKey, Int) async -> CGImage?
    private static let edge = 1536
    private let byteLimit: Int
    private var images = [(key: CleanupKey, image: CGImage)]()
    private var waiting = [CleanupKey]()
    private var running = [CleanupKey: Task<CGImage?, Never>]()
    private var load: Loader?
    private(set) var debugStats = DebugStats()

    init(byteLimit: Int = 128 * 1024 * 1024) { self.byteLimit = byteLimit }

    deinit { running.values.forEach { $0.cancel() } }

    func clear() {
        images.removeAll()
        waiting.removeAll()
        load = nil
        running.values.forEach { $0.cancel() }
        debugStats = DebugStats()
    }

    func cached(_ key: CleanupKey) -> CGImage? {
        guard let index = images.firstIndex(where: { $0.key == key }) else { return nil }
        let hit = images.remove(at: index)
        images.append(hit)
        return hit.image
    }

    func pending(_ key: CleanupKey) -> Task<CGImage?, Never>? {
        guard let task = running[key], !task.isCancelled else { return nil }
        return task
    }

    func prepare(_ keys: [CleanupKey], visible: Set<CleanupKey>, load: @escaping Loader) {
        self.load = load
        let previousWaiting = waiting
        var wanted = visible
        waiting = keys.filter { key in
            wanted.insert(key).inserted && pending(key) == nil && !images.contains { $0.key == key }
        }
        debugStats.droppedBeforeStart += previousWaiting.filter { !waiting.contains($0) }.count
        for (key, task) in running where !wanted.contains(key) { task.cancel() }
        pump()
    }

    private func pump() {
        guard let load else { return }
        // An ImageIO decode can outlive cancellation. Keep its slot until it returns.
        while running.count < 2, let index = waiting.firstIndex(where: { running[$0] == nil }) {
            let key = waiting.remove(at: index)
            debugStats.started += 1
            debugStats.maxRunning = max(debugStats.maxRunning, running.count + 1)
            running[key] = Task(priority: .utility) { [weak self] in
                defer {
                    self?.running[key] = nil
                    self?.pump()
                }
                guard !Task.isCancelled, let image = await load(key, Self.edge), !Task.isCancelled else { return nil }
                return await self?.store(image, for: key)
            }
        }
    }

    /// Downsample a cold foreground read for Back/Undo. PhotoKit may also return
    /// a larger image than requested when using fast resizing.
    @discardableResult func store(_ image: CGImage, for key: CleanupKey) async -> CGImage? {
        let preview: CGImage?
        if max(image.width, image.height) > Self.edge { preview = await Self.resized(image, edge: Self.edge) }
        else { preview = image }
        guard !Task.isCancelled, let preview else { return nil }
        images.removeAll { $0.key == key }
        images.append((key, preview))
        var bytes = images.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
        while bytes > byteLimit || images.count > 16 {
            let removed = images.removeFirst().image
            bytes -= removed.bytesPerRow * removed.height
        }
        return preview
    }

    nonisolated private static func resized(_ image: CGImage, edge: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool { ImageExporter.scaled(image, longEdge: edge) }
    }
}
