import Darwin
@preconcurrency import Photos
import UniformTypeIdentifiers

extension PHAssetResource {
    var libraryContentType: UTType? {
        if #available(macOS 26, *) { return contentType }
        return UTType(uniformTypeIdentifier)
    }
}

protocol LibraryOriginalAccess: LibraryAssetReading {
    func resources(_ asset: PHAsset) -> [PHAssetResource]
    func request(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                 receive: @escaping @Sendable (Data) -> Void, finish: @escaping @Sendable (Error?) -> Void) -> Int32
    func cancelResource(_ id: Int32)
}

extension SystemDetailsAccess: LibraryOriginalAccess {
    func resources(_ asset: PHAsset) -> [PHAssetResource] { PHAssetResource.assetResources(for: asset) }

    func request(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                 receive: @escaping @Sendable (Data) -> Void, finish: @escaping @Sendable (Error?) -> Void) -> Int32 {
        PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: receive,
                                                   completionHandler: finish)
    }

    func cancelResource(_ id: Int32) { PHAssetResourceManager.default().cancelDataRequest(id) }
}

/// Cancellation can precede request ID delivery. PhotoKit serializes the data and completion callbacks.
final class ResourceTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: Int32?
    private var cancelled = false
    private var completed = false
    private var writeError: Error?
    private let access: LibraryOriginalAccess

    init(_ access: LibraryOriginalAccess) { self.access = access }

    private func cancel() {
        let id: Int32? = lock.withLock {
            guard !cancelled, !completed else { return nil }
            cancelled = true
            return requestID
        }
        if let id { access.cancelResource(id) }
    }

    func copy(_ resource: PHAssetResource, into file: FileHandle, network: Bool = true,
              progress: PHAssetResourceProgressHandler? = nil) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = network
                options.progressHandler = progress
                let id = access.request(resource, options: options) { data in
                    guard !self.lock.withLock({ self.cancelled }) else { return }
                    do { try file.write(contentsOf: data) } catch {
                        self.writeError = error
                        self.cancel()
                    }
                } finish: { error in
                    self.lock.withLock { self.completed = true }
                    if let error = self.writeError ?? error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
                let cancelNow = lock.withLock {
                    requestID = id
                    return cancelled && !completed
                }
                if cancelNow { access.cancelResource(id) }
            }
        } onCancel: { self.cancel() }
        try Task.checkCancellation()
        guard try file.offset() > 0 else { throw CocoaError(.fileReadCorruptFile) }
        try file.synchronize()
    }
}

/// Pin the selected directory and its security scope while the chooser's grant is active.
final class LibraryOriginalDestination: Sendable {
    let folder: URL
    let handle: FileHandle
    private let scoped: Bool

    init(_ folder: URL) throws {
        self.folder = folder
        scoped = folder.startAccessingSecurityScopedResource()
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            if scoped { folder.stopAccessingSecurityScopedResource() }
            throw error
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try validate()
    }

    deinit { if scoped { folder.stopAccessingSecurityScopedResource() } }

    func validate() throws {
        var actual = stat(), expected = stat(), path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(handle.fileDescriptor, &expected) == 0, stat(folder.path, &actual) == 0,
              expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino,
              fcntl(handle.fileDescriptor, F_GETPATH, &path) == 0 else { throw CocoaError(.fileNoSuchFile) }
        guard !LibraryPhotoPackage.contains(folder), !LibraryPhotoPackage.contains(URL(fileURLWithPath: String(cString: path)))
        else { throw CocoaError(.fileWriteNoPermission) }
    }
}

enum LibraryOriginals {
    private static func filename(_ resource: PHAssetResource) throws -> (stem: String, ext: String) {
        let filename: String?
        #if compiler(>=6.4)
        if #available(macOS 27, *) { filename = resource.filename } else { filename = resource.originalFilename }
        #else
        filename = resource.originalFilename
        #endif
        let type = resource.libraryContentType
        let name = ((filename ?? "") as NSString).lastPathComponent as NSString
        let original = name.pathExtension
        let ext = type?.tags[.filenameExtension]?.contains(where: { $0.caseInsensitiveCompare(original) == .orderedSame }) == true
            ? original : type?.preferredFilenameExtension ?? original
        guard ext.utf8.count <= 32, ext.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) == nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let stem = name.deletingPathExtension
        let safe = !stem.isEmpty && !stem.hasPrefix(".") && stem.utf8.count <= 180
            && stem.rangeOfCharacter(from: .controlCharacters) == nil && !stem.contains(":") && !stem.contains("/")
        return (safe ? stem : "Photo", ext)
    }

    static func export(item: LibraryImageItem, to destination: LibraryOriginalDestination, companions: Bool,
                       access: LibraryOriginalAccess) async throws -> URL {
        try destination.validate()
        let asset = try access.current(item)
        let resources = access.resources(asset)
        let primary = resources.filter { $0.type == .photo }
        guard !primary.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        if companions && asset.mediaSubtypes.contains(.photoLive) && !resources.contains(where: { $0.type == .pairedVideo }) {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let group = primary + (companions ? resources.filter { $0.type == .alternatePhoto || $0.type == .pairedVideo } : [])
        guard group.allSatisfy({ $0.assetLocalIdentifier == item.id }) else { throw CocoaError(.fileReadCorruptFile) }

        // Foundation supplies an app-private, unique replacement directory on the target volume.
        // Only the completed group ever enters the user-selected directory.
        let fm = FileManager.default
        let workspace = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                   appropriateFor: destination.folder, create: true)
        defer { do { try fm.removeItem(at: workspace) } catch { NSLog("Original export cleanup: %@", error.localizedDescription) } }
        let stage = workspace.appendingPathComponent("resources", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for resource in group {
            _ = try access.current(item)
            let (stem, ext) = try filename(resource)
            var number = 1
            while true {
                let name = numbered(stem, number) + (ext.isEmpty ? "" : "." + ext)
                let fd = open(stage.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
                if fd >= 0 {
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? handle.close() }
                    try await ResourceTransfer(access).copy(resource, into: handle)
                    break
                }
                guard errno == EEXIST else { throw posixError() }
                number += 1
            }
        }
        let base = try filename(primary[0]).stem
        var coordinationError: NSError?
        var publication: Result<URL, Error>?
        // Coordinate only the final rename with Finder and file presenters; downloads can take minutes.
        NSFileCoordinator().coordinate(writingItemAt: destination.folder, options: .forMerging, error: &coordinationError) { _ in
            publication = Result {
                for number in 1...10_000 {
                    _ = try access.current(item)
                    try destination.validate()
                    try Task.checkCancellation()
                    let name = numbered(base, number)
                    if renameatx_np(AT_FDCWD, stage.path, destination.handle.fileDescriptor, name, UInt32(RENAME_EXCL)) == 0 {
                        return destination.folder.appendingPathComponent(name, isDirectory: true)
                    }
                    guard errno == EEXIST else { throw posixError() }
                }
                throw CocoaError(.fileWriteFileExists)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let publication else { throw CocoaError(.fileWriteUnknown) }
        return try publication.get()
    }

    private static func numbered(_ name: String, _ number: Int) -> String { number == 1 ? name : "\(name) \(number)" }

    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
