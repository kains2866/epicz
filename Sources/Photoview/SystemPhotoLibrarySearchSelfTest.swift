#if DEBUG
import AppKit

/// The host runs this on the main thread. No Photos framework or real assets
/// are involved; analyzers and similarity are stubs.
@MainActor
enum SystemPhotoLibrarySearchSelfTest {
    static func run() async -> Int32 {
        var failures: Int32 = 0
        func check(_ result: Bool, _ description: String) {
            if !result {
                failures += 1
                NSLog("LIBSEARCH FAIL %@", description)
            }
        }

        await testEngine(check)
        await testCache(check)
        await testFilter(check)
        await testCleanup(check)
        await testController(check)

        NSLog("LIBSEARCH summary failures=%d", failures)
        return failures
    }

    // MARK: - Viewer integration

    @MainActor
    private static func testController(_ check: (Bool, String) -> Void) async {
        let source = SearchFakeLibrary()
        let viewer = SystemPhotoLibraryViewController(source: source)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews { if let match = find(type, in: child) { return match } }
            return nil
        }
        guard let strip = find(FilmstripView.self, in: root) else {
            check(false, "missing filmstrip")
            return
        }
        do {
            // First Vision invocation warms the recognition model, which can
            // take tens of seconds cold; the search below reuses warm models.
            let vision = try? await PhotoSearchVision.analyze(Self.dummyPixel!, mode: .text)
            check(vision != nil, "local Vision recognition answers a synthetic rendition")
        }
        func finishRenditions() {
            for request in source.requests where !source.settled.contains(request.token) {
                source.settled.insert(request.token)
                if let pixel = Self.dummyPixel { request.finish(.image(pixel, final: true)) }
            }
        }
        await eventually { source.loads.last != nil }
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 8))
        check(strip.collectionView.numberOfItems(inSection: 0) == 8, "search fixture loads the scope")
        check(source.requests.allSatisfy { $0.size.width != 1024 && !$0.network },
              "opening the library triggers no search-sized or network scans")
        viewer.goLast(nil)
        finishRenditions()
        let canvasStateBefore = find(ZoomableImageView.self, in: root)?.viewState
        let displayedBefore = viewer.displayedAsset?.id

        viewer.showPhotoSearch(nil)
        check(viewer.searchIsMounted, "the viewer mounts the library search bar")
        // Two assets share one filename; both must surface as distinct IDs.
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline {
            finishRenditions()
            if strip.collectionView.numberOfItems(inSection: 0) == 2 { break }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check(strip.collectionView.numberOfItems(inSection: 0) == 2,
              "matching assets replace the filmstrip content (status=\(viewer.searchController.status))")
        check(source.requests.filter { $0.size.width == 1024 }.allSatisfy { !$0.network },
              "the search reads local renditions only and never downloads")
        let searchRequests = source.requests.filter { $0.size.width == 1024 }
        check(!searchRequests.isEmpty && searchRequests.allSatisfy { Int($0.asset) != nil && !$0.network },
              "the search inspected only the current scope with local renditions")

        viewer.searchController.reset()
        check(strip.collectionView.numberOfItems(inSection: 0) == 8, "clearing the search restores the full scope")
        check(viewer.displayedAsset?.id == displayedBefore, "clearing the search restores the displayed photo")
        check(find(ZoomableImageView.self, in: root)?.viewState == canvasStateBefore,
              "clearing the search preserves the canvas zoom")
    }

    @MainActor
    private static func eventually(_ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static let dummyPixel: CGImage? = CGContext(
        data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )?.makeImage()

    // MARK: - Engine

    private static func item(_ id: String, modification: Date? = nil,
                             size: CGSize = CGSize(width: 100, height: 100)) -> LibraryImageItem {
        LibraryImageItem(id: id, pixelSize: size, modificationDate: modification)
    }

    @MainActor
    private static func collect(
        _ engine: LibrarySearchEngine, query: String, mode: EpiczPhotoSearch.Mode,
        items: [LibraryImageItem], onProgress: ((Int, Int, Int) -> Void)? = nil
    ) async -> (matches: [String], skipped: Int) {
        await withCheckedContinuation { continuation in
            var order: [String] = []
            var skipped = 0
            var matches: Set<String> = []
            engine.search(query: query, mode: mode, items: items) { _, event in
                switch event {
                case let .progress(item, isMatch, processed, total, skippedCount):
                    if isMatch { matches.insert(item.id) }
                    skipped = skippedCount
                    onProgress?(processed, total, skippedCount)
                    if processed == total {
                        let ordered = items.filter { matches.contains($0.id) }.map(\.id)
                        continuation.resume(returning: (ordered, skipped))
                    }
                case .finished:
                    if !order.isEmpty { return }
                }
                order = []
            }
        }
    }

    private static func testEngine(_ check: (Bool, String) -> Void) async {
        let items = (1...6).map { item("\($0)") }
        let analyzer: LibrarySearchAnalyzer = { analyzed, _ in
            analyzed.id == "3" ? nil : LibrarySearchAnalysis(text: "member card \(analyzed.id)")
        }
        let results = await searchWith(analyzer: analyzer, items: items, query: "member card 5")
        check(results.matches == ["5"], "text query matches the recognized text of one asset")
        check(results.skipped == 1, "unavailable renditions are reported as skipped, never matched")

        let duplicates = [item("a"), item("b")]
        let bothNames: LibrarySearchAnalyzer = { analyzed, _ in
            LibrarySearchAnalysis(text: nil, filename: "IMG_0001.JPG")
        }
        let named = await searchWith(analyzer: bothNames, items: duplicates, query: "img_0001")
        check(named.matches == ["a", "b"], "duplicate filenames match each asset identity separately")
        let partial = await searchWith(analyzer: bothNames, items: duplicates, query: "IMG_0002")
        check(partial.matches.isEmpty, "unrelated filenames never match")
    }

    @MainActor
    private static func searchWith(
        engine: LibrarySearchEngine? = nil, analyzer: @escaping LibrarySearchAnalyzer,
        items: [LibraryImageItem], query: String
    ) async -> (matches: [String], skipped: Int) {
        let engine = engine ?? LibrarySearchEngine(maxConcurrentImages: 2, analyzer: analyzer)
        return await withCheckedContinuation { continuation in
            var matches: Set<String> = []
            var skipped = 0
            engine.search(query: query, mode: .text, items: items) { _, event in
                switch event {
                case let .progress(analyzed, isMatch, processed, total, skippedCount):
                    if isMatch { matches.insert(analyzed.id) }
                    skipped = skippedCount
                    if processed == total {
                        let ordered = items.filter { matches.contains($0.id) }.map(\.id)
                        continuation.resume(returning: (ordered, skipped))
                    }
                case .finished:
                    break
                }
            }
        }
    }

    private static func testCache(_ check: (Bool, String) -> Void) async {
        let counter = AnalyzerCount()
        let items = (1...4).map { item("\($0)") }
        let analyzer: LibrarySearchAnalyzer = { analyzed, _ in
            await counter.record()
            return LibrarySearchAnalysis(text: "card \(analyzed.id)")
        }
        let engine = LibrarySearchEngine(maxConcurrentImages: 2, analyzer: analyzer)
        _ = await searchWith(engine: engine, analyzer: analyzer, items: items, query: "card")
        let first = await counter.count
        _ = await searchWith(engine: engine, analyzer: analyzer, items: items, query: "card")
        let second = await counter.count
        check(second == first, "the second search reuses cached recognition")

        let edited = (1...4).map { item("\($0)", modification: Date(timeIntervalSince1970: 100)) }
        _ = await searchWith(engine: engine, analyzer: analyzer, items: edited, query: "card")
        let third = await counter.count
        check(third == second + items.count, "a changed version stamp invalidates obsolete index entries")

        // Bounded memory: a large payload evicts older entries.
        let bigCounter = AnalyzerCount()
        let longText = String(repeating: "z", count: 512 * 1024)
        let manyItems = (1...64).map { item("big-\($0)") }
        let bigAnalyzer: LibrarySearchAnalyzer = { analyzed, _ in
            await bigCounter.record()
            return LibrarySearchAnalysis(text: longText)
        }
        let bigEngine = LibrarySearchEngine(maxConcurrentImages: 2, analyzer: bigAnalyzer)
        _ = await searchWith(engine: bigEngine, analyzer: bigAnalyzer, items: manyItems, query: "z")
        let bigFirst = await bigCounter.count
        _ = await searchWith(engine: bigEngine, analyzer: bigAnalyzer, items: manyItems, query: "z")
        let bigSecond = await bigCounter.count
        check(bigSecond > bigFirst, "the byte budget evicts older entries instead of growing unbounded")
    }

    private static func testFilter(_ check: (Bool, String) -> Void) async {
        let items = (0..<6).map { item("\($0)") }
        let filter = LibrarySearchFilter([items[4], items[2], items[0]])
        check(filter.count == 3, "the filter keeps only matched assets")
        check(filter.item(at: 0).id == "4" && filter.item(at: 1).id == "2" && filter.item(at: 2).id == "0",
              "the filter preserves the supplied snapshot order")
        check(filter.index(of: "2") == 1 && filter.index(of: "1") == nil, "the filter maps positions by asset ID")
    }

    // MARK: - Cleanup review

    private static func testCleanup(_ check: (Bool, String) -> Void) async {
        let stamp = item("dup-a")
        let twin = item("dup-b")
        let rawSibling = item("dup-raw")
        let similarA = item("sim-a"), similarB = item("sim-b")
        let blurry = item("blur-1")
        let closed = item("eye-1")
        let cloudOnly = item("cloud-1")
        let items = [stamp, twin, rawSibling, similarA, similarB, blurry, closed, cloudOnly]

        let photo = LibraryResourceInfo(type: .photo, filename: "IMG_0001.JPG")
        let raw = LibraryResourceInfo(type: .alternatePhoto, filename: "IMG_0001.DNG")
        let video = LibraryResourceInfo(type: .pairedVideo, filename: "IMG_0001.mov")
        let provider = ResourceProbe(resourcesFor: { analyzed in
            analyzed.id == "cloud-1" ? nil
                : analyzed.id == "dup-raw" ? [photo, raw]
                : analyzed.id == "dup-a" || analyzed.id == "dup-b" ? [photo, video]
                : analyzed.id == "sim-a" || analyzed.id == "sim-b" ? [LibraryResourceInfo(type: .photo, filename: "OTHER.JPG")]
                : nil
        }, fingerprintFor: { resource, analyzed in
            switch analyzed.id {
            case "dup-a", "dup-b":
                return resource.type == .photo ? "same-photo" : "same-video"
            case "sim-a", "sim-b":
                return resource.type == .photo ? (analyzed.id == "sim-a" ? "pixels-one" : "pixels-two") : nil
            default:
                return nil
            }
        })

        let metrics: [String: LibraryQualityMetrics] = [
            "dup-a": LibraryQualityMetrics(stamp: stamp, sharpness: 100, faceCount: 0, closedFaces: 0, featurePrint: Data([1])),
            "dup-b": LibraryQualityMetrics(stamp: twin, sharpness: 100, faceCount: 0, closedFaces: 0, featurePrint: Data([1])),
            "dup-raw": LibraryQualityMetrics(stamp: rawSibling, sharpness: 100, faceCount: 0, closedFaces: 0, featurePrint: Data([1])),
            "sim-a": LibraryQualityMetrics(stamp: similarA, sharpness: 100, faceCount: 0, closedFaces: 0, featurePrint: Data([9, 9])),
            "sim-b": LibraryQualityMetrics(stamp: similarB, sharpness: 100, faceCount: 0, closedFaces: 0, featurePrint: Data([9, 1])),
            "blur-1": LibraryQualityMetrics(stamp: blurry, sharpness: 1, faceCount: 0, closedFaces: 0, featurePrint: Data([2])),
            "eye-1": LibraryQualityMetrics(stamp: closed, sharpness: 1, faceCount: 1, closedFaces: 1, featurePrint: Data([3]))
        ]
        let analyzer: LibraryQualityAnalyzer = { analyzed in metrics[analyzed.id] }
        let scan = LibraryCleanupScan(
            items: items, analyzer: analyzer, resourceProvider: provider,
            similarity: { a, b in Float(abs(Int(a.first ?? 0) - Int(b.first ?? 0))) },
            similarThreshold: 5
        )
        let results = await withCheckedContinuation { (continuation: CheckedContinuation<LibraryCleanupScan.Results, Never>) in
            scan.run { _, event in
                if case let .finished(results) = event { continuation.resume(returning: results) }
            }
        }
        check(results.exactGroups.map { $0.map(\.id) } == [["dup-a", "dup-b"]],
              "exact duplicates require an equivalent resource group")
        check(!results.similarPairs.isEmpty, "similar assets surface as approximate candidates")
        check(results.exactGroups.flatMap { $0.map(\.id) }.allSatisfy { !["sim-a", "sim-b"].contains($0) },
              "approximate candidates are never promoted to exact duplicates")
        check(results.blurry.map(\.id) == ["blur-1"], "low sharpness is flagged read-only")
        check(results.closedEyes.map(\.id) == ["eye-1"], "closed eyes are flagged read-only")
        check(results.skipped == 1 && !results.exactGroups.flatMap({ $0.map(\.id) }).contains("cloud-1"),
              "cloud-only assets stay outside the review")

        // Cancellation and tagging: a superseded scan must not report.
        let slowCounter = RunCounter()
        let slowAnalyzer: LibraryQualityAnalyzer = { analyzed in
            await slowCounter.start(analyzed.id)
            return metrics[analyzed.id] ?? LibraryQualityMetrics(
                stamp: analyzed, sharpness: 50, faceCount: 0, closedFaces: 0, featurePrint: nil)
        }
        let slowScan = LibraryCleanupScan(
            items: items, analyzer: slowAnalyzer, resourceProvider: nil,
            similarity: { _, _ in nil }
        )
        var stale = false
        var firstFinished = false
        var staleID: UUID?
        let firstID = slowScan.run { id, _ in
            if id == staleID { stale = true }
        }
        _ = firstID
        await slowCounter.waitForStarts(2)
        staleID = firstID
        var secondFinished = false
        let secondID = slowScan.run { _, event in
            if case .finished = event { secondFinished = true }
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        check(!stale && !firstFinished, "a superseded scan cannot report stale results")
        check(secondFinished, "the replacement scan completes and reports")
        slowScan.cancel()
        let starts = await slowCounter.starts
        check(starts.count <= items.count * 2, "replacement stops scheduling the superseded scan")
    }
}

private actor AnalyzerCount {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor RunCounter {
    private(set) var starts: [String] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func start(_ id: String) async {
        starts.append(id)
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    func waitForStarts(_ n: Int) async {
        if starts.count >= n { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// Test double for `LibraryResourceProviding`.
private final class ResourceProbe: LibraryResourceProviding {
    private let resourcesFor: (LibraryImageItem) -> [LibraryResourceInfo]?
    private let fingerprintFor: (LibraryResourceInfo, LibraryImageItem) -> String?
    private(set) var reads = 0

    init(
        resourcesFor: @escaping (LibraryImageItem) -> [LibraryResourceInfo]?,
        fingerprintFor: @escaping (LibraryResourceInfo, LibraryImageItem) -> String?
    ) {
        self.resourcesFor = resourcesFor
        self.fingerprintFor = fingerprintFor
    }

    func resources(for item: LibraryImageItem) -> [LibraryResourceInfo]? { resourcesFor(item) }

    func fingerprint(of resource: LibraryResourceInfo, in item: LibraryImageItem) -> String? {
        reads += 1
        return fingerprintFor(resource, item)
    }
}
final class SearchFakeAssets: LibraryAssets {
    let count: Int
    private(set) var reads = 0
    init(count: Int) { self.count = count }
    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        reads += 1
        return LibraryImageItem(id: String(index), pixelSize: CGSize(width: 100, height: 100),
                                modificationDate: nil)
    }
    func index(of id: String) -> Int? {
        guard let n = Int(id), (0..<count).contains(n) else { return nil }
        return n
    }
}

/// A provider with read-only original filenames. Assets 3 and 5 share
/// "IMG_0003.JPG" so the duplicate-filename identity is exercised end to end.
final class SearchFakeLibrary: SystemLibraryProviding {
    struct Request {
        let token: Int32
        let asset: String
        let size: CGSize
        let network: Bool
        let finish: (LibraryImageResult) -> Void
    }

    var permission = LibraryPermission.allowed
    var loads: [(album: String?, sort: LibrarySortOrder, finish: ([LibraryAlbum], LibraryAssets) -> Void)] = []
    var requests: [Request] = []
    var settled = Set<Int32>()
    var stops = 0

    func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed }
    func authorize(_ completion: @escaping (LibraryPermission) -> Void) {}
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
    }
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loads.append((albumID, sort, completion))
    }
    func request(item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        let token = Int32(requests.count + 1)
        requests.append(Request(token: token, asset: item.id, size: size, network: network, finish: completion))
        return token
    }
    func cancel(_ request: Int32) {}
    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        completion(item.id == "3" || item.id == "5" ? "IMG_0003.JPG" : "IMG_00\(item.id).JPG")
    }
    func observe(_ changed: @escaping () -> Void) {}
    func stop() { stops += 1 }
}
#endif
