#if DEBUG
import AppKit
import AVFoundation
import Photos

@MainActor
enum SystemPhotoLibraryScopeLoadSelfTest {
    private final class CollectionFetchResult: PHFetchResult<PHCollection>, @unchecked Sendable {
        private let values: [PHCollection]
        init(_ values: [PHCollection]) { self.values = values }
        override var count: Int { values.count }
        override func object(at index: Int) -> PHCollection { values[index] }
        override var firstObject: PHCollection? { values.first }
    }

    private final class AssetFetchResult: PHFetchResult<PHAsset>, @unchecked Sendable {
        private let values: [PHAsset]
        init(_ values: [PHAsset]) { self.values = values }
        override var count: Int { values.count }
        override func object(at index: Int) -> PHAsset { values[index] }
        override var firstObject: PHAsset? { values.first }
    }

    private final class Album: PHAssetCollection, @unchecked Sendable {
        let id: String
        let title: String
        init(id: String, title: String) { self.id = id; self.title = title; super.init() }
        required init?(coder: NSCoder) { fatalError() }
        override var localIdentifier: String { id }
        override var localizedTitle: String? { title }
    }

    private final class Folder: PHCollectionList, @unchecked Sendable {
        let id: String
        let title: String
        let children: [PHCollection]
        init(id: String, title: String, children: [PHCollection]) {
            self.id = id; self.title = title; self.children = children; super.init()
        }
        required init?(coder: NSCoder) { fatalError() }
        override var localIdentifier: String { id }
        override var localizedTitle: String? { title }
    }

    private final class Access: PhotoKitAccess, @unchecked Sendable {
        let folders: [Folder]
        let topLevel: [PHCollection]
        private(set) var collectionCalls = 0
        var status: PHAuthorizationStatus { .authorized }
        var isAvailable: Bool { true }

        init(folderCount: Int, albumsPerFolder: Int) {
            var folders = [Folder]()
            for folderIndex in 0..<folderCount {
                let albums = (0..<albumsPerFolder).map { albumIndex in
                    Album(id: "album-\(folderIndex)-\(albumIndex)",
                          title: "Album \(folderIndex)-\(albumIndex)")
                }
                folders.append(Folder(id: "folder-\(folderIndex)", title: "Folder \(folderIndex)", children: albums))
            }
            self.folders = folders
            topLevel = folders
        }

        func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> {
            collectionCalls += 1
            if let folder = folder as? Folder { return CollectionFetchResult(folder.children) }
            return CollectionFetchResult(topLevel)
        }
        func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> {
            AssetFetchResult([])
        }
        func cleanupHistory(sort: LibrarySortOrder) -> CleanupHistory? { nil }
        func photosIndexChanges(since checkpoint: Data?, libraryIdentifier: String) throws -> PhotoSearchIndex.PhotosChanges? { nil }
        func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) { callback(status) }
        func originalFilename(for asset: PHAsset) -> String? { nil }
        func originalSize(for asset: PHAsset) -> CGSize? { nil }
        func asset(id: String) -> PHAsset? { nil }
        func assets(ids: [String]) -> PHFetchResult<PHAsset> { AssetFetchResult([]) }
        func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                     result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 { 0 }
        func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                              result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 { 0 }
        func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                          result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 { 0 }
        func cancel(_ id: Int32) {}
        func register(_ observer: PHPhotoLibraryChangeObserver) {}
        func unregister(_ observer: PHPhotoLibraryChangeObserver) {}
        func transact(_ changes: @escaping () throws -> Void) throws { try changes() }
    }

    static func run() async -> Int32 {
        let access = Access(folderCount: 200, albumsPerFolder: 10)
        let source = SystemPhotoLibrarySource(access: access)
        let first = await load(source, albumID: nil)
        let firstCalls = access.collectionCalls
        let second = await load(source, albumID: nil)
        let secondCalls = access.collectionCalls - firstCalls
        source.invalidateLoadCache()
        // Invalidate while the main-queue completion is still pending. The result
        // can satisfy its caller, but must not seed the next load's cache.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            source.load(albumID: nil, sort: LibrarySortOrder()) { _, _ in done.resume() }
            source.invalidateLoadCache()
        }
        let refreshed = await load(source, albumID: nil)
        let passed = first.albums == 2_000 && second.albums == 2_000 && firstCalls == 201 && secondCalls == 0
            && refreshed.albums == first.albums && access.collectionCalls == 3 * firstCalls
        NSLog("LIBRARYSCOPELOAD folders=200 albums=2000 firstAlbums=%d firstAssets=%d firstCollectionCalls=%d secondAlbums=%d secondAssets=%d secondCollectionCalls=%d failures=%d",
              first.albums, first.assets, firstCalls, second.albums, second.assets, secondCalls, passed ? 0 : 1)
        return passed ? 0 : 1
    }

    private static func load(_ source: SystemPhotoLibrarySource, albumID: String?) async -> (albums: Int, assets: Int) {
        await withCheckedContinuation { continuation in
            source.load(albumID: albumID, sort: LibrarySortOrder()) { albums, snapshot in
                continuation.resume(returning: (albums.count, snapshot.count))
            }
        }
    }
}
#endif
