import CoreImage
import ImageIO
import os
@preconcurrency import Photos
import UniformTypeIdentifiers

@MainActor
protocol LibraryEditingProviding {
    func prepare(item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void
    func save(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void)
    func saveAsNew(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?,
                   completion: @escaping (Result<String, Error>) -> Void)
    func revert(item: LibraryImageItem, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void)
}

struct LibraryEditingInput {
    let image: CGImage
    let metadataURL: URL?
    let originalFilename: String?
    let recipe: LibraryEditRecipe
    let requiresConfirmation: Bool
    let missingLUTDigest: String?
    let canRevert: Bool
    let canUpdate: Bool
    let canAdd: Bool
    fileprivate let source: (item: LibraryImageItem, input: PHContentEditingInput)?

    init(image: CGImage, metadataURL: URL? = nil, originalFilename: String? = nil, recipe: LibraryEditRecipe? = nil,
         requiresConfirmation: Bool = false, canRevert: Bool = false, canUpdate: Bool = true, canAdd: Bool = true) {
        self.recipe = recipe ?? LibraryEditRecipe(image: image)
        self.requiresConfirmation = requiresConfirmation
        missingLUTDigest = nil
        self.canRevert = canRevert
        self.canUpdate = canUpdate
        self.canAdd = canAdd
        self.image = image
        self.metadataURL = metadataURL
        self.originalFilename = originalFilename ?? metadataURL?.lastPathComponent
        source = nil
    }

    fileprivate init(image: CGImage, item: LibraryImageItem, input: PHContentEditingInput, originalFilename: String?,
                     restored: LibraryEditRecipe?, missingLUTDigest: String?, canUpdate: Bool, canAdd: Bool) {
        self.missingLUTDigest = missingLUTDigest
        recipe = restored ?? LibraryEditRecipe(image: image)
        requiresConfirmation = item.hasAdjustments && restored == nil
        canRevert = canUpdate && item.hasAdjustments
        self.canUpdate = canUpdate
        self.canAdd = canAdd
        self.image = image
        metadataURL = input.fullSizeImageURL
        self.originalFilename = originalFilename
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
    func originalFilename(for asset: PHAsset) -> String?
    func makeOutput(for input: PHContentEditingInput) -> PHContentEditingOutput
    func commit(_ output: PHContentEditingOutput, asset: @escaping () throws -> PHAsset) throws
    func revert(asset: @escaping () throws -> PHAsset) throws
    func create(photo: Data, albumID: String?, asset: @escaping () throws -> PHAsset) throws -> String
}

extension LibraryEditingAccess {
    func originalFilename(for asset: PHAsset) -> String? { nil }
    func revert(asset: @escaping () throws -> PHAsset) throws { throw LibraryEditingError.notEditable }
    func create(photo: Data, albumID: String?, asset: @escaping () throws -> PHAsset) throws -> String {
        throw LibraryEditingError.notEditable
    }
}

struct SystemEditingAccess: LibraryEditingAccess {
    func originalFilename(for asset: PHAsset) -> String? { LibraryPhotoFilename.original(for: asset) }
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

    func create(photo: Data, albumID: String?, asset: @escaping () throws -> PHAsset) throws -> String {
        var identifier: String?
        var validationError: Error?
        try PHPhotoLibrary.shared().performChangesAndWait {
            do {
                let source = try asset()
                var membership: PHAssetCollectionChangeRequest?
                if let albumID, SystemPhotoLibraryMembership.canEditMembership(self.status),
                   let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject,
                   SystemPhotoLibraryMembership.capabilities(for: album).contains(.add) {
                    guard let request = PHAssetCollectionChangeRequest(for: album) else { throw LibraryEditingError.changed }
                    membership = request
                }
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = source.creationDate
                request.location = source.location
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = EditRaster.jpegFilename(LibraryPhotoFilename.original(for: source))
                request.addResource(with: .photo, data: photo, options: options)
                guard let placeholder = request.placeholderForCreatedAsset else { throw LibraryEditingError.encoding }
                identifier = placeholder.localIdentifier
                membership?.addAssets([placeholder] as NSArray)
            } catch { validationError = error }
        }
        if let validationError { throw validationError }
        guard let identifier else { throw LibraryEditingError.encoding }
        return identifier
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
    var canAdd: Bool { [.authorized, .limited].contains(status) }

    func editableAsset(_ item: LibraryImageItem, albumID: String? = nil, updating: Bool = true) throws -> PHAsset {
        let permission = status
        guard permission == .authorized || permission == .limited else { throw LibraryEditingError.permission }
        guard let asset = fetch(item.id), asset.localIdentifier == item.id, !asset.isHidden,
              asset.modificationDate == item.modificationDate, asset.hasAdjustments == item.hasAdjustments,
              CGSize(width: asset.pixelWidth, height: asset.pixelHeight) == item.pixelSize
        else { throw LibraryEditingError.changed }
        if asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto || hasPairedVideo(asset) {
            throw LibraryEditingError.livePhotoUnsupported
        }
        guard asset.mediaType == .image, asset.playbackStyle == .image, !updating || asset.canPerform(.content)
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

    static func jpegFilename(_ original: String?) -> String? {
        guard let original else { return nil }
        let stem = ((original as NSString).lastPathComponent as NSString).deletingPathExtension
        return stem.isEmpty ? nil : stem + ".jpg"
    }

    static func flatPhoto(_ image: CGImage, metadataURL: URL? = nil) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw LibraryEditingError.encoding }
        try encode(image, metadataURL: metadataURL, to: destination)
        return data as Data
    }

    static func write(_ image: CGImage, metadataURL: URL?, to output: PHContentEditingOutput) throws {
        let type: UTType
        if #available(macOS 14, *) {
            type = output.defaultRenderedContentType ?? .jpeg
        } else {
            type = .jpeg
        }
        guard let destination = CGImageDestinationCreateWithURL(output.renderedContentURL as CFURL,
                type.identifier as CFString, 1, nil) else { throw LibraryEditingError.encoding }
        try encode(image, metadataURL: metadataURL, to: destination)
    }

    private static func encode(_ image: CGImage, metadataURL: URL?, to destination: CGImageDestination) throws {
        let options: [CFString: Any] = [kCGImagePropertyOrientation: 1, kCGImageDestinationLossyCompressionQuality: 1.0]
        let metadata = try metadataURL.flatMap { metadataURL in
            guard let source = CGImageSourceCreateWithURL(metadataURL as CFURL, nil) else { throw LibraryEditingError.invalidInput }
            return ImageExporter.fixedMetadata(from: source, width: image.width, height: image.height)
        }
        if let metadata {
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, options as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw LibraryEditingError.encoding }
    }
}

@MainActor
private final class PendingEdit {
    var progress: ((Double) -> Void)?
    var cancelRequest: (() -> Void)?
    private var completion: ((Result<LibraryEditingInput, Error>) -> Void)?
    var active: Bool { completion != nil }

    init(_ completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) { self.completion = completion }

    func finish(_ result: Result<LibraryEditingInput, Error>) {
        let callback = completion
        completion = nil
        progress = nil
        cancelRequest = nil
        callback?(result)
    }

    func receive(_ input: PHContentEditingInput?, info: [AnyHashable: Any],
                 item: LibraryImageItem, access: LibraryEditingAccess, asset: PHAsset,
                 adjustment: PHAdjustmentData?, network: Bool) {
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
        guard item.hasAdjustments, let adjustment else {
            load(current: input, item: item, access: access)
            return
        }
        Task {
            let verified = await Task.detached(priority: .userInitiated) { LibraryEditRecipe.verified(adjustment) }.value
            guard active else { return }
            guard let verified, verified.recipe.outputSize == item.pixelSize else {
                load(current: input, item: item, access: access,
                     missingLUTDigest: verified == nil ? LibraryEditRecipe.parsed(adjustment)?.recipe.lutSHA256 : nil)
                return
            }
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = network
            options.canHandleAdjustmentData = { @Sendable other in
                other.formatIdentifier == adjustment.formatIdentifier && other.formatVersion == adjustment.formatVersion
                    && other.data == adjustment.data
            }
            options.progressHandler = { @Sendable value, _ in
                DispatchQueue.main.async { if self.active { self.progress?(value) } }
            }
            let id = asset.requestContentEditingInput(with: options) { @Sendable base, info in
                DispatchQueue.main.async {
                    guard self.active else { return }
                    let error = info[PHContentEditingInputErrorKey] as? NSError
                    if info[PHContentEditingInputCancelledKey] as? Bool == true {
                        self.finish(.failure(CancellationError())); return
                    }
                    if base == nil && (info[PHContentEditingInputResultIsInCloudKey] as? Bool == true ||
                        (error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue)) {
                        self.finish(.failure(LibraryEditingError.cloud)); return
                    }
                    if let error { self.finish(.failure(error)); return }
                    guard let base else { self.finish(.failure(LibraryEditingError.invalidInput)); return }
                    self.load(current: input, item: item, access: access, base: base, verified: verified)
                }
            }
            cancelRequest = { asset.cancelContentEditingInputRequest(id) }
        }
    }

    private func load(current: PHContentEditingInput, item: LibraryImageItem, access: LibraryEditingAccess,
                      base: PHContentEditingInput? = nil, verified: LibraryEditRecipe.Adjustment? = nil, missingLUTDigest: String? = nil) {
        guard active else { return }
        cancelRequest = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                let selected: (input: PHContentEditingInput, image: CGImage, recipe: LibraryEditRecipe?)
                if let base, let verified, (try? LibraryEditRecipe.fingerprint(base)) == verified.fingerprint,
                   let image = try? EditRaster.read(base), verified.recipe.matches(image) {
                    selected = (base, image, verified.recipe)
                } else {
                    selected = (current, try EditRaster.read(current), nil)
                }
                let asset = try access.editableAsset(item, updating: false)
                return LibraryEditingInput(image: selected.image, item: item, input: selected.input,
                                           originalFilename: access.originalFilename(for: asset), restored: selected.recipe,
                                           missingLUTDigest: missingLUTDigest, canUpdate: asset.canPerform(.content), canAdd: access.canAdd)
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
    /// Track queued Photos transactions and confirmed exports until their final callbacks.
    /// Only editor saves affect activeSaves and its leave-draft decisions.
    nonisolated static let writes = DispatchGroup()
    @MainActor private static var activeSaves = 0
    @MainActor static func submitChange<T>(_ change: @escaping () throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        activeSaves += 1
        writes.enter()
        saves.async {
            let result = Result { try change() }
            DispatchQueue.main.async {
                defer { writes.leave() }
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
        pending.progress = progress
        Task { [access] in
            guard pending.active else { return }
            do {
                let asset = try await Task.detached(priority: .userInitiated) { try access.editableAsset(item, updating: false) }.value
                guard pending.active else { return }
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = network
                // Keep the current rendition available until the adjustment and its base are both verified.
                let candidate = OSAllocatedUnfairLock<PHAdjustmentData?>(initialState: nil)
                options.canHandleAdjustmentData = { @Sendable data in
                    candidate.withLock { $0 = data }
                    return false
                }
                options.progressHandler = { @Sendable value, _ in
                    DispatchQueue.main.async { if pending.active { progress(value) } }
                }
                let id = asset.requestContentEditingInput(with: options) { @Sendable input, info in
                    DispatchQueue.main.async {
                        pending.receive(input, info: info, item: item, access: access, asset: asset,
                                        adjustment: candidate.withLock { $0 }, network: network)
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

    func save(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let source = input.source else { completion(.failure(LibraryEditingError.invalidInput)); return }
        Self.submitChange({ [access] in
            _ = try access.editableAsset(source.item, albumID: albumID)
            guard input.canUpdate, recipe.matches(input.image), recipe.outputSize == CGSize(width: image.width, height: image.height)
            else { throw LibraryEditingError.invalidInput }
            let adjustment = try recipe.adjustment(fingerprint: LibraryEditRecipe.fingerprint(source.input))
            let output = access.makeOutput(for: source.input)
            output.adjustmentData = adjustment
            try EditRaster.write(image, metadataURL: input.metadataURL, to: output)
            try access.commit(output) { try access.editableAsset(source.item, albumID: albumID) }
        }, completion: completion)
    }

    func saveAsNew(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?,
                   completion: @escaping (Result<String, Error>) -> Void) {
        guard let source = input.source else { completion(.failure(LibraryEditingError.invalidInput)); return }
        Self.submitChange({ [access] in
            guard input.canAdd, access.canAdd else { throw LibraryEditingError.permission }
            _ = try access.editableAsset(source.item, albumID: albumID, updating: false)
            guard recipe.matches(input.image), recipe.outputSize == CGSize(width: image.width, height: image.height)
            else { throw LibraryEditingError.invalidInput }
            try recipe.validateForSave()
            let photo = try EditRaster.flatPhoto(image, metadataURL: input.metadataURL)
            return try access.create(photo: photo, albumID: albumID) {
                guard access.canAdd else { throw LibraryEditingError.permission }
                return try access.editableAsset(source.item, albumID: albumID, updating: false)
            }
        }, completion: completion)
    }

    func revert(item: LibraryImageItem, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
        guard item.hasAdjustments else { completion(.failure(LibraryEditingError.notEditable)); return }
        Self.submitChange({ [access] in
            _ = try access.editableAsset(item, albumID: albumID)
            try access.revert { try access.editableAsset(item, albumID: albumID) }
        }, completion: completion)
    }
}
