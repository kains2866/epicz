// Compile this file together with Sources/Photoview/SystemPhotoLibrarySource.swift.
import AppKit
import Photos

private final class Asset: PHAsset, @unchecked Sendable {
    let number: Int
    init(_ number: Int) { self.number = number; super.init() }
    override var localIdentifier: String { "asset-\(number)" }
    override var pixelWidth: Int { 1200 }
    override var pixelHeight: Int { 800 }
    override var modificationDate: Date? { Date(timeIntervalSinceReferenceDate: 1) }
}

private final class Assets: PHFetchResult<PHAsset>, @unchecked Sendable {
    var reads = 0
    override var count: Int { 10_000 }
    override func object(at index: Int) -> PHAsset { reads += 1; return Asset(index) }
    override func index(of object: PHAsset) -> Int {
        guard let asset = object as? Asset, (0..<count).contains(asset.number) else { return NSNotFound }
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

private final class FakePhotos: PhotoKitAccess {
    var status: PHAuthorizationStatus = .authorized
    var prompts = 0
    let assets = Assets()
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
    func images(in album: PHAssetCollection?) -> PHFetchResult<PHAsset> {
        precondition(!Thread.isMainThread)
        queried.append(album?.localIdentifier)
        return assets
    }
    func image(id: String) -> PHAsset? {
        Int(id.dropFirst("asset-".count)).map(Asset.init)
    }
    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 {
        precondition(!Thread.isMainThread)
        targetSize = size
        self.options = options
        self.result = result
        imageStarted.signal()
        if delayStart { precondition(releaseStart.wait(timeout: .now() + 3) == .success) }
        return 42
    }
    func cancel(_ id: Int32) { cancellations.append(id) }
    func register(_ observer: PHPhotoLibraryChangeObserver) { registrations += 1; self.observer = observer }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) {
        precondition(self.observer === observer)
        self.observer = nil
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

    static func main() {
        let photos = FakePhotos()
        let source: SystemLibraryProviding = SystemPhotoLibrarySource(access: photos)
        photos.status = .notDetermined
        var changes = 0
        source.observe { changes += 100 }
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
        precondition(load("two").1.count == 10_000 && load("removed").1.count == 0)
        photos.status = .denied
        precondition(load(nil).1.count == 0 && photos.queried == [nil, "two"])
        photos.status = .authorized

        precondition(photos.registrations == 1)
        source.observe { precondition(Thread.isMainThread); changes += 1 }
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
            source.request(id: item.id, size: target, network: network, progress: {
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
