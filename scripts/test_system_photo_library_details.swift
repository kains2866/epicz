// From the repository root:
// swiftc -package-name Flipic -Xfrontend -enable-actor-data-race-checks \
//   Sources/PhotoSearchIndexCore/PhotoSearchIndex.swift \
//   Sources/Photoview/{AppInfo,L10n,CaptionBoilerplate,QuietTest,PhotoSearchIndexApp,EpiczPhotoSearch,FileImageSource}.swift \
//   Sources/PhotoKitProtocolCore/SystemPhotoLibraryResourceIdentity.swift \
//   Sources/Photoview/SystemPhotoLibrary{Source,Membership,Details,Deletion,Search}.swift \
//   scripts/test_system_photo_library_details.swift -o .build/details-provider-test && .build/details-provider-test
import AppKit
import CoreLocation
import ImageIO
@preconcurrency import Photos
import UniformTypeIdentifiers

#if compiler(>=6.4)
@available(macOS 27, *)
private final class AssetMetadata: PHAssetExtendedMetadata, @unchecked Sendable {
    private let text: String?
    init(_ text: String?) { self.text = text; super.init() }
    override var caption: String? { text }
}
#endif

private final class Asset: PHAsset, @unchecked Sendable {
    var systemCaption: String?
    #if compiler(>=6.4)
    @available(macOS 27, *)
    override var extendedMetadata: PHAssetExtendedMetadata { AssetMetadata(systemCaption) }
    #endif
    var hiddenInLibrary = false
    var fixtureMediaType: PHAssetMediaType = .image
    var revision: Date?
    var edited = false
    override var localIdentifier: String { "synthetic" }
    override var isHidden: Bool { hiddenInLibrary }
    override var mediaType: PHAssetMediaType { fixtureMediaType }
    override var creationDate: Date? { Date(timeIntervalSinceReferenceDate: 123) }
    override var modificationDate: Date? { revision }
    override var pixelWidth: Int { 80 }
    override var pixelHeight: Int { 40 }
    override var location: CLLocation? { CLLocation(latitude: 12.3, longitude: 45.6) }
    override var hasAdjustments: Bool { edited }
}

private final class FakePhotos: LibraryDetailsAccess, @unchecked Sendable {
    let asset = Asset()
    var status: PHAuthorizationStatus = .limited
    var visible = true
    var names: [(PHAssetResourceType, String?)] = [(.pairedVideo, "motion.mov"), (.fullSizePhoto, "edit.jpg"),
                                                   (.photo, "camera.heic")]
    var afterResources: (@Sendable () -> Void)?
    var onFetch: (@Sendable () -> Void)?
    var additionDate: Date?
    var bytes: Int?
    @MainActor var localReply: (Data?, String?, CGImagePropertyOrientation, [AnyHashable: Any]?)?
    @MainActor var localRequests = 0
    @MainActor var holdLocalReply = false
    @MainActor var pendingLocalReply: DetailsImageHandler?
    @MainActor var cancelledLocalRequests: [PHImageRequestID] = []
    func fetch(_ id: String) -> PHAsset? {
        precondition(!Thread.isMainThread)
        onFetch?()
        return visible && id == asset.localIdentifier ? asset : nil
    }
    var isAlbumMember = true
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool {
        precondition(!Thread.isMainThread && asset === self.asset && id == "fixture-album")
        return isAlbumMember
    }
    func originalFilename(for asset: PHAsset) -> String? {
        precondition(!Thread.isMainThread)
        afterResources?()
        return LibraryPhotoFilename.original(in: names, mediaType: asset.mediaType)
    }
    func addedDate(for asset: PHAsset) -> Date? { additionDate }
    func resourceSize(for asset: PHAsset) -> Int64? { bytes.map { Int64($0) } }
    @MainActor var response: DetailsImageHandler?
    @MainActor var requests = 0
    @MainActor var cancelled: [PHImageRequestID] = []
    @MainActor func request(_ asset: PHAsset, options: PHImageRequestOptions,
                            result: @escaping DetailsImageHandler) -> PHImageRequestID {
        precondition(asset === self.asset && options.version == .current && !options.isSynchronous)
        if options.isNetworkAccessAllowed {
            response = result
            requests += 1
        } else {
            localRequests += 1
            if holdLocalReply {
                pendingLocalReply = result
            } else {
                let reply = localReply
                result(reply?.0, reply?.1, reply?.2 ?? .up, reply?.3)
            }
            return 22
        }
        return 11
    }
    @MainActor func cancel(_ id: PHImageRequestID) {
        if id == 22 { cancelledLocalRequests.append(id) }
        else { cancelled.append(id) }
    }
}

private func photoData(type: UTType, orientation: UInt32) -> Data {
    let bitmap = CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.displayP3)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    bitmap.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    let properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Fixture camera"],
                                      kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.3, kCGImagePropertyGPSLatitudeRef: "N",
                                                                      kCGImagePropertyGPSLongitude: 45.6, kCGImagePropertyGPSLongitudeRef: "E"]]
    CGImageDestinationAddImage(dest, bitmap.makeImage()!, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(dest))
    return data as Data
}

/// Local fixture that carries camera EXIF plus IPTC title, caption and keywords.
private func describedData(caption: String?) -> Data {
    let bitmap = CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    var tiff: [String: Any] = [kCGImagePropertyTIFFMake as String: "Fixture camera",
                               kCGImagePropertyTIFFModel as String: "FX-1"]
    var exif: [String: Any] = [kCGImagePropertyExifLensModel as String: "35mm f/1.4",
                               kCGImagePropertyExifExposureTime as String: 0.004,
                               kCGImagePropertyExifFNumber as String: 1.8,
                               kCGImagePropertyExifISOSpeedRatings as String: [64],
                               kCGImagePropertyExifFocalLength as String: 35.0]
    var iptc: [String: Any] = [kCGImagePropertyIPTCHeadline as String: "Morning harbor",
                               kCGImagePropertyIPTCKeywords as String: ["sea", "dawn"]]
    if let caption { iptc[kCGImagePropertyIPTCCaptionAbstract as String] = caption }
    if caption == nil { tiff[kCGImagePropertyTIFFImageDescription as String] = "OLYMPUS DIGITAL CAMERA" }
    _ = exif
    let properties: [CFString: Any] = [kCGImagePropertyOrientation: 1,
                                       kCGImagePropertyTIFFDictionary: tiff,
                                       kCGImagePropertyExifDictionary: exif,
                                       kCGImagePropertyIPTCDictionary: iptc]
    CGImageDestinationAddImage(dest, bitmap.makeImage()!, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(dest))
    return data as Data
}

@main
private struct DetailsTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakePhotos()
        let provider: LibraryDetailsProviding = SystemPhotoLibraryDetails(access: fake, temporaryDirectory: root)
        let item = LibraryImageItem(id: "synthetic", pixelSize: CGSize(width: 80, height: 40), modificationDate: nil)
        try await Task.detached {
            try provider.validateCurrent(item, albumID: "fixture-album")
            fake.isAlbumMember = false
            defer { fake.isAlbumMember = true }
            do {
                try provider.validateCurrent(item, albumID: "fixture-album")
                preconditionFailure("missing album membership validated")
            } catch let error as CocoaError {
                precondition(error.code == .fileNoSuchFile)
            }
            try provider.validateCurrent(item, albumID: nil)
        }.value
        func details() async -> LibraryPhotoDetails? {
            await withCheckedContinuation { done in
                _ = provider.details(item: item) { value in done.resume(returning: value) }
            }
        }
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            fatalError("Timed out waiting for provider")
        }
        func share(_ data: Data?, orientation: CGImagePropertyOrientation,
                   info: [AnyHashable: Any]? = nil, beforeReply: () -> Void = {}) async throws -> Result<URL, Error> {
            var outcome: Result<URL, Error>?
            fake.response = nil
            _ = provider.prepareCurrentFile(item: item) { outcome = $0 }
            try await wait { fake.response != nil || outcome != nil }
            if let reply = fake.response {
                beforeReply()
                reply(data, "public.jpeg", orientation, info)
            }
            try await wait { outcome != nil }
            return outcome!
        }
        func directories() throws -> [URL] { try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
        func expectFailure(_ result: Result<URL, Error>) {
            if case .success = result { fatalError("unexpected shared file") }
        }

        fake.asset.fixtureMediaType = .video
        fake.names = [(.pairedVideo, "motion.mov"), (.video, "clip.mp4")]
        let video = LibraryImageItem(id: item.id, pixelSize: item.pixelSize, modificationDate: nil, media: .video(duration: 8))
        try await Task.detached { try provider.validateCurrent(video) }.value
        let videoDetails: LibraryPhotoDetails? = await withCheckedContinuation { done in
            _ = provider.details(item: video) { done.resume(returning: $0) }
        }
        precondition(videoDetails?.filename == "clip.mp4" && videoDetails?.pixelSize == video.pixelSize,
                     "video details retain the original filename and dimensions")
        let videoName: String? = await withCheckedContinuation { done in
            _ = provider.filename(item: video) { done.resume(returning: $0) }
        }
        precondition(videoName == "clip.mp4", "filename-only metadata also accepts video assets")
        do {
            try await Task.detached { try provider.validateCurrent(video, albumID: "fixture-album") }.value
        } catch { preconditionFailure("album-scoped filename metadata must accept the current video: \(error)") }
        fake.isAlbumMember = false
        do {
            try await Task.detached { try provider.validateCurrent(video, albumID: "fixture-album") }.value
            preconditionFailure("album-scoped filename metadata must reject a removed video")
        } catch let error as CocoaError { precondition(error.code == .fileNoSuchFile) }
        fake.isAlbumMember = true
        let videoExport: Result<URL, Error> = await withCheckedContinuation { done in
            _ = provider.prepareCurrentFile(item: video) { done.resume(returning: $0) }
        }
        expectFailure(videoExport)
        let videoFocus: LibraryFocusFile? = await withCheckedContinuation { done in
            _ = provider.prepareFocusFile(item: video) { done.resume(returning: $0) }
        }
        precondition(videoFocus == nil && fake.localRequests == 0 && fake.requests == 0,
                     "video metadata never requests a still rendition for EXIF, export, or AF")
        fake.asset.fixtureMediaType = .image
        fake.names = [(.pairedVideo, "motion.mov"), (.fullSizePhoto, "edit.jpg"), (.photo, "camera.heic")]

        let nameOnly: String? = await withCheckedContinuation { done in
            _ = provider.filename(item: item) { done.resume(returning: $0) }
        }
        precondition(nameOnly == "camera.heic" && fake.localRequests == 0 && fake.requests == 0,
                     "filename lookup works with the details panel closed and reads no rendition")
        let metadata = await details()
        precondition(metadata?.filename == "camera.heic", "expected original photo resource filename")
        precondition(metadata?.pixelSize == item.pixelSize && metadata?.captureDate == fake.asset.creationDate)
        precondition(metadata?.modificationDate == nil && fake.requests == 0)
        let revision = Date(timeIntervalSinceReferenceDate: 456)
        fake.asset.revision = revision
        let dated = LibraryImageItem(id: item.id, pixelSize: item.pixelSize, modificationDate: revision)
        let datedDetails: LibraryPhotoDetails? = await withCheckedContinuation { done in
            _ = provider.details(item: dated) { done.resume(returning: $0) }
        }
        precondition(datedDetails?.modificationDate == revision && fake.requests == 0)
        fake.asset.revision = nil

        // Added date, resource size and location come from the asset; nothing reads pixels.
        fake.additionDate = Date(timeIntervalSinceReferenceDate: 789)
        fake.bytes = 1_234_567
        let enriched = await details()
        precondition(enriched?.addedDate == fake.additionDate, "library addition date shown when the system provides one")
        precondition(enriched?.resourceSize == 1_234_567, "photo resource size shown when the system provides one")
        precondition(abs((enriched?.location?.latitude ?? 0) - 12.3) < 0.001
                         && abs((enriched?.location?.longitude ?? 0) - 45.6) < 0.001, "asset location is surfaced")
        precondition(fake.requests == 0, "asset fields never download")
        let enrichedLabels = LibraryDetailsText.rows(for: enriched!).map(\.label)
        precondition(enrichedLabels.contains(L10n.t("sort.added", "添加时间")),
                     "the addition date row is labeled separately from capture and modification")
        precondition(enrichedLabels.contains(L10n.t("exif.originalSize", "原图大小")),
                     "the resource size row says which resource it describes")
        fake.additionDate = nil
        fake.bytes = nil
        let stripped = await details()
        precondition(stripped?.addedDate == nil && stripped?.resourceSize == nil,
                     "fields the running system cannot provide stay empty")
        precondition(!LibraryDetailsText.rows(for: stripped!).map(\.label).contains(L10n.t("sort.added", "添加时间")),
                     "older systems omit the addition date line entirely")

        // EXIF and IPTC are read only from locally available data; nothing downloads.
        let localRequestsBefore = fake.localRequests
        fake.localReply = (describedData(caption: "Harbor sunrise"), UTType.jpeg.identifier, .up, nil)
        let described = await details()
        precondition(fake.requests == 0 && fake.localRequests == localRequestsBefore + 1,
                     "image metadata comes from a local-only request")
        precondition(described?.camera == "Fixture camera FX-1", "camera parsed from local EXIF, got \(described?.camera as Any)")
        precondition(described?.lens == "35mm f/1.4", "lens parsed from local EXIF")
        precondition(described?.shootingParams?.contains("ƒ/1.8") == true, "shooting parameters parsed from local EXIF")
        precondition(described?.title == "Morning harbor", "IPTC headline becomes the title")
        precondition(described?.caption == "Harbor sunrise" && described?.captionIsBoilerplate == false, "IPTC caption shown")
        precondition(described?.keywords == ["sea", "dawn"], "IPTC keywords shown")
        precondition(LibraryDetailsText.rows(for: described!).map(\.value).contains("sea, dawn"),
                     "the keywords row formats the parsed list")
        fake.localReply = (describedData(caption: nil), UTType.jpeg.identifier, .up, nil)
        let boiler = await details()
        precondition(boiler?.caption == "OLYMPUS DIGITAL CAMERA" && boiler?.captionIsBoilerplate == true,
                     "camera placeholder captions are marked as boilerplate")
        fake.localReply = nil
        let withoutData = await details()
        precondition(withoutData?.camera == nil && withoutData?.caption == nil && withoutData?.keywords == nil,
                     "no local data means no image metadata and no download")
        precondition(fake.requests == 0, "image metadata never downloads")

        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            fake.asset.systemCaption = "  Caption edited in Photos  "
            let cloudCaption = await details()
            precondition(cloudCaption?.caption == "Caption edited in Photos", "PhotoKit caption is available even without local rendition bytes")
            fake.localReply = (describedData(caption: "Embedded caption"), UTType.jpeg.identifier, .up, nil)
            let preferredCaption = await details()
            precondition(preferredCaption?.caption == "Caption edited in Photos", "PhotoKit caption takes precedence over embedded caption")
            fake.asset.systemCaption = " \n "
            let fallbackCaption = await details()
            precondition(fallbackCaption?.caption == "Embedded caption", "a blank PhotoKit caption falls back to embedded metadata")
            precondition(fake.requests == 0, "reading a PhotoKit caption does not download rendition data")
            fake.asset.systemCaption = nil
            fake.localReply = nil
        }
        #endif

        fake.holdLocalReply = true
        var localResults: [LibraryPhotoDetails?] = []
        let cancelLocal = provider.details(item: item) { localResults.append($0) }
        try await wait { fake.pendingLocalReply != nil }
        cancelLocal()
        try await wait { !localResults.isEmpty || fake.cancelledLocalRequests == [22] }
        try await wait { !localResults.isEmpty }
        precondition(localResults.count == 1 && localResults[0] == nil && fake.cancelledLocalRequests == [22])
        fake.pendingLocalReply?(photoData(type: .jpeg, orientation: 1), nil, .up, nil)
        fake.pendingLocalReply = nil
        _ = provider.details(item: item) { localResults.append($0) }
        try await wait { fake.pendingLocalReply != nil }
        fake.asset.revision = Date()
        fake.pendingLocalReply?(photoData(type: .jpeg, orientation: 1), nil, .up, nil)
        try await wait { localResults.count == 2 }
        precondition(localResults[1] == nil, "metadata from an obsolete asset revision is discarded after the local read")
        fake.asset.revision = nil
        fake.holdLocalReply = false
        fake.pendingLocalReply = nil

        // Camera focus boxes are staged from local data only, and only while the recorded
        // coordinates still map onto the displayed rendition (unedited assets).
        func focusFile() async -> LibraryFocusFile? {
            await withCheckedContinuation { done in
                _ = provider.prepareFocusFile(item: item) { done.resume(returning: $0) }
            }
        }
        let focusBaseline = fake.localRequests
        fake.asset.edited = true
        let editedFocus = await focusFile()
        precondition(editedFocus == nil, "edited renditions have no known focus coordinate mapping")
        precondition(fake.requests == 0 && fake.localRequests == focusBaseline,
                     "no mapping means no rendition request")
        fake.asset.edited = false
        let withoutLocal = await focusFile()
        precondition(withoutLocal == nil && fake.localRequests == focusBaseline + 1,
                     "cloud-only assets cannot stage a focus source")
        let revisionFocus = await { () async -> LibraryFocusFile? in
            fake.onFetch = { [weak fake] in fake?.asset.revision = Date() }
            defer { fake.onFetch = nil; fake.asset.revision = nil }
            return await focusFile()
        }()
        precondition(revisionFocus == nil, "a revision found while staging discards the focus source")
        let focusBytes = photoData(type: .jpeg, orientation: 1)
        fake.localReply = (focusBytes, UTType.jpeg.identifier, .rightMirrored, nil)
        let localBefore = fake.localRequests
        let focus = await focusFile()
        precondition(fake.requests == 0 && fake.localRequests == localBefore + 1,
                     "focus staging is a single local-only request")
        precondition(focus?.orientation == .rightMirrored && (try? Data(contentsOf: focus!.url)) == focusBytes,
                     "focus staging preserves the local bytes and PhotoKit orientation")
        precondition(focus!.url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
                         == root.standardizedFileURL.path, "focus sources stay in the provider's temporary directory")
        try FileManager.default.removeItem(at: focus!.url.deletingLastPathComponent())
        fake.localReply = nil

        func checkFilename(_ names: [(PHAssetResourceType, String?)], _ expected: String) async throws {
            fake.names = names
            precondition(LibraryPhotoFilename.original(in: names) == expected, "incorrect resource filename for sorting")
            let info = await details()
            precondition(info?.filename == expected)
            let file = try await share(photoData(type: .jpeg, orientation: 1), orientation: .up).get()
            precondition(file.deletingPathExtension().lastPathComponent == (expected as NSString).deletingPathExtension)
            try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        try await checkFilename([(.photo, nil), (.fullSizePhoto, "edit.jpg"), (.photo, ""), (.photo, "dir/second.heic")], "second.heic")
        try await checkFilename([(.alternatePhoto, "alternate.dng"), (.photo, ""), (.fullSizePhoto, "full.jpg")], "full.jpg")
        try await checkFilename([(.pairedVideo, "motion.mov"), (.fullSizePhoto, nil), (.alternatePhoto, ""),
                                 (.alternatePhoto, "alternate.dng")], "alternate.dng")
        fake.names = [(.pairedVideo, "motion.mov")]
        let unnamed = await details()
        precondition(unnamed != nil && unnamed?.filename == nil)
        fake.names = [(.photo, "../../outside.heic")]
        let jpg = photoData(type: .jpeg, orientation: 1)
        let first = try await share(jpg, orientation: .up).get()
        let second = try await share(jpg, orientation: .rightMirrored).get()
        precondition(first.deletingLastPathComponent() != second.deletingLastPathComponent())
        for file in [first, second] {
            precondition(file.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path)
            precondition(UTType(filenameExtension: file.pathExtension) == .jpeg)
        }
        let bytes = try Data(contentsOf: first)
        precondition(bytes == jpg)
        let source = CGImageSourceCreateWithURL(second as CFURL, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        precondition(props[kCGImagePropertyOrientation] as? UInt32 == CGImagePropertyOrientation.rightMirrored.rawValue)
        precondition(props[kCGImagePropertyPixelWidth] as? Int == 80 && props[kCGImagePropertyPixelHeight] as? Int == 40)
        for file in [first, second] { try FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        fake.names = [(.photo, "/")]
        let unnamedFile = try await share(jpg, orientation: .up).get()
        precondition(unnamedFile.deletingLastPathComponent().deletingLastPathComponent().path == root.path)
        precondition(unnamedFile.deletingPathExtension().lastPathComponent == "Photo" && UTType(filenameExtension: unnamedFile.pathExtension) == .jpeg)
        try FileManager.default.removeItem(at: unnamedFile.deletingLastPathComponent())

        let png = photoData(type: .png, orientation: 1)
        let pngURL = try await share(png, orientation: .up).get()
        precondition(pngURL.pathExtension == "png")
        try FileManager.default.removeItem(at: pngURL.deletingLastPathComponent())
        let adjusted = try await share(png, orientation: .leftMirrored).get()
        let adjustedSource = CGImageSourceCreateWithURL(adjusted as CFURL, nil)!
        let adjustedProps = CGImageSourceCopyPropertiesAtIndex(adjustedSource, 0, nil)! as NSDictionary
        precondition(UTType(filenameExtension: adjusted.pathExtension)?.identifier == CGImageSourceGetType(adjustedSource) as String?)
        precondition(adjustedProps[kCGImagePropertyOrientation] as? UInt32 == CGImagePropertyOrientation.leftMirrored.rawValue)
        let input = CGImageSourceCreateWithData(png as CFData, nil)!
        let inputProps = CGImageSourceCopyPropertiesAtIndex(input, 0, nil)! as NSDictionary
        for key in [kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            if let sourceFields = inputProps[key] as? NSDictionary {
                let outputFields = adjustedProps[key] as? NSDictionary
                for (field, value) in sourceFields where (field as? String) != kCGImagePropertyTIFFOrientation as String {
                    precondition(outputFields?[field] as? NSObject == value as? NSObject, "orientation staging lost \(field)")
                }
            }
        }
        precondition((adjustedProps[kCGImagePropertyProfileName] as? String)?.contains("P3") == true)
        try FileManager.default.removeItem(at: adjusted.deletingLastPathComponent())

        expectFailure(try await share(jpg, orientation: .up, info: [PHImageResultIsDegradedKey: true]))
        expectFailure(try await share(Data([1, 2, 3]), orientation: .up))
        expectFailure(try await share(nil, orientation: .up, info: [PHImageErrorKey: CocoaError(.fileReadUnknown)]))
        let cancelled = try await share(jpg, orientation: .up, info: [PHImageCancelledKey: true])
        guard case .failure(let error) = cancelled, error is CancellationError else { fatalError("expected native cancellation") }

        expectFailure(try await share(jpg, orientation: .up) { fake.asset.revision = Date() })
        let changed = await details()
        precondition(changed == nil)
        fake.asset.revision = nil
        expectFailure(try await share(jpg, orientation: .up) { fake.asset.hiddenInLibrary = true })
        fake.asset.hiddenInLibrary = false
        expectFailure(try await share(jpg, orientation: .up) { fake.status = .denied })
        let beforeDenied = fake.requests
        expectFailure(try await share(jpg, orientation: .up))
        precondition(fake.requests == beforeDenied)
        fake.status = .authorized
        fake.afterResources = { @Sendable in fake.visible = false }
        let vanished = await details()
        precondition(vanished == nil)
        fake.visible = true
        fake.afterResources = nil

        fake.response = nil
        var results: [Result<URL, Error>] = []
        let cancel = provider.prepareCurrentFile(item: item) { results.append($0) }
        try await wait { fake.response != nil }
        cancel()
        cancel()
        try await wait { !results.isEmpty }
        precondition(fake.cancelled == [11])
        fake.response?(jpg, nil, .up, nil)
        try await Task.sleep(nanoseconds: 30_000_000)
        guard case .failure(let error) = results[0], error is CancellationError else { fatalError("expected caller cancellation") }
        precondition(results.count == 1)
        // Cancel after bytes hit disk, while the post-write asset validation is still in progress.
        let gate = DispatchSemaphore(value: 0)
        fake.onFetch = {
            if let children = try? FileManager.default.contentsOfDirectory(atPath: root.path), !children.isEmpty {
                precondition(gate.wait(timeout: .now() + 3) == .success)
            }
        }
        fake.response = nil
        var afterWrite: Result<URL, Error>?
        let cancelExport = provider.prepareCurrentFile(item: item) { afterWrite = $0 }
        try await wait { fake.response != nil }
        fake.response?(jpg, nil, .up, nil)
        try await wait {
            guard let folder = try? directories().first,
                  let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
            return !files.isEmpty
        }
        cancelExport()
        gate.signal()
        try await wait { afterWrite != nil }
        guard case .failure(let cancelledExport) = afterWrite, cancelledExport is CancellationError
        else { fatalError("cancelled on-disk export must not transfer ownership") }
        fake.onFetch = nil

        // A revision change first discovered by the post-write check also removes the export directory.
        fake.onFetch = { [weak fake] in
            if let children = try? FileManager.default.contentsOfDirectory(atPath: root.path), !children.isEmpty {
                fake?.asset.revision = Date()
            }
        }
        expectFailure(try await share(jpg, orientation: .up))
        fake.onFetch = nil
        fake.asset.revision = nil

        var cancelledDetails: [LibraryPhotoDetails?] = []
        provider.details(item: item) { cancelledDetails.append($0) }()
        try await wait { !cancelledDetails.isEmpty }
        precondition(cancelledDetails.count == 1 && cancelledDetails[0] == nil)
        let leftovers = try directories()
        precondition(leftovers.isEmpty)
        print("Photo library details and share tests passed")
    }
}
