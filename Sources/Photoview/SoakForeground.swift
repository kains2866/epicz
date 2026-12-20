#if DEBUG
import AppKit

enum StabilitySandbox {
    static var valid: Bool {
        let env = ProcessInfo.processInfo.environment
        guard QuietTest.on, let id = Bundle.main.bundleIdentifier,
              id.hasPrefix("io.github.kains2866.epicz.stability."),
              UUID(uuidString: String(id.split(separator: ".").last ?? "")) != nil,
              let home = env["CFFIXED_USER_HOME"], env["TMPDIR"] == home + "/tmp",
              let nonce = env["EPICZ_SANDBOX"], UUID(uuidString: nonce) != nil else { return false }
        return (try? String(contentsOfFile: home + "/.stability", encoding: .utf8)) == nonce
    }
}

@MainActor final class SoakForeground {
    var event: ((String) -> Void)?
    private var work: Task<Void, Never>?
    private var owner: ViewerWindowController?
    private let controllers = NSHashTable<NSViewController>.weakObjects()
    private let queues = NSHashTable<OperationQueue>.weakObjects()
    private weak var pool: ThumbnailGalleryRequests?
    private var phase = "idle"
    private var cycles = 0, frames = 0, videos = 0, gallerySteps = 0
    private var navigation: CFTimeInterval?
    private var latencies = [Double]()
    private var viewer: ViewerViewController? { owner?.contentViewController as? ViewerViewController }

    var metrics: [String: Any] {
        var data: [String: Any] = ImageLoader.shared.soakMetrics
        let ops = queues.allObjects.flatMap(\.operations).filter { !$0.isFinished }
        data["queued"] = ops.filter { !$0.isExecuting && !$0.isCancelled }.count
        data["running"] = ops.filter { $0.isExecuting && !$0.isCancelled }.count
        data["cancelling"] = ops.filter(\.isCancelled).count
        data["gallery"] = pool?.soakCounts ?? [:]
        data["controllers"] = controllers.allObjects.count
        data["visible"] = owner?.window?.isVisible ?? false
        data["scale"] = owner?.window?.backingScaleFactor ?? 0
        data["zoom"] = viewer?.imageView.viewState.zoom ?? 0
        data["phase"] = phase
        data["cycles"] = cycles
        data["frames"] = frames
        data["videos"] = videos
        data["gallerySteps"] = gallerySteps
        if !latencies.isEmpty { data["navP95"] = latencies.sorted()[Int(Double(latencies.count - 1) * 0.95)] }
        return data
    }

    func start() {
        guard let path = ProcessInfo.processInfo.environment["EPICZ_MEDIA"] else { return }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        work = Task { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled {
                    try await folderCycle(files)
                    try await libraryCycle(files)
                    cycles += 1
                    phase = "idle"
                    event?("close0")
                    for (delay, tag) in [(10,"close10"), (20,"close30"), (30,"close60")] {
                        try await Task.sleep(for: .seconds(delay))
                        event?(tag)
                    }
                }
            } catch { close() }
        }
    }

    func stop() { work?.cancel(); work = nil; close() }

    private func show(_ controller: NSViewController) {
        let host = ViewerWindowController()
        owner = host
        host.contentViewController = controller
        controllers.add(controller)
        host.window?.setContentSize(NSSize(width: 960, height: 640))
        host.window?.alphaValue = 0
        host.window?.orderBack(nil)
        controller.view.layoutSubtreeIfNeeded()
    }

    private func close() {
        navigation = nil
        viewer?.stopFolderSession()
        (owner?.contentViewController as? SystemPhotoLibraryViewController)?.stop()
        owner?.close()
        owner = nil
    }

    private func folderCycle(_ files: [URL]) async throws {
        guard let first = files.first else { return }
        let folder = ViewerViewController()
        show(folder)
        defer { close() }
        folder.soakQueues.forEach { queues.add($0) }
        folder.soakAdopted = { [weak self] in
            guard let self, let start = navigation else { return }
            frames += 1
            latencies.append((CACurrentMediaTime() - start) * 1000)
            if latencies.count > 100 { latencies.removeFirst() }
            navigation = nil
        }
        phase = "raw"
        folder.open(url: first)
        try await Task.sleep(for: .milliseconds(400))
        for url in files.prefix(100) {
            navigation = CACurrentMediaTime()
            folder.show(photo: url)
            try await Task.sleep(for: .milliseconds(80))
        }
        phase = "zoom"
        event?("zoom")
        for url in files.prefix(10) {
            folder.show(photo: url)
            folder.zoomActual(nil)
            try await Task.sleep(for: .milliseconds(300))
        }
        phase = "video"
        for url in files.dropFirst(100).prefix(5) {
            folder.show(photo: url)
            try await Task.sleep(for: .milliseconds(300))
            if folder.video.isActive && !folder.video.isPlaying { folder.video.toggle() }
            try await Task.sleep(for: .milliseconds(500))
            if folder.video.isPlaying { videos += 1 }
        }
        phase = "compare"
        folder.show(photo: first)
        folder.toggleCompare(nil)
        try await Task.sleep(for: .milliseconds(800))
        folder.exitCompare()
    }

    private func libraryCycle(_ files: [URL]) async throws {
        phase = "gallery"
        let source = FakeLibrary()
        let photos = SystemPhotoLibraryViewController(source: source)
        show(photos)
        defer { close() }
        source.loads.last?.finish([], FakeAssets(count: 1000))
        photos.view.layoutSubtreeIfNeeded()
        photos.toggleThumbnailGallery(nil)
        guard let panel = photos.gallery.panel else { return }
        pool = panel.soakPool
        pool?.trackCancellations = true
        let image = files.first.flatMap { ImageLoader.renderThumbnail(url: $0, maxPixel: 256) }
        var cursor = 0
        for offset in 0...100 {
            panel.soakScroll(min(999, min(offset, 100 - offset) * 20))
            try await Task.sleep(for: .milliseconds(60))
            while cursor < source.requests.count {
                let request = source.requests[cursor]
                cursor += 1
                if let image { request.finish(.image(image, final: true)) } else { request.finish(.failure) }
            }
            if !panel.visibleIndices.isEmpty { gallerySteps += 1 }
        }
    }
}
#endif
