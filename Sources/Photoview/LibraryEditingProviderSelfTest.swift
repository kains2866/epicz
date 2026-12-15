#if DEBUG
import AppKit
@preconcurrency import Photos
import ImageIO
import UniformTypeIdentifiers

private final class Input: PHContentEditingInput, @unchecked Sendable {
    let url: URL
    var reportsMotion = false
    override var mediaSubtypes: PHAssetMediaSubtype { reportsMotion ? .photoLive : [] }
    var orientation: Int32 = 6
    init(_ url: URL) { self.url = url; super.init() }
    override var fullSizeImageURL: URL? { url }
    override var fullSizeImageOrientation: Int32 { orientation }
    override var mediaType: PHAssetMediaType { .image }
    override var playbackStyle: PHAsset.PlaybackStyle { .image }
}

private final class Asset: PHAsset, @unchecked Sendable {
    var adjusted = false
    override var hasAdjustments: Bool { adjusted }
    var date: Date? = Date(timeIntervalSinceReferenceDate: 12)
    var editable = true
    var hiddenInLibrary = false
    override var isHidden: Bool { hiddenInLibrary }
    var live = false
    override var localIdentifier: String { "synthetic" }
    override var pixelWidth: Int { 96 }
    override var pixelHeight: Int { 48 }
    override var modificationDate: Date? { date }
    override var mediaType: PHAssetMediaType { .image }
    override var playbackStyle: PHAsset.PlaybackStyle { live ? .livePhoto : .image }
    override var mediaSubtypes: PHAssetMediaSubtype { live ? .photoLive : [] }
    override func canPerform(_ operation: PHAssetEditOperation) -> Bool { editable && operation == .content }
    var onRequest: ((PHContentEditingInputRequestOptions, @escaping (PHContentEditingInput?, [AnyHashable: Any]) -> Void) -> Void)?
    var cancels = 0
    override func requestContentEditingInput(with options: PHContentEditingInputRequestOptions?,
        completionHandler: @escaping (PHContentEditingInput?, [AnyHashable: Any]) -> Void) -> PHContentEditingInputRequestID {
        onRequest!(options!, completionHandler)
        return 17
    }
    override func cancelContentEditingInputRequest(_ requestID: PHContentEditingInputRequestID) {
        precondition(requestID == 17)
        cancels += 1
    }
}

private final class Output: PHContentEditingOutput, @unchecked Sendable {
    var url: URL!
    override var renderedContentURL: URL { url }
    @available(macOS 14, *)
    override var defaultRenderedContentType: UTType? { .jpeg }
}

private final class EditingLibrary: LibraryEditingAccess, @unchecked Sendable {
    var status: PHAuthorizationStatus = .limited
    let asset = Asset()
    var visible = true
    var paired = false
    var inOriginalAlbum = true
    let output = Output()
    var input: Input!
    var beforeCommit: (@Sendable () -> Void)?
    var commits = 0
    var creations = 0
    var reversions = 0
    func create(photo: Data, albumID: String?, asset: @escaping () throws -> PHAsset) throws -> String {
        beforeCommit?()
        let target = try asset()
        precondition(target === self.asset && CGImageSourceCreateWithData(photo as CFData, nil) != nil)
        creations += 1
        return "created-\(creations)"
    }
    func revert(asset: @escaping () throws -> PHAsset) throws {
        beforeCommit?()
        _ = try asset()
        reversions += 1
    }
    func fetch(_ id: String) -> PHAsset? { visible && id == asset.localIdentifier ? asset : nil }
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool {
        asset === self.asset && id == "fixture-album" && inOriginalAlbum
    }
    func hasPairedVideo(_ asset: PHAsset) -> Bool { paired }
    func makeOutput(for input: PHContentEditingInput) -> PHContentEditingOutput {
        precondition(input === self.input && !Thread.isMainThread)
        return output
    }
    func commit(_ output: PHContentEditingOutput, asset: @escaping () throws -> PHAsset) throws {
        precondition(!Thread.isMainThread)
        beforeCommit?()
        let target = try asset()
        precondition(target === self.asset && output === self.output && output.adjustmentData?.data.isEmpty == false)
        commits += 1
    }
}

enum LibraryEditingProviderSelfTest {
    @MainActor static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lib = EditingLibrary()
        let url = directory.appendingPathComponent("input.png")
        lib.input = Input(url)
        lib.output.url = directory.appendingPathComponent("render.jpg")
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(data: nil, width: 96, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                            space: p3, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 48, y: 0, width: 48, height: 48))
        let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        let provider: LibraryEditingProviding = SystemPhotoLibraryEditing(access: lib)
        let item = LibraryImageItem(id: "synthetic", pixelSize: CGSize(width: 96, height: 48), modificationDate: lib.asset.date)

        var progress: [Double] = []
        func prepare(_ selected: LibraryImageItem? = nil, network: Bool = false) async -> Result<LibraryEditingInput, Error> {
            await withCheckedContinuation { continuation in
                _ = provider.prepare(item: selected ?? item, network: network, progress: { progress.append($0) }) { continuation.resume(returning: $0) }
            }
        }
        func cropped(_ input: LibraryEditingInput) -> LibraryEditRecipe {
            var recipe = input.recipe
            recipe.crop = CGRect(x: 3.0/48, y: 4.0/96, width: 23.0/48, height: 31.0/96)
            return recipe
        }
        func save(_ input: LibraryEditingInput, edited: CGImage? = nil, albumID: String? = nil) async -> Result<Void, Error> {
            await withCheckedContinuation { continuation in
                provider.save(input: input, image: edited ?? input.image, recipe: edited == nil ? input.recipe : cropped(input), albumID: albumID) { continuation.resume(returning: $0) }
            }
        }
        func revert(_ item: LibraryImageItem) async -> Result<Void, Error> {
            await withCheckedContinuation { continuation in
                provider.revert(item: item, albumID: nil) { continuation.resume(returning: $0) }
            }
        }
        func expectFailure<T>(_ result: Result<T, Error>, _ expected: LibraryEditingError) {
            guard case let .failure(error) = result else { fatalError("unexpected success") }
            precondition(error as? LibraryEditingError == expected, "expected \(expected), got \(error)")
        }

        for error in [LibraryEditingError.permission, .changed, .notEditable, .livePhotoUnsupported, .invalidInput, .encoding] {
            precondition(error.errorDescription?.isEmpty == false)
        }
        var immediate: Result<LibraryEditingInput, Error>?
        let stopImmediately = provider.prepare(item: item, network: false, progress: { _ in fatalError("late progress") }) { immediate = $0 }
        stopImmediately()
        guard case .failure(let cancelled) = immediate, cancelled is CancellationError
        else { fatalError("expected immediate cancellation before lookup") }

        lib.asset.onRequest = { [input = lib.input] options, finish in
            DispatchQueue.global().async {
                let prior = PHAdjustmentData(formatIdentifier: "foreign", formatVersion: "1", data: Data([42]))
                precondition(!options.isNetworkAccessAllowed && !options.canHandleAdjustmentData(prior), "initial edit lookup must stay local")
                var stop = ObjCBool(false)
                options.progressHandler?(0.5, &stop)
                finish(input, [:])
            }
        }
        let prepared = try await prepare().get()
        precondition(progress == [0.5])
        precondition(prepared.image.width == 48 && prepared.image.height == 96)
        try await save(prepared).get()
        precondition(lib.commits == 1)
        let source = CGImageSourceCreateWithURL(lib.output.url as CFURL, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        let saved = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString)
        precondition(saved.width == 48 && saved.height == 96 && (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        precondition(saved.colorSpace?.name == CGColorSpace.displayP3)
        // Sample the top and bottom in a known RGBA layout. EXIF 6 moves left to top.
        let sample = CGContext(data: nil, width: 1, height: 2, bitsPerComponent: 8, bytesPerRow: 4,
                               space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        sample.draw(saved, in: CGRect(x: 0, y: 0, width: 1, height: 2))
        let bytes = sample.data!.assumingMemoryBound(to: UInt8.self)
        precondition(bytes[0] > 200 && bytes[6] > 200)

        expectFailure(await save(LibraryEditingInput(image: prepared.image)), .invalidInput)
        lib.asset.live = true
        expectFailure(await prepare(), .livePhotoUnsupported)
        lib.asset.live = false
        lib.paired = true
        expectFailure(await prepare(), .livePhotoUnsupported)
        lib.paired = false
        lib.visible = false
        expectFailure(await save(prepared), .changed)
        lib.visible = true
        lib.asset.editable = false
        let copyOnly = try await prepare().get()
        precondition(!copyOnly.canUpdate && copyOnly.canAdd)
        let created: Result<String, Error> = await withCheckedContinuation { continuation in
            provider.saveAsNew(input: copyOnly, image: copyOnly.image, recipe: copyOnly.recipe, albumID: nil) { continuation.resume(returning: $0) }
        }
        let copyID = try created.get()
        precondition(copyID == "created-1" && lib.creations == 1 && lib.commits == 1)
        lib.asset.editable = true
        expectFailure(await revert(item), .notEditable)
        lib.asset.adjusted = true
        let adjusted = LibraryImageItem(id: item.id, pixelSize: item.pixelSize, modificationDate: item.modificationDate, hasAdjustments: true)
        // The first request must keep a current rendition. Only a matching second request may supply the base.
        let originalRequest = lib.asset.onRequest
        var rotation = prepared.recipe
        rotation.turns = 1
        let adjustment = try rotation.adjustment(fingerprint: LibraryEditRecipe.fingerprint(lib.input))
        let flattened = Input(lib.output.url)
        flattened.orientation = 1
        lib.asset.onRequest = { options, callback in
            guard options.canHandleAdjustmentData(adjustment) else { callback(flattened, [:]); return }
            if options.isNetworkAccessAllowed { callback(lib.input, [:]) }
            else { callback(nil, [PHContentEditingInputResultIsInCloudKey: true]) }
        }
        expectFailure(await prepare(adjusted), .cloud)
        let resumed = try await prepare(adjusted, network: true).get()
        precondition(resumed.recipe == rotation && !resumed.requiresConfirmation && resumed.canRevert)
        lib.asset.onRequest = { options, callback in
            _ = options.canHandleAdjustmentData(adjustment)
            callback(flattened, [:])
        }
        let fallback = try await prepare(adjusted).get()
        precondition(fallback.requiresConfirmation && fallback.recipe.turns == 0 && fallback.metadataURL == flattened.url)
        lib.asset.onRequest = originalRequest
        lib.beforeCommit = { lib.asset.adjusted = false }
        expectFailure(await revert(adjusted), .changed)
        lib.asset.adjusted = true
        lib.beforeCommit = { lib.status = .denied }
        expectFailure(await revert(adjusted), .permission)
        lib.status = .authorized
        lib.beforeCommit = nil
        try await revert(adjusted).get()
        precondition(lib.reversions == 1)
        lib.asset.adjusted = false
        lib.status = .denied
        expectFailure(await prepare(), .permission)
        lib.status = .authorized
        lib.beforeCommit = { lib.status = .restricted }
        expectFailure(await save(prepared), .permission)
        lib.status = .authorized
        lib.beforeCommit = { lib.asset.date = Date() }
        expectFailure(await save(prepared), .changed)
        precondition(lib.commits == 1)
        lib.asset.date = item.modificationDate

        lib.beforeCommit = nil
        lib.asset.hiddenInLibrary = true
        expectFailure(await prepare(), .changed)
        lib.asset.hiddenInLibrary = false
        lib.beforeCommit = { lib.asset.hiddenInLibrary = true }
        expectFailure(await save(prepared), .changed)
        precondition(lib.commits == 1)
        lib.asset.hiddenInLibrary = false
        lib.beforeCommit = nil

        lib.beforeCommit = { lib.inOriginalAlbum = false }
        expectFailure(await save(prepared, albumID: "fixture-album"), .changed)
        precondition(lib.commits == 1, "leaving the original album before commit prevents writing the draft")
        lib.inOriginalAlbum = true
        lib.beforeCommit = nil

        let undated = LibraryImageItem(id: item.id, pixelSize: item.pixelSize, modificationDate: nil)
        lib.asset.date = nil
        expectFailure(await save(prepared), .changed)
        let undatedInput = try await prepare(undated).get()
        try await save(undatedInput).get()
        lib.beforeCommit = { lib.asset.date = item.modificationDate }
        expectFailure(await save(undatedInput), .changed)
        precondition(lib.commits == 2)
        lib.beforeCommit = nil

        // An editor can change the canvas (e.g. crop or rotate). Encode its exact raster.
        let crop = undatedInput.image.cropping(to: CGRect(x: 3, y: 4, width: 23, height: 31))!
        try await save(prepared, edited: crop).get()
        let edited = CGImageSourceCreateWithURL(lib.output.url as CFURL, nil)!
        let editedImage = CGImageSourceCreateImageAtIndex(edited, 0, nil)!
        precondition(editedImage.width == 23 && editedImage.height == 31 && lib.commits == 3)

        precondition(!SystemPhotoLibraryEditing.hasActiveSave)
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            var first: SystemPhotoLibraryEditing? = SystemPhotoLibraryEditing(access: lib)
            var second: SystemPhotoLibraryEditing? = SystemPhotoLibraryEditing(access: lib)
            var sawFirst = false
            first!.save(input: prepared, image: crop, recipe: cropped(prepared), albumID: nil) { result in
                guard case .success = result else { fatalError("first queued save failed") }
                precondition(SystemPhotoLibraryEditing.hasActiveSave)
                sawFirst = true
            }
            precondition(SystemPhotoLibraryEditing.hasActiveSave)
            second!.save(input: undatedInput, image: crop, recipe: cropped(undatedInput), albumID: nil) { result in
                expectFailure(result, .changed)
                precondition(sawFirst && !SystemPhotoLibraryEditing.hasActiveSave)
                finished.resume()
            }
            first = nil
            second = nil
            precondition(SystemPhotoLibraryEditing.hasActiveSave)
        }

        // Sample red on the leading/trailing edge of the asymmetric input in all EXIF orientations.
        for exif in Int32(1)...8 {
            lib.input.orientation = exif
            let upright = try await prepare().get().image
            let swapped = exif >= 5
            precondition(upright.width == (swapped ? 48 : 96) && upright.height == (swapped ? 96 : 48))
            let bitmap = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                   space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            bitmap.draw(upright, in: CGRect(x: 0, y: 0, width: 2, height: 2))
            let red = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let expected: [Bool]
            switch exif {
            case 1, 4: expected = [true, false, true, false]
            case 2, 3: expected = [false, true, false, true]
            case 5, 6: expected = [true, true, false, false]
            default:   expected = [false, false, true, true]
            }
            precondition((0..<4).map { red[$0 * 4] > 200 } == expected)
        }
        lib.input.reportsMotion = true
        expectFailure(await prepare(), .livePhotoUnsupported)
        lib.input.reportsMotion = false
        lib.input.orientation = 99
        expectFailure(await prepare(), .invalidInput)
        lib.input.orientation = 1
        lib.asset.onRequest = { options, callback in
            if options.isNetworkAccessAllowed { callback(lib.input, [:]) }
            else { callback(nil, [PHContentEditingInputResultIsInCloudKey: true]) }
        }
        expectFailure(await prepare(), .cloud)
        _ = try await prepare(network: true).get()
        lib.asset.onRequest = { _, callback in
            callback(nil, [PHContentEditingInputErrorKey: NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue)])
        }
        expectFailure(await prepare(), .cloud)
        lib.asset.onRequest = { _, callback in callback(nil, [:]) }
        expectFailure(await prepare(), .invalidInput)
        lib.asset.onRequest = { _, callback in callback(nil, [PHContentEditingInputCancelledKey: true]) }
        guard case .failure(let nativeCancel) = await prepare(), nativeCancel is CancellationError
        else { fatalError("expected PhotoKit cancellation") }
        lib.asset.onRequest = { _, callback in
            DispatchQueue.global().async { callback(nil, [PHContentEditingInputErrorKey: CocoaError(.fileReadCorruptFile)]) }
        }
        guard case .failure(let readError) = await prepare(), (readError as? CocoaError)?.code == .fileReadCorruptFile
        else { fatalError("expected PhotoKit input error") }

        var late: ((PHContentEditingInput?, [AnyHashable: Any]) -> Void)?
        lib.asset.onRequest = { _, callback in late = callback }
        var results: [Result<LibraryEditingInput, Error>] = []
        let cancel = provider.prepare(item: item, network: false, progress: { _ in fatalError() }) { results.append($0) }
        for _ in 0..<200 where late == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(late != nil)
        cancel()
        cancel()
        late?(lib.input, [:])
        try await Task.sleep(nanoseconds: 100_000_000)
        precondition(lib.asset.cancels == 1 && results.count == 1)
        guard case .failure(let error) = results[0], error is CancellationError else { fatalError("expected cancellation") }
        print("PhotoKit editing tests passed")
    }
}
#endif
