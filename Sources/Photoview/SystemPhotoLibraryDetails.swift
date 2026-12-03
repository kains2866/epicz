import ImageIO
@preconcurrency import Photos
import UniformTypeIdentifiers

struct LibraryPhotoDetails {
    let filename: String?
    let pixelSize: CGSize
    let captureDate: Date?
    let modificationDate: Date?
}

@MainActor
protocol LibraryDetailsProviding: Sendable {
    func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void
    /// Successful completion transfers a file inside its own temporary directory to the caller.
    func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void
    nonisolated func validateCurrent(_ item: LibraryImageItem) throws
    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws
}

extension LibraryDetailsProviding {
    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
        guard albumID == nil else { throw CocoaError(.fileNoSuchFile) }
        try validateCurrent(item)
    }
}

typealias DetailsImageHandler = @Sendable (Data?, String?, CGImagePropertyOrientation, [AnyHashable: Any]?) -> Void

protocol LibraryDetailsAccess: Sendable {
    var status: PHAuthorizationStatus { get }
    func fetch(_ id: String) -> PHAsset?
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool
    func originalFilename(for asset: PHAsset) -> String?
    @MainActor func request(_ asset: PHAsset, options: PHImageRequestOptions,
                            result: @escaping DetailsImageHandler) -> PHImageRequestID
    @MainActor func cancel(_ id: PHImageRequestID)
}

private struct SystemDetailsAccess: LibraryDetailsAccess {
    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    func fetch(_ id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "mediaType == %d AND hidden == NO", PHAssetMediaType.image.rawValue)
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { return false }
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        return PHAsset.fetchAssets(in: album, options: options).contains(asset)
    }

    func originalFilename(for asset: PHAsset) -> String? {
        LibraryPhotoFilename.original(for: asset)
    }

    func request(_ asset: PHAsset, options: PHImageRequestOptions,
                 result: @escaping DetailsImageHandler) -> PHImageRequestID {
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options, resultHandler: result)
    }

    func cancel(_ id: PHImageRequestID) { PHImageManager.default().cancelImageRequest(id) }
}

private extension LibraryDetailsAccess {
    var canRead: Bool { [.authorized, .limited].contains(status) }

    func current(_ item: LibraryImageItem) throws -> PHAsset {
        try Task.checkCancellation()
        guard canRead else { throw CocoaError(.fileReadNoPermission) }
        guard let asset = fetch(item.id), asset.localIdentifier == item.id, !asset.isHidden, asset.mediaType == .image,
              asset.modificationDate == item.modificationDate,
              CGSize(width: asset.pixelWidth, height: asset.pixelHeight) == item.pixelSize
        else { throw CocoaError(.fileNoSuchFile) }
        return asset
    }

    func snapshot(_ item: LibraryImageItem) async throws -> (PHAsset, LibraryPhotoDetails) {
        let asset = try current(item)
        let filename = originalFilename(for: asset)
        let fresh = try current(item)
        return (fresh, LibraryPhotoDetails(filename: filename, pixelSize: item.pixelSize,
                                           captureDate: fresh.creationDate, modificationDate: fresh.modificationDate))
    }
}

private struct CurrentPhotoData {
    let data: Data
    let orientation: CGImagePropertyOrientation

    private func orientation(in source: CGImageSource) -> UInt32 {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return props?[kCGImagePropertyOrientation] as? UInt32 ?? CGImagePropertyOrientation.up.rawValue
    }

    func write(to directory: URL, filename: String?) throws -> URL {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              let ext = type.preferredFilenameExtension else { throw CocoaError(.fileReadCorruptFile) }
        let stem = ((filename ?? "") as NSString).deletingPathExtension
        let safeStem = stem.isEmpty || stem.hasPrefix(".") || stem.contains("/") || stem.utf8.count > 200 ||
            stem.rangeOfCharacter(from: .controlCharacters) != nil ? "Photo" : stem
        let url = directory.appendingPathComponent(safeStem).appendingPathExtension(ext)
        if orientation(in: source) == orientation.rawValue {
            try data.write(to: url)
            return url
        }

        // Preserve compressed pixels, metadata and container whenever ImageIO can retag it.
        let count = CGImageSourceGetCount(source)
        if let destination = CGImageDestinationCreateWithURL(url as CFURL, identifier, count, nil),
           CGImageDestinationCopyImageSource(destination, source,
                   [kCGImageDestinationOrientation: orientation.rawValue] as CFDictionary, nil),
           let tagged = CGImageSourceCreateWithURL(url as CFURL, nil), self.orientation(in: tagged) == orientation.rawValue {
            return url
        }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }

        // Containers without editable orientation metadata can still share a lossless full-size still.
        // Do not discard frames or substitute a RAW preview.
        guard count == 1, !type.conforms(to: .rawImage),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldAllowFloat: true] as CFDictionary)
        else { throw CocoaError(.featureUnsupported) }
        let tiff = directory.appendingPathComponent(safeStem).appendingPathExtension("tiff")
        guard let destination = CGImageDestinationCreateWithURL(tiff as CFURL, UTType.tiff.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        // This file is also the metadata source for export presets and EXIF borders.
        var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        properties[kCGImagePropertyOrientation] = orientation.rawValue
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = orientation.rawValue
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil).flatMap(CGImageMetadataCreateMutableCopy) {
            CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation,
                                                         NSNumber(value: orientation.rawValue))
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return tiff
    }

    func export(item: LibraryImageItem, access: LibraryDetailsAccess, root: URL, filename: String?) async throws -> URL {
        _ = try access.current(item)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        do {
            let file = try write(to: directory, filename: filename)
            _ = try access.current(item)
            return file
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

// PhotoKit's result and cancellation can race. The main actor owns the request ID and the
// single continuation, including when a callback arrives after cancelImageRequest returns.
@MainActor
private final class CurrentPhotoDownload {
    let access: LibraryDetailsAccess
    private var continuation: CheckedContinuation<CurrentPhotoData, Error>?
    private var id: PHImageRequestID?

    init(_ access: LibraryDetailsAccess) { self.access = access }

    func image(for asset: PHAsset) async throws -> CurrentPhotoData {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let options = PHImageRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = true
                options.isSynchronous = false
                id = access.request(asset, options: options) { [weak self] data, _, orientation, info in
                    let result: Result<CurrentPhotoData, Error>
                    if info?[PHImageCancelledKey] as? Bool == true { result = .failure(CancellationError()) }
                    else if let error = info?[PHImageErrorKey] as? Error { result = .failure(error) }
                    else if info?[PHImageResultIsDegradedKey] as? Bool == true { result = .failure(CocoaError(.fileReadCorruptFile)) }
                    else if let data { result = .success(CurrentPhotoData(data: data, orientation: orientation)) }
                    else { result = .failure(CocoaError(.fileReadCorruptFile)) }
                    Task { @MainActor in self?.finish(result) }
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let id = self.id { self.access.cancel(id) }
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<CurrentPhotoData, Error>) {
        id = nil
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

final class SystemPhotoLibraryDetails: LibraryDetailsProviding {
    private let access: LibraryDetailsAccess
    private let temporaryDirectory: URL

    convenience init() { self.init(access: SystemDetailsAccess(), temporaryDirectory: FileManager.default.temporaryDirectory) }

    init(access: LibraryDetailsAccess, temporaryDirectory: URL) {
        self.access = access
        self.temporaryDirectory = temporaryDirectory
    }

    nonisolated func validateCurrent(_ item: LibraryImageItem) throws { _ = try access.current(item) }

    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
        let asset = try access.current(item)
        if let albumID {
            guard access.contains(asset, inAlbum: albumID) else { throw CocoaError(.fileNoSuchFile) }
            _ = try access.current(item)
        }
    }

    func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void {
        let task = Task { [access] in
            let details = try? await access.snapshot(item).1
            completion(Task.isCancelled || !access.canRead ? nil : details)
        }
        return { @Sendable in task.cancel() }
    }

    func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
        let task = Task { [access, temporaryDirectory] in
            do {
                let (asset, details) = try await access.snapshot(item)
                let image = try await CurrentPhotoDownload(access).image(for: asset)
                let url = try await image.export(item: item, access: access, root: temporaryDirectory, filename: details.filename)
                if Task.isCancelled || !access.canRead {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    try Task.checkCancellation()
                    throw CocoaError(.fileReadNoPermission)
                }
                completion(.success(url))
            } catch {
                completion(.failure(error))
            }
        }
        return { @Sendable in task.cancel() }
    }
}
