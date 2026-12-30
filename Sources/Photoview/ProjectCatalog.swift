#if !FLIPIC_PRO
import Foundation
import Photos

struct DeskProject: Codable, Equatable {
    enum SourceKind: String, Codable, Equatable { case folder, photosAlbum }
    enum Status: String, Codable, CaseIterable { case todo, culling, delivered }
    enum Color: String, Codable, CaseIterable { case none, red, orange, yellow, green, blue, purple, gray }

    static let allPhotosIdentifier = "__epicz_all_photos__"

    var id = UUID()
    private(set) var folder: URL
    private var identity: RawFileSafety.FileIdentity?
    var group = ""
    var color = Color.none
    var status = Status.todo
    var sourceKind: SourceKind?
    var albumIdentifier: String?
    var albumTitle: String?
    var workflowPresetID: UUID?
    var lastDeliverySummary: String?

    var isPhotosAlbum: Bool { sourceKind == .photosAlbum }
    var displayName: String {
        if isPhotosAlbum {
            return albumTitle?.isEmpty == false ? albumTitle! : L10n.t("library.allPhotos", "所有照片")
        }
        return folder.lastPathComponent
    }
    var displayPath: String {
        isPhotosAlbum ? L10n.t("wb.photosSource", "系统照片图库") : folder.path
    }

    init(folder: URL, group: String = "", color: Color = .none, status: Status = .todo) throws {
        guard let stamp = RawFileSafety.FileIdentity(at: folder, directory: true) else { throw CocoaError(.fileReadNoSuchFile) }
        self.folder = folder
        identity = stamp
        self.group = group
        self.color = color
        self.status = status
        self.sourceKind = nil
        self.albumIdentifier = nil
        self.albumTitle = nil
    }

    init(photosAlbumIdentifier: String, title: String, group: String = "", color: Color = .blue, status: Status = .todo) {
        let encoded = photosAlbumIdentifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? UUID().uuidString
        self.folder = URL(string: "epicz-photos://album/\(encoded)")!
        self.identity = nil
        self.group = group
        self.color = color
        self.status = status
        self.sourceKind = .photosAlbum
        self.albumIdentifier = photosAlbumIdentifier
        self.albumTitle = title
    }

    mutating func relocate(to directory: URL) throws {
        guard !isPhotosAlbum else { return }
        guard let stamp = RawFileSafety.FileIdentity(at: directory, directory: true) else { throw CocoaError(.fileReadNoSuchFile) }
        folder = directory
        identity = stamp
    }

    func scan() throws -> [DeskPhoto] {
        if isPhotosAlbum {
            return try DeskPhoto.scanPhotosAlbum(identifier: albumIdentifier ?? Self.allPhotosIdentifier)
        }
        func verify() throws {
            guard let identity,
                  let current = RawFileSafety.FileIdentity(at: folder, directory: true),
                  identity.isSameFile(as: current) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        try verify()
        let photos = try DeskPhoto.scan(folder)
        try verify()
        return photos
    }

    static func reference(_ url: URL) throws -> URL {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let folder = URL(fileURLWithPath: url.standardizedFileURL.resolvingSymlinksInPath().path, isDirectory: true)
        guard !ViewerWindowController.isPhotosPackage(folder),
              try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: folder])
        }
        return folder
    }
}

struct ProjectCatalog {
    private struct Document: Codable {
        var version = 1
        var projects: [DeskProject]
    }
    let file: URL
    private var original: Data?
    private(set) var projects: [DeskProject]

    private static func read(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    init(file: URL) throws {
        self.file = file
        original = try Self.read(file)
        projects = []
        if let original {
            let document = try JSONDecoder().decode(Document.self, from: original)
            guard document.version == 1 else { throw CocoaError(.fileReadUnknown) }
            try Self.validate(document.projects)
            projects = document.projects
        }
    }

    private static func validate(_ list: [DeskProject]) throws {
        let folderProjects = list.filter { !$0.isPhotosAlbum }
        let albumProjects = list.filter(\.isPhotosAlbum)
        guard Set(list.map(\.id)).count == list.count,
              Set(folderProjects.map { $0.folder.standardizedFileURL.path }).count == folderProjects.count,
              folderProjects.allSatisfy({ $0.folder.isFileURL && $0.folder.path.hasPrefix("/") }),
              Set(albumProjects.compactMap(\.albumIdentifier)).count == albumProjects.count,
              albumProjects.allSatisfy({ $0.albumIdentifier?.isEmpty == false }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    mutating func save(_ list: [DeskProject]) throws {
        try Self.validate(list)
        let bytes = try JSONEncoder().encode(Document(projects: list))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { url in
            result = Result {
                guard try Self.read(url) == original else { throw CocoaError(.fileWriteFileExists) }
                try bytes.write(to: url, options: .atomic)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
        original = bytes
        projects = list
    }
}

struct DeskPhoto {
    let url: URL
    var marked: Bool
    var stars: Int
    var favorite: Bool
    let stamp: FolderWatcher.Stamp?
    let assetIdentifier: String?
    let customName: String?

    var displayName: String { customName ?? url.lastPathComponent }
    var isPhotosAsset: Bool { assetIdentifier != nil }
    var isCurrent: Bool {
        if isPhotosAsset { return true }
        return stamp != nil && FolderWatcher.stamp(of: url) == stamp
    }

    init(url: URL, marked: Bool, stars: Int, stamp: FolderWatcher.Stamp?,
         favorite: Bool = false, assetIdentifier: String? = nil, customName: String? = nil) {
        self.url = url
        self.marked = marked
        self.stars = stars
        self.favorite = favorite
        self.stamp = stamp
        self.assetIdentifier = assetIdentifier
        self.customName = customName
    }

    static func scan(_ folder: URL, list: (URL, [URLResourceKey]) throws -> [URL] = {
        try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: $1, options: .skipsHiddenFiles)
    }) throws -> [DeskPhoto] {
        try Task.checkCancellation()
        guard try DeskProject.reference(folder).path == folder.path else { throw CocoaError(.fileReadNoPermission) }
        let files = try list(folder, FolderModel.openEnumerationKeys(for: folder) + [.isRegularFileKey])
        try Task.checkCancellation()
        var regularFiles = Set<String>()
        for (index, file) in files.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let name = file.lastPathComponent
            guard ImageLoader.isSupportedExtension(name),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            regularFiles.insert(name)
        }
        guard !regularFiles.isEmpty else { return [] }
        try Task.checkCancellation()
        let model = FolderModel()
        model.open(url: folder, listedEntries: files)
        try Task.checkCancellation()
        guard model.folderURL == folder, FileManager.default.isReadableFile(atPath: folder.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        var photos: [DeskPhoto] = []
        for item in model.items where !Video.isVideo(item.url) {
            try Task.checkCancellation()
            guard regularFiles.contains(item.url.lastPathComponent) else { continue }
            let sidecar = model.xmpFiles[Rating.sidecarStem(for: item.url)]
            let meta = autoreleasepool {
                Rating.readBoth(item.url, hasSidecar: sidecar != nil && model.allowsSidecar(for: item.url), sidecar: sidecar)
            }
            let isFav = item.tagColors.contains(.red) || meta.label == .red
            photos.append(DeskPhoto(url: item.url, marked: item.marked, stars: meta.rating,
                                    stamp: item.thumbnailStamp, favorite: isFav))
        }
        return photos
    }

    static func scanPhotosAlbum(identifier: String) throws -> [DeskPhoto] {
        try Task.checkCancellation()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw CocoaError(.fileReadNoPermission)
        }
        let collection: PHAssetCollection?
        if identifier == DeskProject.allPhotosIdentifier {
            collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject
        } else {
            collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject
        }
        guard let collection else { throw CocoaError(.fileReadNoSuchFile) }

        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(in: collection, options: opts)
        let picksStore = LibraryPicksStore(libraryIdentifier: "system")
        let picksState = picksStore.state()

        var photos: [DeskPhoto] = []
        photos.reserveCapacity(result.count)
        for i in 0..<result.count {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            let asset = result.object(at: i)
            let id = asset.localIdentifier
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "\(i)"
            let url = URL(string: "epicz-photos://asset/\(encoded)")!
            let filename = LibraryPhotoFilename.original(for: asset) ?? "Photo \(i + 1)"
            let stars = picksState.rating(of: id) ?? PhotoKitRating.read(asset) ?? 0
            photos.append(DeskPhoto(
                url: url,
                marked: picksState.isPicked(id),
                stars: stars,
                stamp: nil,
                favorite: asset.isFavorite,
                assetIdentifier: id,
                customName: filename
            ))
        }
        return photos
    }

    static func photosAlbumChoices() -> [(id: String, title: String, count: Int)] {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        var choices: [(id: String, title: String, count: Int)] = []

        if let all = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil).firstObject {
            let count = PHAsset.fetchAssets(in: all, options: nil).count
            choices.append((DeskProject.allPhotosIdentifier, L10n.t("library.allPhotos", "所有照片"), count))
        }
        if let favs = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumFavorites, options: nil).firstObject {
            let count = PHAsset.fetchAssets(in: favs, options: nil).count
            choices.append((favs.localIdentifier, favs.localizedTitle ?? L10n.t("menu.favorite", "Photos 收藏"), count))
        }
        let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        userAlbums.enumerateObjects { album, _, _ in
            guard let title = album.localizedTitle, !title.isEmpty else { return }
            let count = PHAsset.fetchAssets(in: album, options: nil).count
            choices.append((album.localIdentifier, title, count))
        }
        return choices
    }
}

enum DeskPhotoMutation {
    static let libraryPicksStore = LibraryPicksStore(libraryIdentifier: "system")

    static func setMarked(_ on: Bool, photos: [DeskPhoto], completion: @escaping @MainActor (Set<URL>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var succeeded = Set<URL>()
            let libraryIDs = photos.compactMap(\.assetIdentifier)
            if !libraryIDs.isEmpty {
                libraryPicksStore.setPicked(on, ids: libraryIDs)
                for p in photos where p.isPhotosAsset { succeeded.insert(p.url) }
            }
            for photo in photos where !photo.isPhotosAsset {
                if Marks.set(on, for: photo.url) {
                    succeeded.insert(photo.url)
                    if FileManager.default.fileExists(atPath: XMPSidecarSync.sidecarURL(for: photo.url).path) {
                        _ = XMPSidecarSync.exportPhoto(photo.url, marked: on, rating: photo.stars, label: photo.favorite ? .red : nil)
                    }
                }
            }
            DispatchQueue.main.async { completion(succeeded) }
        }
    }

    static func setStars(_ rating: Int, photos: [DeskPhoto], completion: @escaping @MainActor (Set<URL>) -> Void) {
        let clamped = min(max(rating, 0), 5)
        DispatchQueue.global(qos: .userInitiated).async {
            var succeeded = Set<URL>()
            let libraryIDs = photos.compactMap(\.assetIdentifier)
            if !libraryIDs.isEmpty {
                libraryPicksStore.setLocalRating(clamped == 0 ? nil : clamped, ids: libraryIDs)
                for p in photos where p.isPhotosAsset { succeeded.insert(p.url) }
            }
            for photo in photos where !photo.isPhotosAsset {
                if Rating.write(clamped, to: photo.url) {
                    succeeded.insert(photo.url)
                }
            }
            DispatchQueue.main.async { completion(succeeded) }
        }
    }

    static func setFavorite(_ on: Bool, photos: [DeskPhoto], completion: @escaping @MainActor (Set<URL>) -> Void) {
        var folderSucceeded = Set<URL>()
        for photo in photos where !photo.isPhotosAsset {
            if FinderTags.set(.red, on: on, for: photo.url) {
                folderSucceeded.insert(photo.url)
                _ = Rating.writeLabel(on ? .red : nil, to: photo.url)
            }
        }
        let libraryPhotos = photos.filter(\.isPhotosAsset)
        let libraryIDs = libraryPhotos.compactMap(\.assetIdentifier)
        guard !libraryIDs.isEmpty else {
            DispatchQueue.main.async { completion(folderSucceeded) }
            return
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: libraryIDs, options: nil)
        PHPhotoLibrary.shared().performChanges({
            assets.enumerateObjects { asset, _, _ in
                PHAssetChangeRequest(for: asset).isFavorite = on
            }
        }) { ok, _ in
            var all = folderSucceeded
            if ok {
                for p in libraryPhotos { all.insert(p.url) }
            }
            DispatchQueue.main.async { completion(all) }
        }
    }
}

struct DeskSelection {
    var selected: Set<URL> = []
    var focus: URL?

    mutating func reconcile(_ urls: [URL]) {
        selected.formIntersection(urls)
        if let focus, selected.contains(focus) { return }
        focus = urls.first(where: selected.contains) ?? urls.first
        if let focus { selected.insert(focus) }
    }

    func comparison(in urls: [URL]) -> [URL] {
        guard let focus, let index = urls.firstIndex(of: focus), urls.count > 1 else { return [] }
        let picked = urls.filter(selected.contains)
        if picked.count > 1 { return picked }
        return [focus, urls[(index + 1) % urls.count]]
    }
}
#endif
