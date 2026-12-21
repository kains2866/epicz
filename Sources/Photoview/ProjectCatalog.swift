#if !FLIPIC_PRO
import Foundation

struct DeskProject: Codable, Equatable {
    enum Status: String, Codable, CaseIterable { case todo, culling, delivered }
    enum Color: String, Codable, CaseIterable { case none, red, orange, yellow, green, blue, purple, gray }
    var id = UUID()
    private(set) var folder: URL
    private var identity: RawFileSafety.FileIdentity
    var group = ""
    var color = Color.none
    var status = Status.todo

    init(folder: URL, group: String = "", color: Color = .none, status: Status = .todo) throws {
        guard let stamp = RawFileSafety.FileIdentity(at: folder, directory: true) else { throw CocoaError(.fileReadNoSuchFile) }
        self.folder = folder
        identity = stamp
        self.group = group
        self.color = color
        self.status = status
    }

    mutating func relocate(to directory: URL) throws {
        guard let stamp = RawFileSafety.FileIdentity(at: directory, directory: true) else { throw CocoaError(.fileReadNoSuchFile) }
        folder = directory
        identity = stamp
    }

    func scan() throws -> [DeskPhoto] {
        func verify() throws {
            guard let current = RawFileSafety.FileIdentity(at: folder, directory: true), identity.isSameFile(as: current) else {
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
        guard Set(list.map(\.id)).count == list.count,
              Set(list.map { $0.folder.standardizedFileURL.path }).count == list.count,
              list.allSatisfy({ $0.folder.isFileURL && $0.folder.path.hasPrefix("/") }) else {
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
    let marked: Bool
    let stars: Int
    let stamp: FolderWatcher.Stamp?

    var isCurrent: Bool { stamp != nil && FolderWatcher.stamp(of: url) == stamp }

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
            let stars = autoreleasepool {
                Rating.readBoth(item.url, hasSidecar: sidecar != nil && model.allowsSidecar(for: item.url), sidecar: sidecar).rating
            }
            photos.append(DeskPhoto(url: item.url, marked: item.marked, stars: stars, stamp: item.thumbnailStamp))
        }
        return photos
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
