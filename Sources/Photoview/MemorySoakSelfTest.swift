#if DEBUG
import AppKit
import CleanupCore
import Photos

/// No PhotoKit manager, retained request log, or bitmap cache. Only the main
/// thread touches the provider. Rasterization runs on the generic executor.
private final class SoakLibrary: SystemLibraryProviding {
    var permission = LibraryPermission.allowed
    var cleanupNamespace: String? = "soak"
    var assets: FakeAssets
    var lastLoad: (() -> Void)?
    private var next: Int32 = 0
    private(set) var requests = [Int32: Task<Void, Never>]()
    private(set) var delivered = 0

    init(items: Int) {
        assets = FakeAssets(count: items, modificationDate: Date(timeIntervalSince1970: 1))
        configure()
    }

    func configure(changes: Int = 0) {
        let ids = Set((0..<changes).map(String.init))
        let token = Data([changes == 0 ? 1 : 2])
        let dates = changes == 0 ? nil : Array<Date?>(repeating: Date(timeIntervalSince1970: 2), count: changes)
        let captures: [Date?] = (0..<assets.count).map { Date(timeIntervalSince1970: 1_600_000_000 + Double($0) * 120) }
        assets = FakeAssets(count: assets.count, modificationDate: Date(timeIntervalSince1970: 1),
                            captureDates: captures, modificationDates: dates)
        assets.cleanupHistory = CleanupHistory(scope: "all", libraryIdentifier: cleanupNamespace!, token: token,
            changes: { previous in previous == token ? [] : previous == Data([1]) ? ids : nil }, isCurrent: { true })
    }

    func observe(_ changed: @escaping (Set<String>?) -> Void) {}
    func stop() { lastLoad = nil }
    func authorize(_ completion: @escaping (LibraryPermission) -> Void) { completion(permission) }
    func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed }
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        lastLoad = { [assets] in completion([], assets) }
        lastLoad?()
    }
    func reviewCandidate(for item: LibraryImageItem) async -> String? { item.id }
    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) { completion(item.id + ".jpg") }
    func cancel(_ request: Int32) { requests[request]?.cancel() }
    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        next += 1
        let token = next
        requests[token] = Task { @MainActor [weak self] in
            let image = await Self.render(item, size: size)
            self?.requests[token] = nil
            guard !Task.isCancelled else { return }
            if let image {
                self?.delivered += 1
                completion(.image(image, final: true), nil)
            } else { completion(.failure, nil) }
        }
        return token
    }

    private static func render(_ item: LibraryImageItem, size: CGSize) async -> CGImage? {
        let width = Int(min(1280, max(96, size.width))), height = width * 2 / 3
        guard !Task.isCancelled, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        var state = (UInt64(item.id) ?? 0) &+ UInt64(item.modificationDate?.timeIntervalSince1970 ?? 0) &* 1_000_003
        func random() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / 16777216
        }
        // Blend coarse and fine textures. Repeated geometric primitives produce
        // identical corner descriptors and turn every pair into a visual hit.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for side in [12, 48, 192] {
            guard let layer = CGContext(data: nil, width: side, height: side * 2 / 3, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let pixels = layer.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
            for i in 0..<(side * side * 2 / 3) { pixels[i] = UInt32(random() * 16777216) }
            guard let image = layer.makeImage() else { return nil }
            context.setAlpha(side == 12 ? 1 : 0.45)
            context.draw(image, in: bounds)
        }
        return context.makeImage()
    }
}

@MainActor final class SoakScanner {
    private let library: SoakLibrary
    private let scale: Bool
    private var enabled: Bool
    private let index: CleanupIndex
    private lazy var scanner = CleanupBackgroundScanner(provider: library, index: index, enabled: { [weak self] in self?.enabled == true },
        retention: { .forever }, sort: { LibrarySortOrder() }, debounce: .zero)
    private weak var current: CleanupRun?
    private let runs = NSHashTable<CleanupRun>.weakObjects()
    private var restored = 0, starts = 0
    private var pauseFirst = false
    private var window: CleanupWindowController?
    private(set) var lifecyclePassed = false
    var event: ((String) -> Void)?

    init(root: URL, items: Int, enabled: Bool = true, scale: Bool = false) {
        library = SoakLibrary(items: items)
        self.enabled = enabled
        self.scale = scale
        index = CleanupIndex(root: root, retention: .forever)
    }

    private var source: CleanupSource { .photos(library, library.assets, "All Photos", nil, false) }
    private func configure(_ run: CleanupRun) {
        // Structural workload only. Leave the real session, feature commits,
        // projection, change replay and SQLite snapshot path intact.
        if scale {
            let metrics = CleanupMetrics(fileSize: 0, modified: 0, captureDate: 0, sharpness: 1,
                faceCount: 0, closedFaces: [], eyeOpenness: [], eyeDarkness: [],
                printRevision: CleanupScanner.printRevision, version: CleanupScanner.metricsVersion)
            run.debugScaleFeatures = CleanupFeatures(metrics: metrics)
        }
    }

    func seed() async -> Bool {
        let run = CleanupRun(source, full: false, index: index)
        configure(run)
        run.start()
        await run.waitForCompletion()
        guard run.finished, run.snapshotPersisted, run.analyzed == library.assets.count else { return false }
        library.configure(changes: max(1, library.assets.count / 100))
        return true
    }

    func start(lifecycle: Bool = false) {
        pauseFirst = lifecycle
        scanner.debugStarted = { [weak self] run in
            guard let self else { return }
            self.starts += 1
            self.runs.add(run)
            self.current = run
            self.configure(run)
            run.debugEvent = { [weak self, weak run] name in
                guard let self, let run, self.current === run else { return }
                if name == "firstItem" {
                    if self.pauseFirst { run.paused = true }
                }
                self.restored = run.restored
                self.event?(name)
            }
        }
        scanner.start(after: .zero)
        event?(enabled ? "enabled" : "disabled")
    }

    func stop() async {
        window?.parentClosed()
        window = nil
        await withCheckedContinuation { continuation in
            if !scanner.finishBeforeTermination(reply: { continuation.resume() }) { continuation.resume() }
        }
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        let limit = ProcessInfo.processInfo.systemUptime + 30
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < limit, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func handoff() async -> Bool {
        guard await wait(until: { self.current?.paused == true }), let run = current,
              run.analyzed > 0, scanner.run === run, index.debugDiagnostics().tickets == 1 else { return false }
        let parent = NSWindow()
        parent.isReleasedWhenClosed = false
        let review = CleanupLibraryReview(source: source, index: index)
        let owner = CleanupWindowController(parent: parent, library: review) { _ in }
        window = owner
        owner.backgroundScanner = scanner
        owner.window?.alphaValue = 0
        owner.present()
        guard await wait(until: { owner.run != nil }), owner.run === run, scanner.run == nil,
              scanner.debugRunCount == 1, index.debugDiagnostics().tickets == 1 else { return false }
        event?("takeover")
        run.paused = true
        event?("pause")
        let checked = run.completed
        try? await Task.sleep(for: .milliseconds(250))
        guard run.completed == checked, !Task.isCancelled else { return false }
        run.paused = false
        event?("resume")
        owner.parentClosed()
        window = nil
        event?("close0")
        return scanner.run === run && !run.paused && run.completed < run.total
    }

    private func toggle(_ value: Bool) {
        enabled = value
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        event?(value ? "enabled" : "disabled")
    }

    func exercise(revoke: Bool) async {
        guard await handoff() else { event?("handoffFailed"); return }
        if revoke {
            let stale = library.lastLoad
            toggle(false)
            guard await wait(until: { self.runs.allObjects.isEmpty && self.index.debugDiagnostics().tickets == 0 }) else { return }
            stale?()
            guard starts == 1, scanner.run == nil else { return }
            event?("released")
            toggle(true)
            guard await wait(until: { self.current?.paused == true }) else { return }
            library.permission = .denied
            scanner.activated()
            event?("revoked")
            guard await wait(until: { self.runs.allObjects.isEmpty && self.index.debugDiagnostics().tickets == 0 }) else { return }
            library.permission = .allowed
            toggle(true)
            guard await wait(until: { self.current?.paused == true }) else { return }
            let oldLoad = library.lastLoad
            library.cleanupNamespace = "replacement"
            library.configure()
            pauseFirst = false
            NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
            event?("libraryChanged")
            guard await wait(until: { self.starts == 4 }) else { return }
            oldLoad?()
            guard starts == 4, index.debugDiagnostics().publications == 0 else { return }
            event?("staleRejected")
        }
        guard await wait(until: { (self.current?.completed ?? self.scanner.progress?.checked ?? 0) > 1 }),
              index.debugDiagnostics().peakTickets == 1 else { return }
        lifecyclePassed = true
        event?("continued")
    }

    var metrics: [String: Any] {
        let db = index.debugDiagnostics(), progress = scanner.progress, visual = current?.debugVisual
        let cached = current?.reused ?? progress?.reused ?? 0
        let fromSnapshot = current?.restored ?? restored
        let paused = current?.paused == true ? "user" : !enabled ? "disabled" : library.permission != .allowed ? "permission" : "none"
        return ["completed": current?.completed ?? progress?.checked ?? 0, "total": current?.total ?? progress?.total ?? library.assets.count,
                "analyzed": current?.analyzed ?? progress?.analyzed ?? 0, "reused": cached + fromSnapshot,
                "restored": fromSnapshot, "cacheHits": cached, "changes": current?.refreshedCount ?? progress?.changes ?? 0,
                "snapshot": scanner.debugSnapshot || current?.snapshotPersisted == true,
                "runs": scanner.debugRunCount, "liveRuns": runs.allObjects.count, "starts": starts,
                "tickets": db.tickets, "peakTickets": db.peakTickets, "databaseOpen": db.databaseOpen,
                "publications": db.publications, "pendingWrites": current?.debugPending ?? 0,
                "features": visual?.features ?? 0, "archiveBytes": visual?.archiveBytes ?? 0,
                "scanRequests": library.requests.count, "pixels": library.delivered, "pauseReason": paused,
                "enumerating": current?.enumerating == true, "restoring": current?.restoring == true,
                "lifecyclePassed": lifecyclePassed, "cleanupVisible": window?.window?.isVisible == true]
    }
}

@MainActor enum MemorySoakSelfTest {
    static func run() async -> Never {
        let env = ProcessInfo.processInfo.environment
        guard StabilitySandbox.valid, let name = env["EPICZ_CASE"], name.count == 1, "ABCDEFGH".contains(name),
              let mode = env["EPICZ_MODE"], ["scale", "vision"].contains(mode),
              let seconds = Double(env["EPICZ_SECONDS"] ?? ""), seconds > 0, seconds.isFinite,
              let items = Int(env["EPICZ_ITEMS"] ?? ""), items > 0,
              let path = env["EPICZ_OUTPUT"], !path.isEmpty else { exit(2) }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let url = output.appendingPathComponent("samples.jsonl")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let file = try? FileHandle(forWritingTo: url) else { exit(2) }
        let enabled = "BDFGH".contains(name), scale = mode == "scale", lifecycle = "GH".contains(name)
        let fixture = SoakScanner(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                  items: items, enabled: enabled, scale: scale)
        let foreground = SoakForeground()
        let setup = CACurrentMediaTime()
        if "EF".contains(name) {
            guard await fixture.seed() else { print("MEMORYSOAK seed failed"); exit(1) }
        }
        let start = CACurrentMediaTime()
        var stall = 0.0, overhead = 0.0
        func sample(_ event: String) {
            let now = CACurrentMediaTime()
            let memory = BenchProbe.memoryMiB()
            var data = foreground.metrics
            data.merge(fixture.metrics) { _, new in new }
            data["event"] = event
            data["seconds"] = now - start
            data["setupSeconds"] = start - setup
            data["footprint"] = memory?.footprint as Any? ?? NSNull()
            data["rss"] = memory?.rss as Any? ?? NSNull()
            data["stallMs"] = stall
            data["samplingMs"] = overhead
            do {
                var line = try JSONSerialization.data(withJSONObject: data)
                line.append(10)
                try file.write(contentsOf: line)
            } catch { print("MEMORYSOAK sample failed"); exit(2) }
            overhead += (CACurrentMediaTime() - now) * 1000
        }
        foreground.event = sample
        fixture.event = { name in
            sample(name)
            if name == "close0" {
                Task {
                    for (delay, tag) in [(10, "close10"), (20, "close30"), (30, "close60")] {
                        try? await Task.sleep(for: .seconds(delay))
                        sample(tag)
                    }
                }
            }
        }
        sample("start")
        if env["EPICZ_SKIP_SCAN"] != "1" { fixture.start(lifecycle: lifecycle) }
        if !scale && "CDEF".contains(name) { foreground.start() }
        let actions = Task { if lifecycle { await fixture.exercise(revoke: name == "H") } }
        var last = start, next = start + 2
        while CACurrentMediaTime() - start < seconds {
            try? await Task.sleep(for: .milliseconds(50))
            let now = CACurrentMediaTime(), gap = (now - last) * 1000 - 50
            last = now
            stall = max(stall, gap)
            if gap > 250 { sample("stall") }
            if now >= next {
                sample("tick")
                repeat { next += 2 } while next <= now
            }
            if scale {
                if !enabled && now - start >= 2 { break }
                let m = fixture.metrics
                if m["snapshot"] as? Bool == true && m["liveRuns"] as? Int == 0 && m["tickets"] as? Int == 0 { break }
            }
        }
        actions.cancel()
        foreground.stop()
        sample("end")
        let m = fixture.metrics
        let ok = enabled ? (m["analyzed"] as? Int ?? 0) > 0 && m["completed"] as? Int == items && m["snapshot"] as? Bool == true &&
            m["peakTickets"] as? Int == 1 && (!lifecycle || fixture.lifecyclePassed) &&
            (name != "F" || m["analyzed"] as? Int == max(1, items / 100) && m["restored"] as? Int == items - max(1, items / 100)) :
            m["starts"] as? Int == 0 && m["runs"] as? Int == 0
        fixture.event = nil
        foreground.event = nil
        await fixture.stop()
        try? file.close()
        print("MEMORYSOAK \(name) \(ok ? "PASS" : "INCOMPLETE")")
        exit(ok ? 0 : 1)
    }
}
#endif
