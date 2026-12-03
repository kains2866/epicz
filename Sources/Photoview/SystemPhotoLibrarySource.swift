import AppKit
import Photos

enum LibraryPermission { case unknown, allowed, denied, restricted }
struct LibraryAlbum { let id: String; let title: String }
struct LibraryImageItem: Equatable {
    let id: String
    let pixelSize: CGSize
    let modificationDate: Date?
}
enum LibraryImageResult { case image(CGImage, final: Bool), cloud, failure }

protocol LibraryAssets {
    var count: Int { get }
    func item(at index: Int) -> LibraryImageItem
    func index(of id: String) -> Int?
}

protocol SystemLibraryProviding: AnyObject {
    var permission: LibraryPermission { get }
    func authorize(_ completion: @escaping (LibraryPermission) -> Void)
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void)
    func request(id: String, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32
    func cancel(_ request: Int32)
    func observe(_ changed: @escaping () -> Void)
    func stop()
}

// The system boundary can be replaced without creating a PhotoKit manager or opening a library.
protocol PhotoKitAccess: AnyObject {
    var status: PHAuthorizationStatus { get }
    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void)
    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection>
    func images(in album: PHAssetCollection?) -> PHFetchResult<PHAsset>
    func image(id: String) -> PHAsset?
    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32
    func cancel(_ id: Int32)
    func register(_ observer: PHPhotoLibraryChangeObserver)
    func unregister(_ observer: PHPhotoLibraryChangeObserver)
}

private final class SystemPhotos: PhotoKitAccess {
    private let manager = PHCachingImageManager()

    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite, handler: callback)
    }

    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> {
        if let folder { return PHCollection.fetchCollections(in: folder, options: nil) }
        return PHCollection.fetchTopLevelUserCollections(with: nil)
    }

    private func visibleImages() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "mediaType == %d AND hidden == NO", PHAssetMediaType.image.rawValue)
        return options
    }

    func images(in album: PHAssetCollection?) -> PHFetchResult<PHAsset> {
        let options = visibleImages()
        if let album { return PHAsset.fetchAssets(in: album, options: options) }
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: options)
    }

    func image(id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: visibleImages()).firstObject
    }

    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestImage(for: asset, targetSize: size, contentMode: size == PHImageManagerMaximumSize ? .default : .aspectFit,
                             options: options, resultHandler: result)
    }

    func cancel(_ id: Int32) { manager.cancelImageRequest(id) }
    func register(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().register(observer) }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
}

private struct PhotoSnapshot: LibraryAssets {
    let result: PHFetchResult<PHAsset>?
    let access: PhotoKitAccess
    let count: Int
    // PhotoKit tracks changes to outstanding fetches. Retain folder membership fetches
    // too, so an album-only change can invalidate the visible album menu.
    let collections: [PHFetchResult<PHCollection>]

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        let asset = result!.object(at: index)
        return LibraryImageItem(id: asset.localIdentifier,
                                pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                                modificationDate: asset.modificationDate)
    }

    func index(of id: String) -> Int? {
        guard let result, let asset = access.image(id: id) else { return nil }
        let index = result.index(of: asset)
        return index == NSNotFound ? nil : index
    }
}

private extension LibraryPermission {
    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized, .limited: self = .allowed
        case .notDetermined: self = .unknown
        case .restricted: self = .restricted
        case .denied: self = .denied
        @unknown default: self = .restricted
        }
    }
}

private final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    let changed: () -> Void
    init(_ changed: @escaping () -> Void) { self.changed = changed }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.changed() }
    }
}

private final class PendingLibraryImage {
    let operation = BlockOperation()
    // Main-thread state outlives the lookup operation until PhotoKit returns its ID.
    var nativeID: Int32?
    var cancelled = false
}

// Public entry points and session state belong to the main thread. Each window owns its
// observer and request IDs. PhotoKit may call back before requestImage returns its ID.
final class SystemPhotoLibrarySource: SystemLibraryProviding {
    private let access: PhotoKitAccess
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var loadOperation: BlockOperation?
    private var requests: [Int32: PendingLibraryImage] = [:]
    private var nextID: Int32 = 0
    private var generation: UInt = 0
    private var observer: LibraryChangeObserver?
    private var changed: (() -> Void)?

    convenience init() { self.init(access: SystemPhotos()) }
    init(access: PhotoKitAccess) { self.access = access }
    deinit { stop() }

    var permission: LibraryPermission { LibraryPermission(access.status) }

    func authorize(_ completion: @escaping (LibraryPermission) -> Void) {
        let deliver: (PHAuthorizationStatus) -> Void = { [weak self, generation] status in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                let permission = LibraryPermission(status)
                self.registerObserverIfNeeded(permission)
                completion(permission)
            }
        }
        let status = access.status
        if status == .notDetermined { access.authorize(deliver) } else { deliver(status) }
    }

    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loadOperation?.cancel()
        let operation = BlockOperation()
        loadOperation = operation
        operation.addExecutionBlock { [weak self, weak operation, access] in
            guard let operation, !operation.isCancelled else { return }
            var albums: [LibraryAlbum] = []
            var selected: PHAssetCollection?
            var collectionResults: [PHFetchResult<PHCollection>] = []

            func visit(_ folder: PHCollectionList?, prefix: String) {
                let collections = access.collections(in: folder)
                collectionResults.append(collections)
                for index in 0..<collections.count {
                    guard !operation.isCancelled else { return }
                    let collection = collections.object(at: index)
                    let path = prefix + (collection.localizedTitle ?? collection.localIdentifier)
                    if let child = collection as? PHCollectionList {
                        visit(child, prefix: path + " / ")
                    } else if let album = collection as? PHAssetCollection {
                        albums.append(LibraryAlbum(id: album.localIdentifier, title: path))
                        if album.localIdentifier == albumID { selected = album }
                    }
                }
            }

            var result: PHFetchResult<PHAsset>?
            if LibraryPermission(access.status) == .allowed {
                visit(nil, prefix: "")
                guard !operation.isCancelled else { return }
                if albumID == nil || selected != nil { result = access.images(in: selected) }
            }
            let snapshot = PhotoSnapshot(result: result, access: access, count: result?.count ?? 0,
                                         collections: collectionResults)
            DispatchQueue.main.async { [weak self, albums] in
                guard let self, self.loadOperation === operation else { return }
                self.loadOperation = nil
                completion(albums, snapshot)
            }
        }
        queue.addOperation(operation)
    }

    func request(id: String, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        repeat { nextID = nextID == Int32.max ? 1 : nextID + 1 } while requests[nextID] != nil
        let token = nextID
        let pending = PendingLibraryImage()
        let operation = pending.operation
        requests[token] = pending
        let deliver: ([LibraryImageResult]) -> Void = { [weak self, weak operation] results in
            DispatchQueue.main.async {
                guard let self, let operation else { return }
                for result in results {
                    guard self.requests[token]?.operation === operation else { return }
                    switch result {
                    case .image(_, final: false): break
                    case .image(_, final: true), .cloud, .failure: self.requests.removeValue(forKey: token)
                    }
                    completion(result)
                }
            }
        }
        operation.addExecutionBlock { [weak self, weak pending, access] in
            guard let pending, !pending.operation.isCancelled else { return }
            let operation = pending.operation
            let validSize = size == PHImageManagerMaximumSize ||
                (size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0)
            guard validSize,
                  LibraryPermission(access.status) == .allowed, let asset = access.image(id: id) else {
                deliver([.failure])
                return
            }
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = network
            options.progressHandler = { [weak self, weak operation] value, _, _, _ in
                DispatchQueue.main.async {
                    guard let self, let operation, self.requests[token]?.operation === operation else { return }
                    progress(value)
                }
            }
            guard !operation.isCancelled else { return }
            let nativeID = access.request(asset, size: size, options: options) { image, info in
                deliver(Self.renditionResults(image, info: info, network: network))
            }
            DispatchQueue.main.async {
                if pending.cancelled {
                    access.cancel(nativeID)
                } else {
                    pending.nativeID = nativeID
                }
            }
        }
        queue.addOperation(operation)
        return token
    }

    private static func renditionResults(_ image: NSImage?, info: [AnyHashable: Any]?, network: Bool) -> [LibraryImageResult] {
        if info?[PHImageCancelledKey] as? Bool == true { return [.failure] }
        let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
        let error = info?[PHImageErrorKey] as? NSError
        let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
        if !network && (needsNetwork || (info?[PHImageResultIsInCloudKey] as? Bool == true && (image == nil || degraded))) {
            if degraded, let preview = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return [.image(preview, final: false), .cloud]
            }
            return [.cloud]
        }
        guard error == nil, let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return [.failure]
        }
        return [.image(cgImage, final: !degraded)]
    }

    func cancel(_ request: Int32) {
        guard let pending = requests.removeValue(forKey: request) else { return }
        pending.cancelled = true
        pending.operation.cancel()
        if let nativeID = pending.nativeID { access.cancel(nativeID) }
    }

    func observe(_ changed: @escaping () -> Void) {
        self.changed = changed
        registerObserverIfNeeded(permission)
    }

    private func registerObserverIfNeeded(_ permission: LibraryPermission) {
        guard changed != nil, observer == nil, permission == .allowed else { return }
        let observer = LibraryChangeObserver { [weak self, generation] in
            guard let self, self.generation == generation else { return }
            self.changed?()
        }
        self.observer = observer
        access.register(observer)
    }

    func stop() {
        generation &+= 1
        loadOperation?.cancel()
        loadOperation = nil
        for id in requests.keys { cancel(id) }
        changed = nil
        if let observer { access.unregister(observer) }
        observer = nil
    }
}
