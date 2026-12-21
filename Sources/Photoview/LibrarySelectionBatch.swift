import AppKit
import LibrarySelectionBatchCore

/// Capture the ordered positions and their immutable album snapshot without fetching thumbnails or files.
struct LibraryBatchScope {
    weak var viewer: SystemPhotoLibraryViewController?
    let assets: LibraryAssets
    let members: [Int: String]
    let generation: Int
    let albumID: String?
    let target: LibraryMenuTarget?
    let title: String

    var items: [LibraryImageItem]? {
        var items = [LibraryImageItem]()
        for position in members.keys.sorted() {
            let item = assets.item(at: position)
            guard members[position] == item.id else { return nil }
            items.append(item)
        }
        return items
    }
}

/// The picker delegate retains this directory until the chosen service finishes reading it.
final class LibraryBatchShareFiles: Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func collect(_ file: URL) throws -> URL {
        let stem = file.deletingPathExtension().lastPathComponent
        for number in 1..<10_000 {
            let name = number == 1 ? stem : "\(stem) \(number)"
            let url = directory.appendingPathComponent(name).appendingPathExtension(file.pathExtension)
            do { try FileManager.default.moveItem(at: file, to: url); return url }
            catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

@MainActor
final class LibrarySelectionBatch {
    enum Operation {
        case names
        case share(LibraryBatchShareFiles)
        case export(BatchConvert.Settings, BatchConvert.OutputDirectory)
    }

    struct Result {
        var completed = 0
        var failed = 0
        var overLimit = 0
        var directoryChanged = false
        var names: [(LibraryImageItem, String)] = []
        var files: [(LibraryImageItem, URL)] = []
    }

    let flag = AtomicFlag()
    private lazy var requests = LibraryBatchRequests(isCancelled: { [flag] in flag.isSet })
    private(set) var copyingNames = false
    private(set) var validatingHandoff = false
    weak var sheet: NSWindow?

    func stop() {
        flag.set()
        requests.cancelPending()
        if let sheet { sheet.sheetParent?.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
    }

    func validate(_ item: LibraryImageItem, source: SystemLibraryProviding) async -> Bool {
        do {
            return try await requests.request { reply in
                let work = source.validateGalleryItem(item) { reply(.success($0)) }
                return { work?.cancel() }
            }
        } catch { return false }
    }

    func run(_ operation: Operation, items: [LibraryImageItem], albumID: String? = nil,
             provider: LibraryDetailsProviding, progress: (Int) -> Void) async -> Result {
        defer {
            copyingNames = false
            validatingHandoff = false
        }
        if case .names = operation { copyingNames = true }
        var result = Result()
        for (index, item) in items.enumerated() {
            guard !flag.isSet else { break }
            progress(index + 1)
            do {
                if case .names = operation {
                    let name: String = try await requests.request { reply in
                        provider.filename(item: item) { name in
                            if let name, !name.isEmpty { reply(.success(name)) }
                            else { reply(.failure(CocoaError(.fileReadUnknown))) }
                        }
                    }
                    result.names.append((item, name))
                } else {
                    let file = try await requests.request({ provider.prepareCurrentFile(item: item, completion: $0) },
                                                          discard: LibraryBatchHandoff.discardStagedFile)
                    defer { LibraryBatchHandoff.discardStagedFile(file) }
                    guard !flag.isSet else { break }
                    switch operation {
                    case .export(let settings, let destination):
                        let offset = result.completed
                        let summary = await Task.detached(priority: .userInitiated) { [flag] in
                            BatchConvert.run([file], settings: settings, destination: destination, indexOffset: offset,
                                             validateSource: {
                                                 guard !ViewerWindowController.isPhotosPackage(settings.outDir) else { throw CocoaError(.fileWriteNoPermission) }
                                                 try provider.validateCurrent(item, albumID: albumID)
                                             }, isCancelled: { flag.isSet })
                        }.value
                        if summary.outputDirectoryChanged {
                            result.directoryChanged = true
                            result.completed += summary.converted
                            result.failed += items.count - index - summary.converted
                            return result
                        }
                        guard summary.outputs.count == 1 else { throw CocoaError(.fileWriteUnknown) }
                        result.overLimit += summary.overLimit.count
                    case .share(let files):
                        let collected = try await Task.detached(priority: .userInitiated) {
                            try provider.validateCurrent(item, albumID: albumID)
                            return try files.collect(file)
                        }.value
                        result.files.append((item, collected))
                    case .names: break
                    }
                }
                result.completed += 1
            } catch {
                if flag.isSet { break }
                result.failed += 1
            }
        }
        if case .export(let settings, let destination) = operation {
            result.directoryChanged = !destination.stillResolves(to: settings.outDir)
            return result
        }
        // Revalidate earlier results after the last asynchronous read, just before handoff.
        guard !flag.isSet, !result.files.isEmpty || !result.names.isEmpty else { return result }
        validatingHandoff = true
        let files = result.files, names = result.names
        let valid = await Task.detached(priority: .userInitiated) { [flag] in
            LibraryBatchHandoff.revalidate(files: files, names: names, isCancelled: { flag.isSet }) { item in
                try provider.validateCurrent(item, albumID: albumID)
            }
        }.value
        result.failed += valid.removed
        result.completed -= valid.removed
        (result.files, result.names) = (valid.files, valid.names)
        return result
    }
}
