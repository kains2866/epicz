#if DEBUG
import Photos
import UniformTypeIdentifiers

final class OriginalFixtureAccess: LibraryOriginalAccess, @unchecked Sendable {
    static let bytes = Data([0xff, 0xd8, 0xff, 0xd9])
    let item: LibraryImageItem
    private let pause: Bool
    private let lock = NSLock()
    private var pending: (@Sendable (Error?) -> Void)?
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    var isPending: Bool { lock.withLock { pending != nil } }
    func fail() {
        let completion = lock.withLock {
            defer { pending = nil }
            return pending
        }
        completion?(CocoaError(.fileWriteUnknown))
    }
    init(item: LibraryImageItem, pause: Bool = false) { self.item = item; self.pause = pause }
    var status: PHAuthorizationStatus { .limited }

    private final class Asset: PHAsset, @unchecked Sendable {
        let item: LibraryImageItem
        init(_ item: LibraryImageItem) { self.item = item; super.init() }
        override var localIdentifier: String { item.id }
        override var mediaType: PHAssetMediaType { .image }
        override var mediaSubtypes: PHAssetMediaSubtype { [] }
        override var modificationDate: Date? { item.modificationDate }
        override var pixelWidth: Int { Int(item.pixelSize.width) }
        override var pixelHeight: Int { Int(item.pixelSize.height) }
        override var isHidden: Bool { false }
    }

    private final class Original: PHAssetResource, @unchecked Sendable {
        let id: String
        init(_ id: String) { self.id = id; super.init() }
        override var assetLocalIdentifier: String { id }
        override var type: PHAssetResourceType { .photo }
        override var originalFilename: String { "Camera.jpg" }
        #if compiler(>=6.4)
        @available(macOS 27, *) override var filename: String? { "Camera.jpg" }
        #endif
        @available(macOS 26, *) override var contentType: UTType { .jpeg }
        override var uniformTypeIdentifier: String { UTType.jpeg.identifier }
    }

    func fetch(_ id: String) -> PHAsset? { item.id == id ? Asset(item) : nil }
    func resources(_ asset: PHAsset) -> [PHAssetResource] { [Original(asset.localIdentifier)] }
    func request(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                 receive: @escaping @Sendable (Data) -> Void, finish: @escaping @Sendable (Error?) -> Void) -> Int32 {
        receive(Self.bytes)
        if pause { lock.withLock { pending = finish } } else { finish(nil) }
        return 1
    }
    func cancelResource(_ id: Int32) {
        let finish = lock.withLock {
            cancelled = true
            defer { pending = nil }
            return pending
        }
        finish?(CancellationError())
    }
}
#endif
