import ImageIO
@preconcurrency import CoreLocation
import Photos
import UniformTypeIdentifiers

struct LibraryPhotoDetails {
    let filename: String?
    let pixelSize: CGSize
    let captureDate: Date?
    let modificationDate: Date?
    // Fields the running system may not provide stay empty instead of showing a placeholder.
    var addedDate: Date?
    var resourceSize: Int64?
    var location: (latitude: Double, longitude: Double)?
    var camera: String?
    var lens: String?
    var shootingParams: String?
    var title: String?
    var keywords: [String]?
    var caption: String?
    var captionIsBoilerplate = false
}

// Availability is checked twice: the compiler must know the symbols and the runtime must run them.
enum LibraryAssetFields {
    /// PhotoKit gained the library addition date in macOS 26.
    static func addedDate(of asset: PHAsset) -> Date? {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return asset.addedDate }
        #endif
        return nil
    }

    /// PhotoKit exposes the resource size in macOS 27, and it can be empty.
    static func resourceSize(of asset: PHAsset) -> Int64? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            for resource in PHAssetResource.assetResources(for: asset) where resource.type == .photo {
                if let size = resource.dataSize, size > 0 { return Int64(size) }
            }
        }
        #endif
        return nil
    }

    static func caption(of asset: PHAsset) -> String? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            let caption = asset.extendedMetadata.caption?.trimmingCharacters(in: .whitespacesAndNewlines)
            return caption?.isEmpty == false ? caption : nil
        }
        #endif
        return nil
    }

    /// Focus boxes only map onto the displayed rendition while the asset carries no edits.
    static func hasKnownFocusMapping(for asset: PHAsset) -> Bool { !asset.hasAdjustments }
}

/// Asset fields in display order, with absent values omitted.
enum LibraryDetailsText {
    static func rows(for details: LibraryPhotoDetails) -> [(label: String, value: String)] {
        var rows: [(String, String)] = []
        if let name = details.filename, !name.isEmpty {
            rows.append((L10n.t("exif.fileName", "名称"), name))
        }
        rows.append((L10n.t("exif.size", "尺寸"), "\(Int(details.pixelSize.width)) × \(Int(details.pixelSize.height))"))
        let dates = [(L10n.t("exif.date", "拍摄时间"), details.captureDate),
                     (L10n.t("sort.added", "添加时间"), details.addedDate),
                     (L10n.t("sort.modified", "修改时间"), details.modificationDate)]
        for (title, date) in dates {
            if let date { rows.append((title, date.formatted(date: .abbreviated, time: .shortened))) }
        }
        if let size = details.resourceSize, size > 0 {
            rows.append((L10n.t("exif.originalSize", "原图大小"), ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))
        }
        for (title, value) in [(L10n.t("exif.camera", "相机"), details.camera),
                               (L10n.t("exif.lens", "镜头"), details.lens),
                               (L10n.t("exif.params", "拍摄参数"), details.shootingParams),
                               (L10n.t("exif.keywords", "关键词"), details.keywords?.joined(separator: ", "))] {
            if let value, !value.isEmpty { rows.append((title, value)) }
        }
        return rows
    }
}

struct LibraryFocusFile: Sendable {
    let url: URL
    let orientation: CGImagePropertyOrientation
}

@MainActor
protocol LibraryDetailsProviding: Sendable {
    func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void
    func filename(item: LibraryImageItem, completion: @escaping (String?) -> Void) -> () -> Void
    /// Successful completion transfers a file inside its own temporary directory to the caller.
    func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void
    nonisolated func validateCurrent(_ item: LibraryImageItem) throws
    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws
    /// Stages a local-only copy of the current rendition for focus-box parsing, or nil when
    /// the coordinates cannot map onto the displayed rendition or the data is not local.
    /// A successful result transfers a file inside its own temporary directory to the caller.
    func prepareFocusFile(item: LibraryImageItem, completion: @escaping (LibraryFocusFile?) -> Void) -> () -> Void
}

extension LibraryDetailsProviding {
    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
        guard albumID == nil else { throw CocoaError(.fileNoSuchFile) }
        try validateCurrent(item)
    }

    func filename(item: LibraryImageItem, completion: @escaping (String?) -> Void) -> () -> Void {
        details(item: item) { completion($0?.filename) }
    }

    /// Providers without focus support draw nothing instead of guessing coordinates.
    func prepareFocusFile(item: LibraryImageItem, completion: @escaping (LibraryFocusFile?) -> Void) -> () -> Void {
        completion(nil)
        return {}
    }
}

typealias DetailsImageHandler = @Sendable (Data?, String?, CGImagePropertyOrientation, [AnyHashable: Any]?) -> Void

protocol LibraryAssetReading: Sendable {
    var status: PHAuthorizationStatus { get }
    func fetch(_ id: String) -> PHAsset?
}

protocol LibraryDetailsAccess: LibraryAssetReading {
    func contains(_ asset: PHAsset, inAlbum id: String) -> Bool
    func originalFilename(for asset: PHAsset) -> String?
    /// Library addition date; nil below macOS 26 or when PhotoKit has none.
    func addedDate(for asset: PHAsset) -> Date?
    /// Photo resource size in bytes; nil below macOS 27 or when PhotoKit has none.
    func resourceSize(for asset: PHAsset) -> Int64?
    @MainActor func request(_ asset: PHAsset, options: PHImageRequestOptions,
                            result: @escaping DetailsImageHandler) -> PHImageRequestID
    @MainActor func cancel(_ id: PHImageRequestID)
}

struct SystemDetailsAccess: LibraryDetailsAccess {
    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    func fetch(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: LibraryAssetFetch.visible()).firstObject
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

extension LibraryAssetReading {
    var canRead: Bool { [.authorized, .limited].contains(status) }

    func current(_ item: LibraryImageItem, allowsVideo: Bool = false) throws -> PHAsset {
        try Task.checkCancellation()
        guard canRead else { throw CocoaError(.fileReadNoPermission) }
        guard !item.isVideo || allowsVideo else { throw CocoaError(.featureUnsupported) }
        let mediaType: PHAssetMediaType = item.isVideo ? .video : .image
        guard let asset = fetch(item.id), asset.localIdentifier == item.id, !asset.isHidden, asset.mediaType == mediaType,
              asset.modificationDate == item.modificationDate,
              CGSize(width: asset.pixelWidth, height: asset.pixelHeight) == item.pixelSize
        else { throw CocoaError(.fileNoSuchFile) }
        return asset
    }
}

extension LibraryDetailsAccess {
    func addedDate(for asset: PHAsset) -> Date? { LibraryAssetFields.addedDate(of: asset) }
    func resourceSize(for asset: PHAsset) -> Int64? { LibraryAssetFields.resourceSize(of: asset) }

    fileprivate func namedAsset(_ item: LibraryImageItem, allowsVideo: Bool = false) async throws -> (PHAsset, String?) {
        let asset = try current(item, allowsVideo: allowsVideo)
        let name = originalFilename(for: asset)
        return (try current(item, allowsVideo: allowsVideo), name)
    }

    fileprivate func snapshot(_ item: LibraryImageItem) async throws -> LibraryPhotoDetails {
        let asset = try current(item, allowsVideo: true)
        let filename = originalFilename(for: asset)
        let added = addedDate(for: asset)
        let size = resourceSize(for: asset)
        let location = asset.location?.coordinate
        let caption = LibraryAssetFields.caption(of: asset)
        let fresh = try current(item, allowsVideo: true)
        var details = LibraryPhotoDetails(filename: filename, pixelSize: item.pixelSize,
                                          captureDate: fresh.creationDate, modificationDate: fresh.modificationDate)
        details.addedDate = added
        details.resourceSize = size
        if let location, CLLocationCoordinate2DIsValid(location) {
            details.location = (location.latitude, location.longitude)
        }
        details.caption = caption
        if !item.isVideo, let rendition = try? await CurrentPhotoDownload(self).image(for: fresh, network: false) {
            let parsed = LocalImageMetadata.read(rendition.data)
            details.camera = parsed.camera
            details.lens = parsed.lens
            details.shootingParams = parsed.shootingParams
            details.title = parsed.title
            details.keywords = parsed.keywords
            if caption == nil {
                details.caption = parsed.caption
                details.captionIsBoilerplate = parsed.captionIsBoilerplate
            }
        }
        _ = try current(item, allowsVideo: true)
        return details
    }
}

/// Camera and IPTC fields parsed from the locally available rendition data.
private struct LocalImageMetadata {
    var camera: String?
    var lens: String?
    var shootingParams: String?
    var title: String?
    var keywords: [String]?
    var caption: String?
    var captionIsBoilerplate = false

    private static func clean(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        return t.isEmpty ? nil : t
    }
    private static func list(_ v: Any?) -> [String] {
        if let a = v as? [Any] { return a.compactMap { clean($0) } }
        return clean(v).map { [$0] } ?? []
    }
    private static func shutter(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds >= 1 { return String(format: "%.1f s", seconds) }
        return Int(exactly: (1 / seconds).rounded()).map { "1/\($0) s" }
    }

    static func read(_ data: Data) -> LocalImageMetadata {
        var metadata = LocalImageMetadata()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return metadata }
        let exif = props[kCGImagePropertyExifDictionary] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [String: Any]
        let iptc = props[kCGImagePropertyIPTCDictionary] as? [String: Any]
        let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        func text(_ path: String) -> String? {
            guard let xmp else { return nil }
            return clean(CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?)
        }
        func iptcText(_ key: CFString) -> String? { list(iptc?[key as String]).first }
        func iptcList(_ key: CFString) -> [String] { list(iptc?[key as String]) }

        if let model = clean(tiff?["Model"]), !model.isEmpty {
            let make = clean(tiff?["Make"])
            metadata.camera = (make.map { model.hasPrefix($0) } ?? false) ? model
                : [make, model].compactMap { $0 }.joined(separator: " ")
        }
        metadata.lens = clean(exif?["LensModel"])
        var shot: [String] = []
        if let t = exif?["ExposureTime"] as? Double, let value = shutter(t) { shot.append(value) }
        if let f = exif?["FNumber"] as? Double, f > 0 { shot.append(String(format: "ƒ/%.1f", f)) }
        if let iso = (exif?["ISOSpeedRatings"] as? [Any])?.compactMap({ $0 as? Int }).first { shot.append("ISO \(iso)") }
        if let fl = exif?["FocalLength"] as? Double, fl > 0 { shot.append(String(format: "%.0f mm", fl)) }
        metadata.shootingParams = shot.isEmpty ? nil : shot.joined(separator: " · ")
        metadata.title = iptcText(kCGImagePropertyIPTCHeadline) ?? text("photoshop:Headline")
            ?? iptcText(kCGImagePropertyIPTCObjectName) ?? text("dc:title")
        let keywords = iptcList(kCGImagePropertyIPTCKeywords)
        metadata.keywords = keywords.isEmpty ? nil : keywords
        // The XMP caption often carries the full text that IPTC truncated at 2000 bytes.
        var captions = [iptcText(kCGImagePropertyIPTCCaptionAbstract), text("dc:description"),
                        clean(tiff?[kCGImagePropertyTIFFImageDescription as String])].compactMap { $0 }
        if let first = captions.first,
           let fuller = captions.dropFirst().first(where: { $0.count > first.count && $0.hasPrefix(first.prefix(200)) }) {
            captions[0] = fuller
        }
        if let real = captions.first(where: { !CaptionBoilerplate.matches($0) }) {
            metadata.caption = real
        } else if let placeholder = captions.first {
            metadata.caption = placeholder
            metadata.captionIsBoilerplate = true
        }
        return metadata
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

    func image(for asset: PHAsset, network: Bool) async throws -> CurrentPhotoData {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let options = PHImageRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = network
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

    nonisolated func validateCurrent(_ item: LibraryImageItem) throws { _ = try access.current(item, allowsVideo: true) }

    nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
        let asset = try access.current(item, allowsVideo: true)
        if let albumID {
            guard access.contains(asset, inAlbum: albumID) else { throw CocoaError(.fileNoSuchFile) }
            _ = try access.current(item, allowsVideo: true)
        }
    }

    func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void {
        let task = Task { [access] in
            let details = try? await access.snapshot(item)
            completion(Task.isCancelled || !access.canRead ? nil : details)
        }
        return { @Sendable in task.cancel() }
    }

    func filename(item: LibraryImageItem, completion: @escaping (String?) -> Void) -> () -> Void {
        let task = Task { [access] in
            let filename = try? await access.namedAsset(item, allowsVideo: true).1
            completion(Task.isCancelled || !access.canRead ? nil : filename)
        }
        return { @Sendable in task.cancel() }
    }

    func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
        let task = Task { [access, temporaryDirectory] in
            do {
                let (asset, filename) = try await access.namedAsset(item)
                let image = try await CurrentPhotoDownload(access).image(for: asset, network: true)
                let url = try await image.export(item: item, access: access, root: temporaryDirectory, filename: filename)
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

    func prepareFocusFile(item: LibraryImageItem, completion: @escaping (LibraryFocusFile?) -> Void) -> () -> Void {
        let task = Task { [access, temporaryDirectory] in
            let file = try? await access.focusFile(item: item, root: temporaryDirectory)
            if Task.isCancelled || !access.canRead {
                if let file { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
                completion(nil)
            } else {
                completion(file)
            }
        }
        return { @Sendable in task.cancel() }
    }
}

extension LibraryDetailsAccess {
    /// Only unedited assets have a known mapping between the recorded focus coordinates and
    /// the displayed rendition. The copy is staged from local data only; nothing downloads.
    func focusFile(item: LibraryImageItem, root: URL) async throws -> LibraryFocusFile? {
        let asset = try current(item)
        guard LibraryAssetFields.hasKnownFocusMapping(for: asset),
              let rendition = try? await CurrentPhotoDownload(self).image(for: asset, network: false),
              LibraryAssetFields.hasKnownFocusMapping(for: try current(item)) else { return nil }
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("FocusSource")
        do {
            try rendition.data.write(to: url)
            _ = try current(item)
        }
        catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return LibraryFocusFile(url: url, orientation: rendition.orientation)
    }
}
