import AppKit
import CleanupCore
import ImageIO

func cleanupText(_ key: String) -> String { L10n.t("cleanup.ui." + key, key) }

@MainActor enum CleanupSource {
    case folder(FolderModel)
    case photos(SystemLibraryProviding, LibraryAssets, String, LibraryAlbum?, Bool)

    var namespace: String? {
        switch self {
        case .folder: return "files"
        case let .photos(provider, _, _, _, _):
            return provider.cleanupNamespace.map { "photos:\($0)" }
        }
    }
    // Expire each directory independently. Decisions still follow the original
    // files: keys across directories, aliases and filtered views.
    nonisolated static func folderIndexNamespace(_ directory: URL) async -> String? {
        let url = directory.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let filesystem = volume ?? "\(info.st_dev):\(url.path)"
        let inode = info.st_ino == 0 ? url.path : String(info.st_ino)
        let birth = info.st_birthtimespec
        return "folder:" + CleanupResourceIdentity.groupKey(["\(filesystem):\(inode):\(birth.tv_sec):\(birth.tv_nsec)"])
    }

    nonisolated static func workerCount(for folder: URL?) async -> Int {
        if let folder, Volumes.isSlowStorage(folder) { return 1 }
        return min(4, CleanupScanner.workers)
    }
    var title: String {
        switch self {
        case .folder(let folder):
            let name = folder.folderURL?.lastPathComponent ?? cleanupText("scope")
            return folder.hasCleanupSearchScope ? name + " · " + L10n.t("photoLibrary.review.searchScope", "搜索结果") : name
        case .photos(_, _, let name, _, _): return name
        }
    }
    var count: Int {
        switch self {
        case .folder(let folder): return folder.items.count
        case .photos(_, let assets, _, _, _): return assets.count
        }
    }
    var scanCount: Int {
        switch self {
        case .folder(let folder): return folder.cleanupUnits().count
        case .photos(_, let assets, _, _, _): return assets.photoCount
        }
    }
    var provider: SystemLibraryProviding? {
        if case .photos(let provider, _, _, _, _) = self { return provider }
        return nil
    }
    var album: LibraryAlbum? {
        if case .photos(_, _, _, let album, _) = self { return album }
        return nil
    }
    var canExpand: Bool {
        if case .photos(_, _, _, let album, let search) = self { return search || album != nil }
        return false
    }
}

struct CleanupPhoto {
    let key: CleanupKey
    let file: CleanupFolderResources?
    let unit: CleanupUnit?
    let asset: LibraryImageItem?
    var name: String
    var pixels: CGSize
    var date: Date?
    var quality: Float = 0
    var blurry = false
    var closed = false
    var digest: String?
    var id: String { key.id }
    var detail: String {
        var values = [String]()
        if let file {
            values.append(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
            if file.hardLink { values.append(cleanupText("hardlink")) }
        }
        if closed { values.append(CleanupCategory.closedEyes.title) }
        if blurry { values.append(CleanupCategory.blurry.title) }
        values.append("\(Int(pixels.width)) × \(Int(pixels.height))")
        if let file { values += file.urls.dropFirst().map { $0.pathExtension.uppercased() } }
        if asset?.isLivePhoto == true { values.append("Live Photo") }
        if let date { values.append(date.formatted(date: .abbreviated, time: .shortened)) }
        return values.joined(separator: " · ")
    }

    static func read(_ unit: CleanupUnit, inventory: CleanupFolderResources.Inventory) async -> Self? {
        guard let file = CleanupFolderResources(unit: unit, inventory: inventory) else { return nil }
        for movie in file.urls where Video.isVideo(movie) {
            do { try await LivePair.verify(unit.primary, movie) } catch { return nil }
        }
        return autoreleasepool {
            let url = unit.primary
            let properties = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
                CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any]
            }
            let pixels = CGSize(width: properties?[kCGImagePropertyPixelWidth] as? CGFloat ?? 0,
                                height: properties?[kCGImagePropertyPixelHeight] as? CGFloat ?? 0)
            let date = FolderModel.readCaptureDate(url: url, fallback: nil)
            return Self(key: CleanupKey(id: "files:" + file.id, version: file.version), file: file, unit: unit,
                        asset: nil, name: url.lastPathComponent, pixels: pixels,
                        date: date == .distantPast ? nil : date)
        }
    }

    @MainActor func image(_ size: Int, provider: SystemLibraryProviding?) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let asset, let provider {
            return await LibraryLocalImageRead().read(asset, maxPixel: CGFloat(size), from: provider)
        }
        guard let unit else { return nil }
        return await Self.thumbnail(unit.primary, size: size)
    }
    private static func thumbnail(_ url: URL, size: Int) async -> CGImage? {
        autoreleasepool { ImageLoader.renderThumbnail(url: url, maxPixel: CGFloat(size), allowEmbedded: CleanupUnit.isRaw(url)) }
    }
    func fileDigest() async -> String? { file?.digest() }
}
