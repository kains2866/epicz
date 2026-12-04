import AppKit
import AVFoundation
import Photos

enum LibraryPhotoPackage {
    static func contains(_ url: URL) -> Bool {
        func containsPackage(_ path: URL) -> Bool {
            path.pathComponents.contains { ($0 as NSString).pathExtension.lowercased() == "photoslibrary" }
        }
        return containsPackage(url.standardizedFileURL) || containsPackage(url.resolvingSymlinksInPath())
    }
}

enum LibraryPermission { case unknown, allowed, denied, restricted }
struct LibraryAlbum { let id: String; let title: String }
enum LibrarySortKey { case libraryOrder, captureDate, modificationDate, name }
struct LibrarySortOrder: Equatable {
    var key: LibrarySortKey = .libraryOrder
    var reversed = false
}
struct LibraryImageItem: Equatable {
    enum Media: Equatable { case photo, livePhoto, video(duration: TimeInterval) }

    let id: String
    let pixelSize: CGSize
    let modificationDate: Date?
    let media: Media
    let hasAdjustments: Bool
    var isLivePhoto: Bool { media == .livePhoto }
    var videoDuration: TimeInterval? {
        if case let .video(duration) = media { return duration }
        return nil
    }
    var isVideo: Bool { videoDuration != nil }

    init(id: String, pixelSize: CGSize, modificationDate: Date?, isLivePhoto: Bool = false, hasAdjustments: Bool = false) {
        self.init(id: id, pixelSize: pixelSize, modificationDate: modificationDate, media: isLivePhoto ? .livePhoto : .photo, hasAdjustments: hasAdjustments)
    }

    init(id: String, pixelSize: CGSize, modificationDate: Date?, media: Media, hasAdjustments: Bool = false) {
        self.id = id
        self.pixelSize = pixelSize
        self.modificationDate = modificationDate
        self.media = media
        self.hasAdjustments = hasAdjustments
    }

    init(asset: PHAsset) {
        let media: Media
        if asset.mediaType == .video {
            let duration = asset.duration
            media = .video(duration: duration.isFinite && duration > 0 ? duration : 0)
        } else {
            media = asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto ? .livePhoto : .photo
        }
        self.init(id: asset.localIdentifier, pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                  modificationDate: asset.modificationDate, media: media, hasAdjustments: asset.hasAdjustments)
    }
}

enum LibraryAssetFetch {
    static func visible() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "(mediaType == %d OR mediaType == %d) AND hidden == NO",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return options
    }
}
enum LibraryImageResult { case image(CGImage, final: Bool), cloud, failure }
enum LibraryVideoResult { case item(AVPlayerItem), cloud, failure }

protocol LibraryVideoProviding {
    func requestVideo(_ item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                      completion: @escaping (LibraryVideoResult) -> Void) -> Int32
}
enum LibraryLivePhotoResult { case photo(PHLivePhoto), cloud, failure }

protocol LibraryLivePhotoProviding {
    func requestLivePhoto(_ item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryLivePhotoResult) -> Void) -> Int32
}

enum LibraryImageStatus {
    case ready, loading, empty, cloud, downloading(Int), failure(network: Bool)

    var awaitingAction: Self? {
        switch self {
        case .cloud, .failure: return self
        default: return nil
        }
    }
}

protocol LibraryAssets {
    var count: Int { get }
    func item(at index: Int) -> LibraryImageItem
    func index(of id: String) -> Int?
    func positions(of ids: [String]) -> [Int: String]
}

extension LibraryAssets {
    func positions(of ids: [String]) -> [Int: String] {
        var positions: [Int: String] = [:]
        for id in ids { if let i = index(of: id) { positions[i] = id } }
        return positions
    }
}

protocol SystemLibraryProviding: AnyObject {
    var permission: LibraryPermission { get }
    func isCurrent(_ item: LibraryImageItem) -> Bool
    func authorize(_ completion: @escaping (LibraryPermission) -> Void)
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void)
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void)
    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32
    func cancel(_ request: Int32)
    func observe(_ changed: @escaping () -> Void)
    func stop()
}

extension SystemLibraryProviding {
    func request(item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        request(item: item, size: size, version: .current, resize: .fast, network: network,
                progress: progress) { result, _ in completion(result) }
    }

    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, completion: completion)
    }
}

// The system boundary can be replaced without creating a PhotoKit manager or opening a library.
protocol PhotoKitAccess: AnyObject {
    var status: PHAuthorizationStatus { get }
    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void)
    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection>
    func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset>
    func originalFilename(for asset: PHAsset) -> String?
    func originalSize(for asset: PHAsset) -> CGSize?
    func asset(id: String) -> PHAsset?
    func assets(ids: [String]) -> PHFetchResult<PHAsset>
    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32
    func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                          result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32
    func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                      result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32
    func cancel(_ id: Int32)
    func register(_ observer: PHPhotoLibraryChangeObserver)
    func unregister(_ observer: PHPhotoLibraryChangeObserver)
}

enum LibraryPhotoFilename {
    static func original(for asset: PHAsset) -> String? {
        let names = PHAssetResource.assetResources(for: asset).map { resource -> (PHAssetResourceType, String?) in
            #if compiler(>=6.4)
            if #available(macOS 27, *) { return (resource.type, resource.filename) }
            #endif
            return (resource.type, resource.originalFilename)
        }
        return original(in: names, mediaType: asset.mediaType)
    }

    static func original(in resources: [(type: PHAssetResourceType, filename: String?)],
                         mediaType: PHAssetMediaType = .image) -> String? {
        let types: [PHAssetResourceType] = mediaType == .video ? [.video, .fullSizeVideo] : [.photo, .fullSizePhoto, .alternatePhoto]
        for type in types {
            if let name = resources.first(where: { $0.type == type && $0.filename?.isEmpty == false })?.filename {
                return (name as NSString).lastPathComponent
            }
        }
        return nil
    }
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

    func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> {
        let options = LibraryAssetFetch.visible()
        if !sortDescriptors.isEmpty {
            options.sortDescriptors = sortDescriptors
        } else if album == nil {
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        }
        if let album { return PHAsset.fetchAssets(in: album, options: options) }
        return PHAsset.fetchAssets(with: options)
    }

    func asset(id: String) -> PHAsset? {
        assets(ids: [id]).firstObject
    }

    func assets(ids: [String]) -> PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: LibraryAssetFetch.visible())
    }

    func originalSize(for asset: PHAsset) -> CGSize? {
        guard let original = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
              original.pixelWidth > 0, original.pixelHeight > 0 else { return nil }
        return CGSize(width: original.pixelWidth, height: original.pixelHeight)
    }

    func originalFilename(for asset: PHAsset) -> String? {
        LibraryPhotoFilename.original(for: asset)
    }

    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestImage(for: asset, targetSize: size, contentMode: size == PHImageManagerMaximumSize ? .default : .aspectFit,
                             options: options, resultHandler: result)
    }

    func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                          result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestLivePhoto(for: asset, targetSize: size, contentMode: .aspectFit,
                                 options: options, resultHandler: result)
    }

    func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                      result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestPlayerItem(forVideo: asset, options: options, resultHandler: result)
    }

    func cancel(_ id: Int32) { manager.cancelImageRequest(id) }
    func register(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().register(observer) }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
}

private struct CachedFilename {
    let modificationDate: Date?
    let name: String?
}

private struct PhotoSortIndex {
    let fetchIndices: [Int]
    let positions: [String: Int]

    init?(result: PHFetchResult<PHAsset>, operation: Operation, reversed: Bool,
          filename: (PHAsset) -> String?) {
        var entries: [(fetchIndex: Int, id: String, name: String?)] = []
        entries.reserveCapacity(result.count)
        for index in 0..<result.count {
            guard !operation.isCancelled else { return nil }
            entries.append(autoreleasepool {
                let asset = result.object(at: index)
                return (index, asset.localIdentifier, filename(asset))
            })
        }
        do {
            try entries.sort {
                guard !operation.isCancelled else { throw CancellationError() }
                switch ($0.name, $1.name) {
                case let (a?, b?):
                    let order = a.localizedStandardCompare(b)
                    if order != .orderedSame { return order == (reversed ? .orderedDescending : .orderedAscending) }
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
                return reversed ? $1.id < $0.id : $0.id < $1.id
            }
        } catch { return nil }

        var indices: [Int] = []
        var positions: [String: Int] = [:]
        indices.reserveCapacity(entries.count)
        positions.reserveCapacity(entries.count)
        for entry in entries {
            guard !operation.isCancelled else { return nil }
            positions[entry.id] = indices.count
            indices.append(entry.fetchIndex)
        }
        self.fetchIndices = indices
        self.positions = positions
    }
}

private struct PhotoSnapshot: LibraryAssets {
    let result: PHFetchResult<PHAsset>?
    let access: PhotoKitAccess
    let count: Int
    let sortIndex: PhotoSortIndex?
    let reversed: Bool
    // PhotoKit tracks changes to outstanding fetches. Retain folder membership fetches
    // too, so an album-only change can invalidate the visible album menu.
    let collections: [PHFetchResult<PHCollection>]

    private func oriented(_ index: Int) -> Int { reversed ? count - 1 - index : index }

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        let position = oriented(index)
        let asset = result!.object(at: sortIndex?.fetchIndices[position] ?? position)
        return LibraryImageItem(asset: asset)
    }

    func positions(of ids: [String]) -> [Int: String] {
        guard let result, !ids.isEmpty else { return [:] }
        var positions: [Int: String] = [:]
        if let sortIndex {
            for id in ids { if let i = sortIndex.positions[id] { positions[oriented(i)] = id } }
        } else {
            let selected = access.assets(ids: ids)
            for i in 0..<selected.count {
                let asset = selected.object(at: i)
                let index = result.index(of: asset)
                if index != NSNotFound { positions[oriented(index)] = asset.localIdentifier }
            }
        }
        return positions
    }

    func index(of id: String) -> Int? {
        if let sortIndex { return sortIndex.positions[id].map(oriented) }
        guard let result, let asset = access.asset(id: id) else { return nil }
        let index = result.index(of: asset)
        return index == NSNotFound ? nil : oriented(index)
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

private func currentAsset(for item: LibraryImageItem, using access: PhotoKitAccess) -> PHAsset? {
    guard LibraryPermission(access.status) == .allowed, let asset = access.asset(id: item.id),
          !asset.isHidden, (asset.mediaType == .image || asset.mediaType == .video), LibraryImageItem(asset: asset) == item else { return nil }
    return asset
}

private final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    let changed: () -> Void
    init(_ changed: @escaping () -> Void) { self.changed = changed }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.changed() }
    }
}

private final class PendingPhotoKitRequest {
    let operation = BlockOperation()
    // Main-thread state outlives the lookup operation until PhotoKit returns its ID.
    var nativeID: Int32?
    var cancelled = false
}

// Public entry points and session state belong to the main thread. Each window owns its
// observer and request IDs. PhotoKit may call back before requestImage returns its ID.
final class SystemPhotoLibrarySource: SystemLibraryProviding, LibraryLivePhotoProviding, LibraryVideoProviding {
    private let access: PhotoKitAccess
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var loadOperation: BlockOperation?
    // Main-thread cache from the most recent completed name index in this window.
    private var cachedNames: [String: CachedFilename] = [:]
    private var nameCacheGeneration: UInt = 0
    private static let nameCacheLimit = 50_000
    private var requests: [Int32: PendingPhotoKitRequest] = [:]
    private var nextID: Int32 = 0
    private var generation: UInt = 0
    private var observer: LibraryChangeObserver?
    private var changed: (() -> Void)?

    convenience init() { self.init(access: SystemPhotos()) }
    init(access: PhotoKitAccess) { self.access = access }
    deinit { stop() }

    var permission: LibraryPermission { LibraryPermission(access.status) }

    func isCurrent(_ item: LibraryImageItem) -> Bool { currentAsset(for: item, using: access) != nil }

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
        load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
    }

    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loadOperation?.cancel()
        let operation = BlockOperation()
        loadOperation = operation
        let previousNames = sort.key == .name ? cachedNames : [:]
        operation.addExecutionBlock { [weak self, weak operation, access, nameCacheGeneration] in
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
            let hasAccess = LibraryPermission(access.status) == .allowed
            if hasAccess {
                visit(nil, prefix: "")
                guard !operation.isCancelled else { return }
                if albumID == nil || selected != nil {
                    let descriptors: [NSSortDescriptor]
                    switch sort.key {
                    case .captureDate: descriptors = [NSSortDescriptor(key: "creationDate", ascending: sort.reversed)]
                    case .modificationDate: descriptors = [NSSortDescriptor(key: "modificationDate", ascending: sort.reversed)]
                    default: descriptors = []
                    }
                    result = access.assets(in: selected, sortDescriptors: descriptors)
                }
            }
            var sortIndex: PhotoSortIndex?
            var nextNames: [String: CachedFilename] = [:]
            if sort.key == .name, let result {
                nextNames.reserveCapacity(min(result.count, Self.nameCacheLimit))
                sortIndex = PhotoSortIndex(result: result, operation: operation, reversed: sort.reversed) { asset in
                    let id = asset.localIdentifier
                    let date = asset.modificationDate
                    let entry: CachedFilename
                    if let cached = previousNames[id], cached.modificationDate == date {
                        entry = cached
                    } else {
                        let name = access.originalFilename(for: asset)
                        entry = CachedFilename(modificationDate: date, name: name == "" ? nil : name)
                    }
                    if nextNames.count < Self.nameCacheLimit { nextNames[id] = entry }
                    return entry.name
                }
            }
            guard !operation.isCancelled else { return }
            let snapshot = PhotoSnapshot(result: result, access: access, count: result?.count ?? 0,
                                         sortIndex: sortIndex, reversed: sort.key == .libraryOrder && sort.reversed,
                                         collections: collectionResults)
            DispatchQueue.main.async { [weak self, albums, nextNames] in
                guard let self, self.loadOperation === operation else { return }
                self.loadOperation = nil
                if !hasAccess {
                    self.invalidateCachedNames()
                } else if sort.key == .name, self.nameCacheGeneration == nameCacheGeneration {
                    self.cachedNames = nextNames
                }
                completion(albums, snapshot)
            }
        }
        queue.addOperation(operation)
    }

    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        requestAsset(item, size: size, failure: (LibraryImageResult.failure, nil as CGSize?), progress: progress,
                     completion: { completion($0.0, $0.1) }, isFinal: { result in
                         if case .image(_, final: false) = result.0 { return false }
                         return true
                     }) { access, asset, progress, deliver in
            let options = PHImageRequestOptions()
            options.version = version
            options.deliveryMode = .opportunistic
            options.resizeMode = resize
            let allowNetwork = network && asset.mediaType == .image
            options.isNetworkAccessAllowed = allowNetwork
            if allowNetwork { options.progressHandler = { value, _, _, _ in progress(value) } }
            let originalSize = version == .original ? access.originalSize(for: asset) : nil
            return access.request(asset, size: size, options: options) { image, info in
                deliver(Self.renditionResults(image, info: info, network: allowNetwork).map { ($0, originalSize) })
            }
        }
    }

    func requestLivePhoto(_ item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryLivePhotoResult) -> Void) -> Int32 {
        requestAsset(item, size: size, failure: .failure, progress: progress, completion: completion,
                     isFinal: { _ in true }) { access, asset, progress, deliver in
            guard item.isLivePhoto else { return PHInvalidImageRequestID }
            let options = PHLivePhotoRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = network
            if network { options.progressHandler = { value, _, _, _ in progress(value) } }
            return access.requestLivePhoto(asset, size: size, options: options) { photo, info in
                guard let result = Self.livePhotoResult(photo, info: info, network: network) else { return }
                deliver([currentAsset(for: item, using: access) == nil ? .failure : result])
            }
        }
    }

    func requestVideo(_ item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                      completion: @escaping (LibraryVideoResult) -> Void) -> Int32 {
        requestAsset(item, failure: .failure, progress: progress, completion: completion,
                     isFinal: { _ in true }) { access, asset, progress, deliver in
            guard item.isVideo else { return PHInvalidImageRequestID }
            let options = PHVideoRequestOptions()
            options.version = .current
            options.isNetworkAccessAllowed = network
            if network { options.progressHandler = { value, _, _, _ in progress(value) } }
            return access.requestVideo(asset, options: options) { playerItem, info in
                if info?[PHImageCancelledKey] as? Bool == true { deliver([.failure]); return }
                let error = info?[PHImageErrorKey] as? NSError
                let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
                if !network && (needsNetwork || (playerItem == nil && info?[PHImageResultIsInCloudKey] as? Bool == true)) {
                    deliver([.cloud]); return
                }
                guard error == nil, let playerItem, currentAsset(for: item, using: access) != nil else { deliver([.failure]); return }
                deliver([.item(playerItem)])
            }
        }
    }

    private func requestAsset<Result>(_ item: LibraryImageItem, size: CGSize? = nil, failure: Result,
                                      progress: @escaping (Double) -> Void,
                                      completion: @escaping (Result) -> Void, isFinal: @escaping (Result) -> Bool,
                                      start: @escaping (PhotoKitAccess, PHAsset, @escaping (Double) -> Void,
                                                        @escaping ([Result]) -> Void) -> Int32) -> Int32 {
        repeat { nextID = nextID == Int32.max ? 1 : nextID + 1 } while requests[nextID] != nil
        let token = nextID
        let pending = PendingPhotoKitRequest()
        let operation = pending.operation
        requests[token] = pending
        let deliver: ([Result]) -> Void = { [weak self, weak operation] results in
            DispatchQueue.main.async {
                guard let self, let operation else { return }
                for result in results {
                    guard self.requests[token]?.operation === operation else { return }
                    if isFinal(result) { self.requests.removeValue(forKey: token) }
                    completion(result)
                }
            }
        }
        let reportProgress: (Double) -> Void = { [weak self, weak operation] value in
            DispatchQueue.main.async {
                guard let self, let operation, self.requests[token]?.operation === operation else { return }
                progress(value)
            }
        }
        operation.addExecutionBlock { [weak pending, access] in
            guard let pending, !pending.operation.isCancelled else { return }
            let operation = pending.operation
            let validSize = size.map {
                $0 == PHImageManagerMaximumSize || ($0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0)
            } ?? true
            guard validSize, let asset = currentAsset(for: item, using: access) else {
                deliver([failure])
                return
            }
            guard !operation.isCancelled else { return }
            let nativeID = start(access, asset, reportProgress, deliver)
            guard nativeID != PHInvalidImageRequestID else {
                deliver([failure])
                return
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

    private static func livePhotoResult(_ photo: PHLivePhoto?, info: [AnyHashable: Any]?, network: Bool) -> LibraryLivePhotoResult? {
        if info?[PHImageCancelledKey] as? Bool == true { return .failure }
        let error = info?[PHImageErrorKey] as? NSError
        let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
        let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
        if !network && (needsNetwork || (info?[PHImageResultIsInCloudKey] as? Bool == true && (photo == nil || degraded))) {
            return .cloud
        }
        if error != nil { return .failure }
        if degraded { return nil }
        guard let photo else { return .failure }
        return .photo(photo)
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
            self.invalidateCachedNames()
            self.changed?()
        }
        self.observer = observer
        access.register(observer)
    }

    private func invalidateCachedNames() {
        cachedNames.removeAll()
        nameCacheGeneration &+= 1
    }

    func stop() {
        invalidateCachedNames()
        generation &+= 1
        loadOperation?.cancel()
        loadOperation = nil
        for id in requests.keys { cancel(id) }
        changed = nil
        if let observer { access.unregister(observer) }
        observer = nil
    }
}
