// bash scripts/test_system_photo_library_source.sh [local-video-file]
@testable import Flipic
import AppKit
import AVFoundation
import Photos

private final class Asset: PHAsset, @unchecked Sendable {
    let number: Int
    let revision: TimeInterval
    init(_ number: Int, revision: TimeInterval = 1) {
        self.number = number
        self.revision = revision
        super.init()
    }
    override var localIdentifier: String { "asset-\(number)" }
    override var hasAdjustments: Bool { number == 9_999 }
    override var isFavorite: Bool { false }
    override func canPerform(_ operation: PHAssetEditOperation) -> Bool { number != 2 && operation != .delete }
    override var pixelWidth: Int { 1200 }
    override var pixelHeight: Int { 800 }
    override var mediaType: PHAssetMediaType { number == 8 ? .video : .image }
    override var duration: TimeInterval { number == 8 ? 8 : 0 }
    override var mediaSubtypes: PHAssetMediaSubtype { number == 7 ? .photoLive : [] }
    override var playbackStyle: PHAsset.PlaybackStyle { number == 6 ? .livePhoto : .image }
    override var creationDate: Date? {
        number == 0 ? nil : Date(timeIntervalSinceReferenceDate: Double(number % 4))
    }
    override var modificationDate: Date? { Date(timeIntervalSinceReferenceDate: revision) }
}

private final class Assets: PHFetchResult<PHAsset>, @unchecked Sendable {
    var reads = 0
    var albumOrder: [Int]?
    var revisions: [Int: TimeInterval] = [:]
    override var count: Int { albumOrder?.count ?? 10_000 }
    override func object(at index: Int) -> PHAsset {
        reads += 1
        let number = albumOrder?[index] ?? index
        return Asset(number, revision: revisions[number] ?? 1)
    }
    override func index(of object: PHAsset) -> Int {
        guard let asset = object as? Asset else { return NSNotFound }
        if let albumOrder { return albumOrder.firstIndex(of: asset.number) ?? NSNotFound }
        guard (0..<count).contains(asset.number) else { return NSNotFound }
        return asset.number
    }
}

private final class Album: PHAssetCollection, @unchecked Sendable {
    let id: String
    init(_ id: String) { self.id = id; super.init() }
    override var localIdentifier: String { id }
    override var localizedTitle: String? { "Paris" }
}

private final class Folder: PHCollectionList, @unchecked Sendable {
    override var localizedTitle: String? { "Trips" }
}

private final class Collections: PHFetchResult<PHCollection>, @unchecked Sendable {
    let items: [PHCollection]
    init(_ items: [PHCollection]) { self.items = items; super.init() }
    override var count: Int { items.count }
    override func object(at index: Int) -> PHCollection { items[index] }
}

// PHChange's generic Swift overlay forwards to this Objective-C method. Supply
// details only for the watched fetch, leaving classification to the real observer.
private final class FetchChange: PHChange, @unchecked Sendable {
    private final class Details: PHFetchResultChangeDetails<PHObject>, @unchecked Sendable {
        var incremental = true
        var removed: IndexSet?
        var edited: [PHObject] = []
        var inserted: [PHObject] = []
        override var hasIncrementalChanges: Bool { incremental }
        override var removedIndexes: IndexSet? { removed }
        override var changedObjects: [PHObject] { edited }
        override var insertedObjects: [PHObject] { inserted }
    }

    private let fetch: AnyObject
    private let details = Details()

    init(_ fetch: AnyObject, edited: [PHObject] = [], inserted: [PHObject] = [],
         removed: IndexSet? = nil, incremental: Bool = true) {
        self.fetch = fetch
        details.edited = edited
        details.inserted = inserted
        details.removed = removed
        details.incremental = incremental
        super.init()
    }

    override func __changeDetails(for object: PHFetchResult<AnyObject>) -> PHFetchResultChangeDetails<PHObject>? {
        object === fetch ? details : nil
    }
}

private final class FakePhotos: PhotoKitAccess, @unchecked Sendable {
    var status: PHAuthorizationStatus = .authorized
    var searchLibraryIdentifier: String?
    let indexChanges = IndexChanges()
    func photosIndexChanges(since checkpoint: Data?, libraryIdentifier: String) -> PhotoSearchIndex.PhotosChanges? {
        precondition(!Thread.isMainThread && libraryIdentifier == searchLibraryIdentifier)
        return indexChanges.changes(since: checkpoint)
    }
    var prompts = 0
    let assets = Assets()
    let dateAssets = Assets()
    var dateDescriptors: [NSSortDescriptor] = []
    var filenames = [1: "IMG_2.JPG", 2: "IMG_2.JPG", 3: "IMG_1.JPG", 7: "IMG_10.JPG", 4: ""]
    private let filenameLock = NSLock()
    private var filenameReadCount = 0
    var filenameReads: Int { filenameLock.withLock { filenameReadCount } }
    var onFilename: (() -> Void)?
    func originalSize(for asset: PHAsset) -> CGSize? { CGSize(width: 3000, height: 4000) }
    func originalFilename(for asset: PHAsset) -> String? {
        precondition(!Thread.isMainThread)
        filenameLock.withLock { filenameReadCount += 1 }
        onFilename?()
        return filenames[(asset as! Asset).number]
    }
    var queried: [String?] = []
    var cancellations: [Int32] = []
    var observer: PHPhotoLibraryChangeObserver?
    weak var rootFetch: Collections?
    weak var folderFetch: Collections?
    var registrations = 0
    let albumFetchStarted = DispatchSemaphore(value: 0)
    let releaseAlbumFetch = DispatchSemaphore(value: 0)
    var delayAlbumFetch = false
    let imageStarted = DispatchSemaphore(value: 0)
    let releaseStart = DispatchSemaphore(value: 0)
    var delayStart = false
    var targetSize: CGSize?
    var options: PHImageRequestOptions?
    var result: ((NSImage?, [AnyHashable: Any]?) -> Void)?
    var onAnalysis: (() -> Void)?
    var liveOptions: PHLivePhotoRequestOptions?
    var liveResult: ((PHLivePhoto?, [AnyHashable: Any]?) -> Void)?
    var videoOptions: PHVideoRequestOptions?
    var videoResult: ((AVPlayerItem?, [AnyHashable: Any]?) -> Void)?
    var unavailable: Set<Int> = []

    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) {
        prompts += 1
        callback(.limited)
    }
    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> {
        precondition(!Thread.isMainThread)
        let fetch = Collections(folder == nil ? [Album("one"), Folder()] : [Album("two")])
        if folder == nil { rootFetch = fetch } else { folderFetch = fetch }
        if folder == nil && delayAlbumFetch {
            albumFetchStarted.signal()
            precondition(releaseAlbumFetch.wait(timeout: .now() + 3) == .success)
        }
        return fetch
    }
    func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> {
        precondition(!Thread.isMainThread)
        queried.append(album?.localIdentifier)
        dateDescriptors = sortDescriptors
        return sortDescriptors.isEmpty ? assets : dateAssets
    }
    func asset(id: String) -> PHAsset? {
        guard let number = Int(id.dropFirst("asset-".count)), !unavailable.contains(number) else { return nil }
        return Asset(number, revision: assets.revisions[number] ?? 1)
    }
    var beforeTransaction: (() throws -> Void)?
    var transactions = 0
    func transact(_ changes: @escaping () throws -> Void) throws {
        transactions += 1
        try beforeTransaction?()
        try changes()
    }
    var batchFetches = 0
    func assets(ids: [String]) -> PHFetchResult<PHAsset> {
        batchFetches += 1
        let result = Assets()
        result.albumOrder = ids.compactMap { Int($0.dropFirst("asset-".count)) }.filter { !unavailable.contains($0) }
        result.revisions = assets.revisions
        return result
    }
    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 {
        precondition(!Thread.isMainThread)
        if options.deliveryMode == .highQualityFormat, let onAnalysis {
            onAnalysis()
            return PHInvalidImageRequestID
        }
        targetSize = size
        self.options = options
        self.result = result
        imageStarted.signal()
        if delayStart { precondition(releaseStart.wait(timeout: .now() + 3) == .success) }
        return 42
    }
    func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                          result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 {
        precondition(!Thread.isMainThread && asset.localIdentifier == "asset-7")
        targetSize = size
        liveOptions = options
        liveResult = result
        imageStarted.signal()
        if delayStart { precondition(releaseStart.wait(timeout: .now() + 3) == .success) }
        return 43
    }
    func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                      result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 {
        precondition(!Thread.isMainThread && asset.localIdentifier == "asset-8")
        videoOptions = options
        videoResult = result
        imageStarted.signal()
        if delayStart { precondition(releaseStart.wait(timeout: .now() + 3) == .success) }
        return 44
    }
    func cancel(_ id: Int32) { cancellations.append(id) }
    func register(_ observer: PHPhotoLibraryChangeObserver) { registrations += 1; self.observer = observer }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) {
        precondition(self.observer === observer)
        self.observer = nil
    }
}

private final class IndexChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var current = PhotoSearchIndex.PhotosChanges(token: Data([1]), deleted: [])

    func changes(since checkpoint: Data?) -> PhotoSearchIndex.PhotosChanges? {
        lock.withLock { current.token == checkpoint ? nil : current }
    }

    func delete(_ id: String) {
        lock.withLock { current = .init(token: Data([2]), deleted: [id]) }
    }
}

@main
private struct ProviderTests {
    static func wait(line: UInt = #line, _ finished: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !finished() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.003))
        }
        precondition(finished(), "timed out waiting for callback at line \(line)")
    }

    static func testSorting() {
        let photos = FakePhotos()
        let source: SystemLibraryProviding = SystemPhotoLibrarySource(access: photos)
        let albumOrder = [7, 2, 4, 1, 3, 0]
        photos.assets.albumOrder = albumOrder

        func load(_ sort: LibrarySortOrder) -> LibraryAssets {
            var snapshot: LibraryAssets?
            source.load(albumID: "two", sort: sort) { _, assets in
                precondition(Thread.isMainThread)
                snapshot = assets
            }
            wait { snapshot != nil }
            return snapshot!
        }
        func check(_ snapshot: LibraryAssets, _ numbers: [Int]) {
            let expected = numbers.map { "asset-\($0)" }
            let actual = (0..<snapshot.count).map { snapshot.item(at: $0).id }
            precondition(actual == expected, "expected \(expected), got \(actual)")
            for (index, id) in expected.enumerated() { precondition(snapshot.index(of: id) == index) }
            precondition(snapshot.index(of: "asset-99") == nil)
        }
        for reversed in [false, true] {
            let reads = photos.assets.reads
            let snapshot = load(LibrarySortOrder(reversed: reversed))
            precondition(photos.assets.reads == reads, "library order must stay lazy")
            let expected = reversed ? Array(albumOrder.reversed()) : albumOrder
            check(snapshot, expected)
            let before = photos.batchFetches
            let positions = snapshot.positions(of: ["asset-2", "asset-7", "asset-99"])
            precondition(positions == [expected.firstIndex(of: 2)!: "asset-2", expected.firstIndex(of: 7)!: "asset-7"])
            precondition(photos.batchFetches == before + 1, "one batch resolves selection membership in the album")
        }
        for reversed in [false, true] {
            // Assets 7 and 3 share a date. Preserve the order returned by the fetch.
            let expected = reversed ? [0, 4, 1, 2, 7, 3] : [7, 3, 2, 1, 4, 0]
            photos.dateAssets.albumOrder = expected
            let reads = photos.assets.reads + photos.dateAssets.reads
            let snapshot = load(LibrarySortOrder(key: .captureDate, reversed: reversed))
            precondition(photos.assets.reads + photos.dateAssets.reads == reads, "date sort enumerated assets")
            let keys = photos.dateDescriptors.map(\.key)
            precondition(keys == ["creationDate"], "native date fetch requires creationDate alone, got \(keys)")
            precondition(photos.dateDescriptors.map(\.ascending) == [reversed])
            check(snapshot, expected)
        }
        precondition(photos.filenameReads == 0)
        for reversed in [false, true] {
            check(load(LibrarySortOrder(key: .name, reversed: reversed)),
                  reversed ? [7, 2, 1, 3, 4, 0] : [3, 1, 2, 7, 0, 4])
        }
        precondition(photos.filenameReads == albumOrder.count, "warm sort re-read resource names")
        precondition(photos.queried.allSatisfy { $0 == "two" })
        photos.filenames[2] = "IMG_20.JPG"
        photos.assets.revisions[2] = 2
        check(load(LibrarySortOrder(key: .name)), [3, 1, 7, 2, 0, 4])
        precondition(photos.filenameReads == albumOrder.count + 1, "only the edited asset needs a resource lookup")

        var changes = 0
        source.observe { ids in precondition(ids == nil); changes += 1 }
        photos.filenames[0] = "IMG_0.JPG"
        // An empty change has no matching fetch details under full access.
        photos.observer?.photoLibraryDidChange(PHChange())
        var drained = false
        DispatchQueue.main.async { drained = true }
        wait { drained }
        precondition(changes == 0, "unrelated changes should not invalidate the album")
        // Limited access requires revalidation even without incremental fetch details.
        photos.status = .limited
        photos.observer?.photoLibraryDidChange(PHChange())
        wait { changes == 1 }
        photos.status = .authorized
        check(load(LibrarySortOrder(key: .name)), [0, 3, 1, 7, 2, 4])
        precondition(photos.filenameReads == 2 * albumOrder.count + 1)
        source.stop()

        let indexing = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var providerQueue: OperationQueue?
        let reads = photos.filenameReads
        photos.onFilename = {
            if photos.filenameReads == reads + 1 {
                providerQueue = OperationQueue.current
                indexing.signal()
                precondition(resume.wait(timeout: .now() + 3) == .success)
            }
        }
        source.load(albumID: nil, sort: LibrarySortOrder(key: .name)) { _, _ in
            preconditionFailure("obsolete sort delivered")
        }
        precondition(indexing.wait(timeout: .now() + 3) == .success)
        var replacement: LibraryAssets?
        source.load(albumID: "two") { _, assets in replacement = assets }
        resume.signal()
        providerQueue!.waitUntilAllOperationsAreFinished()
        wait { replacement != nil }
        precondition(photos.filenameReads == reads + 1, "obsolete sort continued indexing filenames")
        check(replacement!, albumOrder)

        photos.onFilename = nil
        photos.assets.albumOrder = Array(0..<40_000)
        photos.dateAssets.albumOrder = photos.assets.albumOrder
        photos.filenames.merge(Dictionary(uniqueKeysWithValues: (10..<50_003).map {
            ($0, "IMG_\(($0 * 7_919) % 100_003).JPG")
        }), uniquingKeysWith: { original, _ in original })
        let assetReads = photos.assets.reads + photos.dateAssets.reads
        let cold = photos.filenameReads
        precondition(load(LibrarySortOrder(key: .captureDate)).count == 40_000)
        precondition(photos.assets.reads + photos.dateAssets.reads == assetReads && photos.filenameReads == cold)
        for reversed in [false, true] {
            photos.dateDescriptors = []
            let expected = reversed ? [4, 2, 3, 1, 7, 0] : [0, 7, 1, 3, 2, 4]
            photos.dateAssets.albumOrder = expected
            let reads = photos.assets.reads + photos.dateAssets.reads
            let snapshot = load(LibrarySortOrder(key: .modificationDate, reversed: reversed))
            precondition(photos.assets.reads + photos.dateAssets.reads == reads, "modification sort enumerated assets")
            let descriptors = photos.dateDescriptors
            precondition(descriptors.count == 1 && descriptors[0].key == "modificationDate"
                             && descriptors[0].ascending == reversed,
                         "PhotoKit must order by modification date: \(descriptors.map { ($0.key as Any, $0.ascending) })")
            check(snapshot, expected)
        }
        let name = LibrarySortOrder(key: .name)
        let coldStart = ProcessInfo.processInfo.systemUptime
        precondition(load(name).count == 40_000 && photos.filenameReads == cold + 40_000)
        let warmStart = ProcessInfo.processInfo.systemUptime
        precondition(load(name).count == 40_000 && photos.filenameReads == cold + 40_000)
        print(String(format: "40,000 synthetic assets: cold %.3fs, warm %.3fs, 40,000/0 filename reads",
                     warmStart - coldStart, ProcessInfo.processInfo.systemUptime - warmStart))
        photos.assets.albumOrder = Array(0..<50_003)
        precondition(load(name).count == 50_003)
        let overLimit = photos.filenameReads
        precondition(load(name).count == 50_003 && photos.filenameReads == overLimit + 3)
    }

    static func testForegroundWhileChangingSort() {
        let photos = FakePhotos()
        photos.assets.albumOrder = Array(0..<40_000)
        let source = SystemPhotoLibrarySource(access: photos)
        let filenameStarted = DispatchSemaphore(value: 0)
        let releaseFilename = DispatchSemaphore(value: 0)
        photos.onFilename = {
            filenameStarted.signal()
            _ = releaseFilename.wait(timeout: .now() + 4)
        }
        defer {
            releaseFilename.signal()
            releaseFilename.signal()
            source.stop()
        }
        let byName = LibrarySortOrder(key: .name)
        source.load(albumID: nil, sort: byName) { _, _ in preconditionFailure("obsolete sort delivered") }
        precondition(filenameStarted.wait(timeout: .now() + 2) == .success)
        source.load(albumID: "two", sort: byName) { _, _ in preconditionFailure("obsolete album delivered") }
        let overlappingLookups = filenameStarted.wait(timeout: .now() + .milliseconds(100)) == .success

        let replacedAt = ProcessInfo.processInfo.systemUptime
        var dated: LibraryAssets?
        source.load(albumID: "two", sort: LibrarySortOrder(key: .captureDate)) { _, assets in dated = assets }
        let item = LibraryImageItem(asset: Asset(0))
        let request = source.request(item: item, size: CGSize(width: 30, height: 30), network: false,
                                     progress: { _ in }, completion: { _ in })
        let imageStarted = photos.imageStarted.wait(timeout: .now() + 1) == .success
        let imageLatency = ProcessInfo.processInfo.systemUptime - replacedAt
        let deadline = Date().addingTimeInterval(1)
        while dated == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.003))
        }
        let dateLatency = ProcessInfo.processInfo.systemUptime - replacedAt
        print(String(format: "Held filename lookup: duplicate lookup %@; image %.3fs (started: %@); date %.3fs (completed: %@)",
                     String(overlappingLookups), imageLatency, String(imageStarted), dateLatency, String(dated != nil)))
        source.cancel(request)
        precondition(imageStarted && dated != nil, "obsolete name indexing blocked foreground browsing and the replacement date sort")
        precondition(!overlappingLookups && photos.filenameReads == 1, "superseded name sorts launched independent filename lookups")
    }

    static func testForegroundDuringSearchIndexing() {
        let photos = FakePhotos()
        let source = SystemPhotoLibrarySource(access: photos)
        let analysisStarted = DispatchSemaphore(value: 0)
        let releaseAnalysis = DispatchSemaphore(value: 0)
        photos.onAnalysis = {
            analysisStarted.signal()
            _ = releaseAnalysis.wait(timeout: .now() + 3)
        }
        photos.onFilename = photos.onAnalysis
        defer {
            releaseAnalysis.signal()
            releaseAnalysis.signal()
            source.stop()
        }
        let size = CGSize(width: 30, height: 30)
        _ = source.requestLocalAnalysis(item: LibraryImageItem(asset: Asset(0)), size: size) { _ in }
        precondition(analysisStarted.wait(timeout: .now() + 1) == .success)
        source.analysisFilename(for: LibraryImageItem(asset: Asset(1))) { _ in }
        precondition(analysisStarted.wait(timeout: .now() + 1) == .success)
        let started = ProcessInfo.processInfo.systemUptime
        _ = source.request(item: LibraryImageItem(asset: Asset(2)), size: size, network: false,
                           progress: { _ in }, completion: { _ in })
        let foregroundStarted = photos.imageStarted.wait(timeout: .now() + 1) == .success
        print(String(format: "Held analysis image and filename lookups: foreground image %.3fs (started: %@)",
                     ProcessInfo.processInfo.systemUptime - started, String(foregroundStarted)))
        precondition(foregroundStarted, "search indexing occupied both browsing slots")
    }

    static func testChangedIDs() {
        let photos = FakePhotos()
        let source = SystemPhotoLibrarySource(access: photos)
        defer { source.stop() }
        var callbacks: [Set<String>?] = []
        source.observe { ids in
            precondition(Thread.isMainThread)
            callbacks.append(ids)
        }
        var loaded = false
        source.load(albumID: "two") { _, _ in loaded = true }
        wait { loaded }
        guard let observer = photos.observer, let albums = photos.folderFetch else {
            preconditionFailure("missing observer or nested album fetch")
        }
        func expect(_ change: PHChange, _ expected: [Set<String>?], line: UInt = #line) {
            callbacks.removeAll()
            observer.photoLibraryDidChange(change)
            var drained = false
            DispatchQueue.main.async { drained = true }
            wait { drained }
            precondition(callbacks == expected, "change at line \(line): expected \(expected), got \(callbacks)")
        }
        let edits = FetchChange(photos.assets, edited: [Asset(7), Asset(3), Asset(7)], inserted: [Asset(10_001)], removed: [])
        expect(edits, [["asset-3", "asset-7"]])
        expect(FetchChange(photos.assets, inserted: [Asset(10_001)]), [[]])
        expect(FetchChange(albums, edited: [Album("two")]), [[]])
        expect(FetchChange(photos.dateAssets, edited: [Asset(3)]), [])
        expect(FetchChange(photos.assets, edited: [Asset(3)], removed: IndexSet(integer: 0)), [nil])
        expect(FetchChange(photos.assets, incremental: false), [nil])
        photos.status = .limited
        expect(edits, [nil])
        photos.status = .denied
        expect(edits, [nil])
        print("PhotoKit observer changed-ID checks passed")
    }

    static func testPhotosChangeObservation() {
        let photos = FakePhotos()
        photos.searchLibraryIdentifier = "synthetic library"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let index = PhotoSearchIndex(root: folder)
        let source = SystemPhotoLibrarySource(access: photos, photoSearchIndex: index)
        defer {
            source.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        source.observe { _ in }
        guard let lease = source.searchIndexSourceForScan(), let scan = lease.beginScan() else {
            preconditionFailure("missing synthetic search index source")
        }
        var finished = false
        Task { @MainActor in
            // Seed the initial checkpoint through the same fake used by the source.
            do {
                try await lease.synchronizePhotos { photos.photosIndexChanges(since: $0, libraryIdentifier: "synthetic library") }
            } catch {
                preconditionFailure("could not seed the synthetic search checkpoint: \(error)")
            }
            await scan.remember(.init(text: "to delete"), asset: "asset-0", version: "1")
            await scan.remember(.init(text: "to keep"), asset: "asset-1", version: "1")
            photos.indexChanges.delete("asset-0")
            photos.observer?.photoLibraryDidChange(PHChange())
            let deadline = Date().addingTimeInterval(2)
            repeat {
                guard let refreshed = lease.beginScan() else { break }
                let removed = await refreshed.analysis(asset: "asset-0", version: "1")
                let kept = await refreshed.analysis(asset: "asset-1", version: "1")
                if removed == nil, kept?.text == "to keep" {
                    finished = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            } while Date() < deadline
        }
        wait { finished }
    }

    static func testLiveRequests() {
        let photos = FakePhotos()
        let source = SystemPhotoLibrarySource(access: photos)
        photos.assets.albumOrder = [7, 2, 6]
        var snapshot: LibraryAssets?
        source.load(albumID: nil) { _, assets in snapshot = assets }
        wait { snapshot != nil }
        precondition(snapshot?.item(at: 0).isLivePhoto == true && snapshot?.item(at: 1).isLivePhoto == false)
        precondition(snapshot?.item(at: 2).isLivePhoto == true, "playback style identifies motion even without the subtype")
        precondition(photos.liveOptions == nil && photos.options == nil)

        let size = CGSize(width: 640, height: 420)
        var events: [String] = []
        func request(_ id: String, network: Bool) -> Int32 {
            source.requestLivePhoto(LibraryImageItem(asset: photos.asset(id: id)!), size: size, network: network, progress: { value in
                precondition(Thread.isMainThread && value == 0.25)
                events.append("progress")
            }, completion: { result in
                precondition(Thread.isMainThread)
                switch result {
                case .cloud: events.append("cloud")
                case .failure: events.append("failure")
                case .missingResource: events.append("missingResource")
                case .photo: preconditionFailure("fake should not produce a playable photo")
                }
            })
        }
        func started(network: Bool) {
            precondition(photos.imageStarted.wait(timeout: .now() + 3) == .success)
            precondition(photos.targetSize == size && photos.liveOptions?.version == .current)
            precondition(photos.liveOptions?.deliveryMode == .highQualityFormat && photos.liveOptions?.isNetworkAccessAllowed == network)
        }
        _ = request("asset-2", network: false)
        wait { events == ["failure"] }
        precondition(photos.liveOptions == nil)
        _ = request("asset-7", network: false)
        started(network: false)
        precondition(photos.liveOptions?.progressHandler == nil)
        photos.liveResult?(nil, [PHImageResultIsDegradedKey: true])
        let needsNetwork = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue)
        photos.liveResult?(nil, [PHImageErrorKey: needsNetwork])
        photos.liveResult?(nil, [PHImageCancelledKey: true])
        wait { events == ["failure", "cloud"] }

        _ = request("asset-7", network: true)
        started(network: true)
        var stop = ObjCBool(false)
        photos.liveOptions?.progressHandler?(0.25, nil, &stop, nil)
        photos.liveResult?(nil, [PHImageResultIsInCloudKey: true])
        wait { events == ["failure", "cloud", "progress", "failure"] }

        _ = request("asset-7", network: false)
        started(network: false)
        let missing = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.missingResource.rawValue)
        photos.liveResult?(nil, [PHImageErrorKey: missing, PHImageResultIsInCloudKey: true])
        wait { events.last == "cloud" }

        _ = request("asset-7", network: true)
        started(network: true)
        photos.liveResult?(nil, [PHImageErrorKey: missing, PHImageResultIsInCloudKey: true])
        wait { events.last == "missingResource" }

        photos.delayStart = true
        let token = request("asset-7", network: true)
        started(network: true)
        source.cancel(token)
        photos.liveOptions?.progressHandler?(0.25, nil, &stop, nil)
        photos.liveResult?(nil, [PHImageCancelledKey: true])
        photos.releaseStart.signal()
        wait { photos.cancellations == [43] }
        precondition(events == ["failure", "cloud", "progress", "failure", "cloud", "missingResource"])
        source.stop()
    }

    static func testVideoRequests(file: URL) {
        let options = LibraryAssetFetch.visible()
        precondition(!options.includeHiddenAssets)
        for (type, hidden, expected) in [(PHAssetMediaType.image, false, true), (.video, false, true),
                                         (.video, true, false), (.image, true, false), (.audio, false, false)] {
            precondition(options.predicate?.evaluate(with: ["mediaType": type.rawValue, "hidden": hidden]) == expected)
        }
        precondition(LibraryPhotoFilename.original(in: [(.pairedVideo, "live.mov"), (.video, "clip.mp4")], mediaType: .video) == "clip.mp4")
        let photos = FakePhotos()
        photos.status = .limited
        photos.assets.albumOrder = [7, 8, 2]
        let source = SystemPhotoLibrarySource(access: photos)
        var snapshot: LibraryAssets?
        for album in [nil, "two"] as [String?] {
            snapshot = nil
            source.load(albumID: album) { _, assets in snapshot = assets }
            wait { snapshot != nil }
            precondition(snapshot?.item(at: 0).isLivePhoto == true)
            precondition(snapshot?.item(at: 1).videoDuration == 8 && snapshot?.index(of: "asset-8") == 1,
                         "independent video is part of all-assets and scoped album enumeration")
        }
        guard let provider = (source as Any) as? LibraryVideoProviding, let snapshot else {
            preconditionFailure("the production source must provide video player items")
        }
        let video = snapshot.item(at: 1)
        let localThumbnail = source.request(item: video, size: CGSize(width: 60, height: 40), network: true,
                                            progress: { _ in }, completion: { _ in })
        precondition(photos.imageStarted.wait(timeout: .now() + 3) == .success)
        precondition(photos.options?.isNetworkAccessAllowed == false, "video poster/thumbnail never requests network")
        source.cancel(localThumbnail)
        wait { photos.cancellations == [42] }
        var events: [String] = []
        let fixture = AVPlayerItem(url: file)
        func start(_ item: LibraryImageItem, network: Bool) -> Int32 {
            provider.requestVideo(item, network: network, progress: { value in
                precondition(Thread.isMainThread && value == 0.25)
                events.append("progress")
            }, completion: { result in
                precondition(Thread.isMainThread)
                switch result {
                case .item(let item): precondition(item === fixture); events.append("item")
                case .cloud: events.append("cloud")
                case .failure: events.append("failure")
                }
            })
        }
        func started(network: Bool) {
            precondition(photos.imageStarted.wait(timeout: .now() + 3) == .success)
            precondition(photos.videoOptions?.version == .current && photos.videoOptions?.isNetworkAccessAllowed == network)
        }
        _ = start(snapshot.item(at: 0), network: false)
        wait { events == ["failure"] }
        precondition(photos.videoOptions == nil)
        photos.unavailable = [8]
        _ = start(video, network: true)
        wait { events.count == 2 }
        precondition(events.last == "failure" && photos.videoOptions == nil)
        photos.unavailable = []
        _ = start(video, network: false)
        started(network: false)
        precondition(photos.videoOptions?.progressHandler == nil)
        photos.videoResult?(nil, [PHImageErrorKey: NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue)])
        wait { events.last == "cloud" }
        _ = start(video, network: true)
        started(network: true)
        var stop = ObjCBool(false)
        photos.videoOptions?.progressHandler?(0.25, nil, &stop, nil)
        photos.videoResult?(fixture, nil)
        wait { events.suffix(2) == ["progress", "item"] }
        _ = start(video, network: false)
        started(network: false)
        photos.assets.revisions[8] = 2
        photos.videoResult?(fixture, nil)
        wait { events.last == "failure" }
        photos.assets.revisions[8] = 1
        photos.delayStart = true
        let token = start(video, network: true)
        started(network: true)
        source.cancel(token)
        photos.videoResult?(fixture, nil)
        photos.releaseStart.signal()
        wait { photos.cancellations == [42, 44] }
        precondition(events == ["failure", "failure", "cloud", "progress", "item", "failure"])
        source.stop()
    }

    static func testPropertyTransactions() {
        let photos = FakePhotos()
        let source = SystemPhotoLibrarySource(access: photos)
        let items = [3, 1].map { LibraryImageItem(asset: Asset($0)) }
        let mixed = items + [LibraryImageItem(asset: Asset(2))]
        precondition(source.canPerform(.properties, on: items) && !source.canPerform(.properties, on: mixed))
        precondition(!source.canPerform(.delete, on: items) && !source.canPerform(.properties, on: []))
        precondition(source.canPerform(.content, on: items))
        for number in [6, 7, 8] {
            precondition(!source.canPerform(.content, on: [LibraryImageItem(asset: Asset(number))]),
                         "the still editor must reject live and video assets even when PhotoKit permits content changes")
        }
        func run(_ expected: [LibraryImageItem], change: @escaping ([PHAsset]) throws -> Void) -> Bool {
            var result: Bool?
            source.performProductionWrite(items: expected, completion: {
                precondition(Thread.isMainThread && result == nil)
                result = $0
            }, changes: change)
            wait { result != nil }
            return result!
        }
        let unexpected: ([PHAsset]) -> Void = { _ in preconditionFailure("invalid targets reached the transaction") }
        precondition(!run(mixed, change: unexpected) && photos.transactions == 0)
        photos.status = .limited
        precondition(run(items) { assets in precondition(assets.map(\.localIdentifier) == items.map(\.id)) })
        photos.beforeTransaction = { photos.unavailable.insert(1) }
        precondition(!run(items, change: unexpected))
        photos.unavailable = []
        photos.beforeTransaction = { photos.assets.revisions[3] = 2 }
        precondition(!run(items, change: unexpected))
        photos.assets.revisions = [:]
        photos.beforeTransaction = { photos.status = .denied }
        precondition(!run(items, change: unexpected))
        photos.status = .authorized
        photos.beforeTransaction = { throw CocoaError(.userCancelled) }
        precondition(!run(items, change: unexpected))
        photos.beforeTransaction = nil
        precondition(!run(items) { _ in throw CocoaError(.featureUnsupported) })
    }

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--sort-only" {
            testSorting()
            testForegroundWhileChangingSort()
            testForegroundDuringSearchIndexing()
            print("PhotoKit sort provider checks passed")
            return
        }
        if CommandLine.arguments.dropFirst().first == "--live-only" {
            testLiveRequests()
            print("Live Photo provider checks passed")
            return
        }
        testPropertyTransactions()
        testSorting()
        testForegroundWhileChangingSort()
        testForegroundDuringSearchIndexing()
        testChangedIDs()
        testPhotosChangeObservation()
        testLiveRequests()
        if let path = CommandLine.arguments.dropFirst().first { testVideoRequests(file: URL(fileURLWithPath: path)) }
        let photos = FakePhotos()
        let source: SystemLibraryProviding = SystemPhotoLibrarySource(access: photos)
        photos.status = .notDetermined
        var changes = 0
        source.observe { _ in changes += 100 }
        precondition(photos.registrations == 0)
        for (status, expected): (PHAuthorizationStatus, LibraryPermission) in [
            (.authorized, .allowed), (.limited, .allowed), (.denied, .denied),
            (.restricted, .restricted), (.notDetermined, .allowed)
        ] {
            photos.status = status
            var permission: LibraryPermission?
            source.authorize { precondition(Thread.isMainThread); permission = $0 }
            precondition(permission == nil)
            wait { permission != nil }
            precondition(permission == expected)
        }
        precondition(photos.prompts == 1 && source.permission == .unknown)
        photos.status = .authorized

        func load(_ id: String?) -> ([LibraryAlbum], LibraryAssets) {
            var loaded: ([LibraryAlbum], LibraryAssets)?
            source.load(albumID: id) { precondition(Thread.isMainThread); loaded = ($0, $1) }
            precondition(loaded == nil)
            wait { loaded != nil }
            return loaded!
        }
        photos.delayAlbumFetch = true
        source.load(albumID: "obsolete") { _, _ in preconditionFailure("superseded album delivered") }
        precondition(photos.albumFetchStarted.wait(timeout: .now() + 3) == .success)
        photos.delayAlbumFetch = false
        // Supersede the running load before it can finish its first PhotoKit fetch.
        DispatchQueue.main.async { photos.releaseAlbumFetch.signal() }
        let (albums, snapshot) = load(nil)
        precondition(albums.map(\.id) == ["one", "two"])
        precondition(albums.map(\.title) == ["Paris", "Trips / Paris"])
        precondition(snapshot.count == 10_000 && photos.assets.reads == 0)
        precondition(photos.rootFetch != nil && photos.folderFetch != nil, "watch nested album membership for snapshot lifetime")
        let item = snapshot.item(at: 9_999)
        precondition(item.id == "asset-9999" && item.pixelSize == CGSize(width: 1200, height: 800))
        precondition(item.modificationDate == Date(timeIntervalSinceReferenceDate: 1))
        precondition(snapshot.index(of: item.id) == 9_999 && snapshot.index(of: "asset-10000") == nil)
        precondition(photos.assets.reads == 1)

        photos.status = .limited
        precondition(source.permission == .allowed && source.isCurrent(item))
        photos.unavailable.insert(9_999)
        precondition(source.permission == .allowed && !source.isCurrent(item) && changes == 0,
                     "the live asset lookup rejects assets removed from limited access before notification")
        photos.unavailable.remove(9_999)
        photos.assets.revisions[9_999] = 2
        precondition(!source.isCurrent(item), "a newly fetched revision cannot validate cached pixels")
        photos.assets.revisions[9_999] = 1
        photos.status = .authorized

        precondition(load("two").1.count == 10_000 && load("removed").1.count == 0)
        photos.status = .denied
        precondition(load(nil).1.count == 0 && photos.queried == [nil, "two"])
        photos.status = .authorized

        precondition(photos.registrations == 1)
        source.observe { _ in precondition(Thread.isMainThread); changes += 1 }
        precondition(photos.registrations == 1)
        photos.observer?.photoLibraryDidChange(PHChange())
        precondition(changes == 0)
        wait { changes == 1 }

        let size = CGSize(width: 40, height: 30)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        var events: [String] = []
        func start(_ network: Bool, target: CGSize = size) -> Int32 {
            source.request(item: item, size: target, network: network, progress: {
                precondition(Thread.isMainThread && $0 == 0.5)
                events.append("progress")
            }, completion: {
                precondition(Thread.isMainThread)
                switch $0 {
                case .image(_, let final): events.append(final ? "final" : "preview")
                case .cloud: events.append("cloud")
                case .failure: events.append("failure")
                }
            })
        }
        func started(_ network: Bool) {
            precondition(photos.imageStarted.wait(timeout: .now() + 3) == .success)
            precondition(photos.options?.version == .current && photos.options?.isNetworkAccessAllowed == network)
            precondition(photos.options?.isSynchronous == false)
        }
        precondition(item.hasAdjustments)
        _ = source.requestLocalAnalysis(item: item, size: size) {
            precondition(Thread.isMainThread)
            if case .image(_, final: true) = $0 { events.append("analysis") }
        }
        started(false)
        precondition(photos.options?.deliveryMode == .highQualityFormat)
        photos.result?(image, nil)
        wait { events == ["analysis"] }
        events = []
        photos.options = nil
        photos.assets.revisions[9_999] = 2
        _ = start(false, target: PHImageManagerMaximumSize)
        wait { events == ["failure"] }
        precondition(photos.options == nil, "a stale asset revision must be rejected before requesting pixels")
        events.removeAll()
        photos.assets.revisions[9_999] = 1
        let original = source.request(item: item, size: size, version: .original, resize: .exact,
                                      network: false, progress: { _ in }, completion: { _, _ in })
        precondition(photos.imageStarted.wait(timeout: .now() + 3) == .success)
        precondition(photos.options?.version == .original && photos.options?.resizeMode == .exact && photos.targetSize == size)
        source.cancel(original)
        wait { photos.cancellations == [42] }
        photos.cancellations.removeAll()
        _ = start(false, target: PHImageManagerMaximumSize)
        started(false)
        precondition(photos.targetSize == PHImageManagerMaximumSize)
        photos.result?(image, [PHImageResultIsDegradedKey: true])
        photos.result?(nil, [PHImageResultIsInCloudKey: true])
        wait { events == ["preview", "cloud"] }
        _ = start(true, target: PHImageManagerMaximumSize)
        started(true)
        precondition(photos.targetSize == PHImageManagerMaximumSize)
        var stop = ObjCBool(false)
        photos.options?.progressHandler?(0.5, nil, &stop, nil)
        photos.result?(image, nil)
        photos.result?(nil, [PHImageErrorKey: NSError(domain: "fixture", code: 1)])
        wait { events == ["preview", "cloud", "progress", "final"] }

        _ = start(true)
        started(true)
        photos.result?(nil, [PHImageResultIsInCloudKey: true, PHImageErrorKey: NSError(domain: "offline", code: 1)])
        wait { events.last == "failure" }
        _ = start(false)
        started(false)
        let needsNetwork = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue)
        photos.result?(nil, [PHImageErrorKey: needsNetwork])
        wait { events.last == "cloud" }

        for cloudInfo: [AnyHashable: Any] in [
            [PHImageResultIsDegradedKey: true, PHImageResultIsInCloudKey: true],
            [PHImageResultIsDegradedKey: true, PHImageErrorKey: needsNetwork]
        ] {
            events.removeAll()
            _ = start(false)
            started(false)
            photos.result?(image, cloudInfo)
            photos.result?(image, nil) // A late final must be ignored after cloud.
            var drained = false
            DispatchQueue.main.async { drained = true }
            wait { drained }
            precondition(events == ["preview", "cloud"], "expected preview then cloud, got \(events)")
        }

        events.removeAll()
        _ = start(true)
        started(true)
        photos.result?(image, [PHImageResultIsDegradedKey: true, PHImageResultIsInCloudKey: true])
        photos.result?(image, nil)
        wait { events == ["preview", "final"] }
        let delivered = events

        photos.delayStart = true
        let id = start(true)
        started(true)
        source.cancel(id)
        photos.result?(image, nil)
        photos.releaseStart.signal()
        wait { photos.cancellations == [42] }
        photos.delayStart = false
        _ = start(false)
        started(false)
        photos.observer?.photoLibraryDidChange(PHChange())
        source.stop()
        source.stop()
        photos.result?(image, nil)
        wait { photos.cancellations == [42, 42] }
        var drained = false
        DispatchQueue.main.async { drained = true }
        wait { drained }
        precondition(photos.observer == nil && changes == 1)
        precondition(events == delivered)
        print("SystemPhotoLibrarySource provider tests passed")
    }
}
