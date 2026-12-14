import CoreImage
import ImageIO
@preconcurrency import Photos
import UniformTypeIdentifiers

@MainActor
protocol LibraryEditingProviding {
    func prepare(item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void
    func save(input: LibraryEditingInput, image: CGImage, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void)
}

struct LibraryEditingInput {
    let image: CGImage
    let metadataURL: URL?
    fileprivate let source: (item: LibraryImageItem, input: PHContentEditingInput)?

    init(image: CGImage, metadataURL: URL? = nil) {
        self.image = image
        self.metadataURL = metadataURL
        source = nil
    }

    fileprivate init(image: CGImage, item: LibraryImageItem, input: PHContentEditingInput) {
        self.image = image
        metadataURL = input.fullSizeImageURL
        source = (item, input)
    }
}

enum LibraryEditingError: LocalizedError {
    case permission, changed, notEditable, livePhotoUnsupported, invalidInput, encoding, cloud

    var errorDescription: String? {
        switch self {
        case .cloud: return L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")
        case .permission: return L10n.t("photoLibrary.edit.permission", "Photo library editing permission is required.")
        case .changed: return L10n.t("photoLibrary.edit.changed", "The photo changed or is no longer available. Open it again to edit.")
        case .notEditable: return L10n.t("photoLibrary.edit.notEditable", "This photo does not support still-image editing.")
        case .livePhotoUnsupported: return L10n.t("photoLibrary.edit.livePhotoUnsupported", "The still editor cannot change a Live Photo.")
        case .invalidInput: return L10n.t("photoLibrary.edit.invalidInput", "The full-size edit input is unavailable.")
        case .encoding: return L10n.t("photoLibrary.edit.encoding", "The edited photo could not be rendered.")
        }
    }
}

protocol LibraryEditingAccess: Sendable {
    var status: PHAuthorizationStatus { get }
    func fetch(_ id: String) -> PHAsset?
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool
    func hasPairedVideo(_ asset: PHAsset) -> Bool
    func makeOutput(for input: PHContentEditingInput) -> PHContentEditingOutput
    func commit(_ output: PHContentEditingOutput, asset: @escaping () throws -> PHAsset) throws
}

struct SystemEditingAccess: LibraryEditingAccess {
    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    func fetch(_ id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "mediaType == %d AND hidden == NO", PHAssetMediaType.image.rawValue)
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool {
        LibraryAssetFetch.contains(asset, inAlbum: id)
    }

    func hasPairedVideo(_ asset: PHAsset) -> Bool {
        // A prior still-only adjustment can hide the Live Photo playback style.
        PHAssetResource.assetResources(for: asset).contains {
            [.pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo].contains($0.type)
        }
    }

    func makeOutput(for input: PHContentEditingInput) -> PHContentEditingOutput {
        PHContentEditingOutput(contentEditingInput: input)
    }

    func commit(_ output: PHContentEditingOutput, asset: @escaping () throws -> PHAsset) throws {
        try change(asset) { $0.contentEditingOutput = output }
    }

    func revert(asset: @escaping () throws -> PHAsset) throws {
        try change(asset) { $0.revertAssetContentToOriginal() }
    }

    private func change(_ asset: @escaping () throws -> PHAsset, apply: @escaping (PHAssetChangeRequest) -> Void) throws {
        var validationError: Error?
        try PHPhotoLibrary.shared().performChangesAndWait {
            do {
                let current = try asset()
                apply(PHAssetChangeRequest(for: current))
            } catch {
                validationError = error
            }
        }
        if let validationError { throw validationError }
    }
}

private extension LibraryEditingAccess {
    func editableAsset(_ item: LibraryImageItem, albumID: String? = nil) throws -> PHAsset {
        let permission = status
        guard permission == .authorized || permission == .limited else { throw LibraryEditingError.permission }
        guard let asset = fetch(item.id), asset.localIdentifier == item.id, !asset.isHidden,
              asset.modificationDate == item.modificationDate,
              CGSize(width: asset.pixelWidth, height: asset.pixelHeight) == item.pixelSize
        else { throw LibraryEditingError.changed }
        if asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto || hasPairedVideo(asset) {
            throw LibraryEditingError.livePhotoUnsupported
        }
        guard asset.mediaType == .image, asset.playbackStyle == .image, asset.canPerform(.content)
        else { throw LibraryEditingError.notEditable }
        if let albumID, !contains(asset, inAlbum: albumID) { throw LibraryEditingError.changed }
        return asset
    }
}

enum EditRaster {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func read(_ input: PHContentEditingInput) throws -> CGImage {
        guard !input.mediaSubtypes.contains(.photoLive), input.playbackStyle != .livePhoto, input.livePhoto == nil
        else { throw LibraryEditingError.livePhotoUnsupported }
        guard input.mediaType == .image, input.playbackStyle == .image, let url = input.fullSizeImageURL
        else { throw LibraryEditingError.invalidInput }
        return try read(url, orientation: UInt32(bitPattern: input.fullSizeImageOrientation))
    }

    static func read(_ url: URL, orientation override: UInt32 = 0, expectedRAW: Bool? = nil) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let uti = CGImageSourceGetType(source)
        else { throw LibraryEditingError.invalidInput }
        let rawImage = UTType(uti as String)?.conforms(to: .rawImage) == true
        guard expectedRAW == nil || expectedRAW == rawImage else { throw LibraryEditingError.invalidInput }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, primary, nil) as? [CFString: Any]
        let exif = override == 0 ? properties?[kCGImagePropertyOrientation] as? UInt32 ?? 1 : override
        guard let orientation = CGImagePropertyOrientation(rawValue: exif) else { throw LibraryEditingError.invalidInput }

        let image: CIImage
        let color: CGColorSpace
        let format: CIFormat
        if rawImage {
            // Decode the sensor data at native resolution. ImageIO may return an embedded JPEG.
            guard let raw = CIRAWFilter(imageURL: url) else { throw LibraryEditingError.invalidInput }
            raw.orientation = .up
            guard let pixels = raw.outputImage else { throw LibraryEditingError.invalidInput }
            image = pixels
            color = CGColorSpace(name: CGColorSpace.displayP3)!
            format = .RGBA16
        } else {
            let options = [kCGImageSourceShouldAllowFloat: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let pixels = CGImageSourceCreateImageAtIndex(source, primary, options) else { throw LibraryEditingError.invalidInput }
            if orientation == .up { return pixels }
            image = CIImage(cgImage: pixels)
            color = pixels.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
            format = pixels.bitsPerComponent > 8 ? .RGBAh : .RGBA8
        }
        let upright = image.oriented(orientation)
        guard let result = context.createCGImage(upright, from: upright.extent, format: format, colorSpace: color)
        else { throw LibraryEditingError.invalidInput }
        return result
    }

    static func write(_ image: CGImage, to output: PHContentEditingOutput) throws {
        let type: UTType
        if #available(macOS 14, *) {
            type = output.defaultRenderedContentType ?? .jpeg
        } else {
            type = .jpeg
        }
        guard let destination = CGImageDestinationCreateWithURL(output.renderedContentURL as CFURL,
                type.identifier as CFString, 1, nil) else { throw LibraryEditingError.encoding }
        let options: [CFString: Any] = [kCGImagePropertyOrientation: 1, kCGImageDestinationLossyCompressionQuality: 1.0]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw LibraryEditingError.encoding }
        output.adjustmentData = PHAdjustmentData(formatIdentifier: "io.github.kains2866.epicz.render",
                                                 formatVersion: "1", data: Data("baked-render".utf8))
    }
}

@MainActor
private final class PendingEdit {
    var cancelRequest: (() -> Void)?
    private var completion: ((Result<LibraryEditingInput, Error>) -> Void)?
    var active: Bool { completion != nil }

    init(_ completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) { self.completion = completion }

    func finish(_ result: Result<LibraryEditingInput, Error>) {
        let callback = completion
        completion = nil
        cancelRequest = nil
        callback?(result)
    }

    func receive(_ input: PHContentEditingInput?, info: [AnyHashable: Any],
                 item: LibraryImageItem, access: LibraryEditingAccess) {
        guard active else { return }
        cancelRequest = nil
        if info[PHContentEditingInputCancelledKey] as? Bool == true {
            finish(.failure(CancellationError()))
            return
        }
        let error = info[PHContentEditingInputErrorKey] as? NSError
        if input == nil, info[PHContentEditingInputResultIsInCloudKey] as? Bool == true ||
            (error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue) {
            finish(.failure(LibraryEditingError.cloud))
            return
        }
        if let error {
            finish(.failure(error))
            return
        }
        guard let input else { finish(.failure(LibraryEditingError.invalidInput)); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                let image = try EditRaster.read(input)
                _ = try access.editableAsset(item)
                return LibraryEditingInput(image: image, item: item, input: input)
            }
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    func cancel() {
        let cancel = cancelRequest
        finish(.failure(CancellationError()))
        cancel?()
    }
}

final class SystemPhotoLibraryEditing: LibraryEditingProviding {
    @MainActor private static var activeSaves = 0
    @MainActor static func submitChange(_ change: @escaping () throws -> Void, completion: @escaping (Result<Void, Error>) -> Void) {
        activeSaves += 1
        saves.async {
            let result = Result { try change() }
            DispatchQueue.main.async {
                activeSaves -= 1
                completion(result)
            }
        }
    }
    @MainActor static var hasActiveSave: Bool { activeSaves > 0 }

    private let access: LibraryEditingAccess
    // Serialize this app's saves through transaction completion, including saves from different windows.
    private static let saves = DispatchQueue(label: "epicz.library-edit.save", qos: .userInitiated)

    convenience init() { self.init(access: SystemEditingAccess()) }
    init(access: LibraryEditingAccess) { self.access = access }

    func prepare(item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void {
        let pending = PendingEdit(completion)
        Task { [access] in
            guard pending.active else { return }
            do {
                let asset = try await Task.detached(priority: .userInitiated) { try access.editableAsset(item) }.value
                guard pending.active else { return }
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = network
                options.canHandleAdjustmentData = { @Sendable _ in false } // Request the current baked version, including our own edits.
                options.progressHandler = { @Sendable value, _ in
                    DispatchQueue.main.async { if pending.active { progress(value) } }
                }
                let id = asset.requestContentEditingInput(with: options) { @Sendable input, info in
                    DispatchQueue.main.async {
                        pending.receive(input, info: info, item: item, access: access)
                    }
                }
                pending.cancelRequest = { asset.cancelContentEditingInputRequest(id) }
            } catch {
                pending.finish(.failure(error))
            }
        }
        return { @Sendable in
            if Thread.isMainThread { MainActor.assumeIsolated { pending.cancel() } }
            else { DispatchQueue.main.async { pending.cancel() } }
        }
    }

    func save(input: LibraryEditingInput, image: CGImage, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let source = input.source else { completion(.failure(LibraryEditingError.invalidInput)); return }
        Self.submitChange({ [access] in
            _ = try access.editableAsset(source.item, albumID: albumID)
            let output = access.makeOutput(for: source.input)
            try EditRaster.write(image, to: output)
            try access.commit(output) { try access.editableAsset(source.item, albumID: albumID) }
        }, completion: completion)
    }
}
