// From the repository root:
// swiftc -Xfrontend -enable-actor-data-race-checks Sources/Photoview/SystemPhotoLibrary{Source,Details}.swift scripts/test_system_photo_library_details.swift -o /tmp/epicz-details-test && /tmp/epicz-details-test
import AppKit
import ImageIO
@preconcurrency import Photos
import UniformTypeIdentifiers

private final class Asset: PHAsset, @unchecked Sendable {
    var hiddenInLibrary = false
    var fixtureMediaType: PHAssetMediaType = .image
    var revision: Date?
    override var localIdentifier: String { "synthetic" }
    override var isHidden: Bool { hiddenInLibrary }
    override var mediaType: PHAssetMediaType { fixtureMediaType }
    override var creationDate: Date? { Date(timeIntervalSinceReferenceDate: 123) }
    override var modificationDate: Date? { revision }
    override var pixelWidth: Int { 80 }
    override var pixelHeight: Int { 40 }
}

private final class FakePhotos: LibraryDetailsAccess, @unchecked Sendable {
    let asset = Asset()
    var status: PHAuthorizationStatus = .limited
    var visible = true
    var names: [(PHAssetResourceType, String?)] = [(.pairedVideo, "motion.mov"), (.fullSizePhoto, "edit.jpg"),
                                                   (.photo, "camera.heic")]
    var afterResources: (@Sendable () -> Void)?
    var onFetch: (@Sendable () -> Void)?
    func fetch(_ id: String) -> PHAsset? {
        precondition(!Thread.isMainThread)
        onFetch?()
        return visible && id == asset.localIdentifier ? asset : nil
    }
    func originalFilename(for asset: PHAsset) -> String? {
        precondition(!Thread.isMainThread)
        afterResources?()
        return LibraryPhotoFilename.original(in: names, mediaType: asset.mediaType)
    }
    @MainActor var response: DetailsImageHandler?
    @MainActor var requests = 0
    @MainActor var cancelled: [PHImageRequestID] = []
    @MainActor func request(_ asset: PHAsset, options: PHImageRequestOptions,
                            result: @escaping DetailsImageHandler) -> PHImageRequestID {
        precondition(asset === self.asset && options.version == .current && options.isNetworkAccessAllowed && !options.isSynchronous)
        response = result
        requests += 1
        return 11
    }
    @MainActor func cancel(_ id: PHImageRequestID) { cancelled.append(id) }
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

@main
private struct DetailsTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakePhotos()
        let provider: LibraryDetailsProviding = SystemPhotoLibraryDetails(access: fake, temporaryDirectory: root)
        let item = LibraryImageItem(id: "synthetic", pixelSize: CGSize(width: 80, height: 40), modificationDate: nil)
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
        precondition(videoDetails?.filename == "clip.mp4")
        let videoExport: Result<URL, Error> = await withCheckedContinuation { done in
            _ = provider.prepareCurrentFile(item: video) { done.resume(returning: $0) }
        }
        expectFailure(videoExport)
        precondition(fake.requests == 0, "video metadata cannot fall through to still file preparation")
        fake.asset.fixtureMediaType = .image
        fake.names = [(.pairedVideo, "motion.mov"), (.fullSizePhoto, "edit.jpg"), (.photo, "camera.heic")]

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
