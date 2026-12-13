// From the repository root. The test creates its own temporary fixture directory.
// swiftc -package-name Flipic -Xfrontend -enable-actor-data-race-checks \
//   Sources/PhotoSearchIndexCore/PhotoSearchIndex.swift \
//   Sources/Photoview/{AppInfo,L10n,CaptionBoilerplate,QuietTest,PhotoSearchIndexApp,EpiczPhotoSearch,FileImageSource}.swift \
//   Sources/PhotoKitProtocolCore/SystemPhotoLibraryResourceIdentity.swift \
//   Sources/Photoview/SystemPhotoLibrary{Source,Membership,Details,Deletion,Search,Originals}.swift \
//   scripts/test_system_photo_library_originals.swift -o .build/originals-provider-test && .build/originals-provider-test
import AppKit
@preconcurrency import Photos
import UniformTypeIdentifiers

private final class Asset: PHAsset, @unchecked Sendable {
    var id = "first"
    var version: Date?
    var live = true
    override var mediaSubtypes: PHAssetMediaSubtype { live ? .photoLive : [] }
    override var localIdentifier: String { id }
    override var mediaType: PHAssetMediaType { .image }
    override var modificationDate: Date? { version }
    override var pixelWidth: Int { 40 }
    override var pixelHeight: Int { 20 }
    override var isHidden: Bool { false }
}

private final class Resource: PHAssetResource, @unchecked Sendable {
    let kind: PHAssetResourceType, name: String, format: UTType, bytes: Data, owner: String
    init(_ kind: PHAssetResourceType, _ name: String, _ format: UTType, _ bytes: Data, owner: String) {
        self.kind = kind; self.name = name; self.format = format; self.bytes = bytes; self.owner = owner
    }
    override var assetLocalIdentifier: String { owner }
    override var type: PHAssetResourceType { kind }
    override var originalFilename: String { name }
    @available(macOS 26, *) override var contentType: UTType { format }
    override var uniformTypeIdentifier: String { format.identifier }
    #if compiler(>=6.4)
    @available(macOS 27, *) override var filename: String? { name }
    #endif
}

private final class Photos: LibraryOriginalAccess, @unchecked Sendable {
    let asset = Asset()
    var status: PHAuthorizationStatus = .limited
    var input: [Resource] = []
    var onRead: (@Sendable (Resource) throws -> Void)?
    let started = DispatchSemaphore(value: 0)
    func waitForRequest() -> Bool { started.wait(timeout: .now() + 4) == .success }
    var pending: (@Sendable (Error?) -> Void)?
    var pause = false
    func fetch(_ id: String) -> PHAsset? { id == asset.id ? asset : nil }
    func resources(_ asset: PHAsset) -> [PHAssetResource] { input }
    func request(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                 receive: @escaping @Sendable (Data) -> Void, finish: @escaping @Sendable (Error?) -> Void) -> Int32 {
        let r = resource as! Resource
        precondition(options.isNetworkAccessAllowed && r.owner == asset.id)
        receive(r.bytes.prefix(2))
        if pause {
            pending = finish
            started.signal()
        } else {
            do { try onRead?(r); receive(r.bytes.dropFirst(2)); finish(nil) } catch { finish(error) }
        }
        return 17
    }
    func cancelResource(_ id: Int32) { precondition(id == 17); pending?(CancellationError()) }
}

@main private struct OriginalsTest {
    static func main() async throws {
        let fm = FileManager.default, photos = Photos()
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func item() -> LibraryImageItem { .init(id: photos.asset.id, pixelSize: .init(width: 40, height: 20), modificationDate: nil) }
        func export(_ companions: Bool = true) async throws -> URL {
            try await LibraryOriginals.export(item: item(), to: LibraryOriginalDestination(root), companions: companions, access: photos)
        }
        func names(_ dir: URL) throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: dir.path)) }
        // Optional dedicated JPEG, DNG and MOV fixtures can exercise the same group with full media files.
        let paths = CommandLine.arguments.dropFirst()
        precondition(paths.isEmpty || paths.count == 3)
        let samples = try paths.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let jpg = samples.isEmpty ? Data([0xff, 0xd8, 0xaa, 0xff, 0xd9]) : samples[0]
        let raw = samples.isEmpty ? Data([0x49, 0x49, 42, 0]) : samples[1]
        let mov = samples.isEmpty ? Data("ftypqt  \u{0}".utf8) : samples[2]
        func fixtures(_ jpeg: Data) -> [Resource] {
            func r(_ type: PHAssetResourceType, _ name: String, _ format: UTType, _ data: Data) -> Resource {
                .init(type, name, format, data, owner: photos.asset.id)
            }
            return [r(.fullSizePhoto, "edit.jpg", .jpeg, Data([0])), r(.alternatePhoto, "IMG.dng", UTType("com.adobe.raw-image")!, raw),
                    r(.pairedVideo, "IMG.mov", .quickTimeMovie, mov), r(.photo, "IMG.heic", .jpeg, jpeg),
                    r(.adjustmentData, "changes.plist", .propertyList, Data()), r(.fullSizePairedVideo, "edit.mov", .quickTimeMovie, Data())]
        }
        photos.input = fixtures(jpg)
        let existing = root.appendingPathComponent("IMG")
        try mov.write(to: existing)
        let first = try await export()
        let groupedNames = try names(first)
        precondition(groupedNames == ["IMG.jpeg", "IMG.dng", "IMG.mov"] || groupedNames == ["IMG.jpg", "IMG.dng", "IMG.mov"])
        for (ext, bytes) in [("dng", raw), ("mov", mov), (groupedNames.contains("IMG.jpg") ? "jpg" : "jpeg", jpg)] {
            let payload = try Data(contentsOf: first.appendingPathComponent("IMG." + ext))
            precondition(payload == bytes)
        }
        photos.asset.id = "second"
        let secondBytes = Data([0xff, 0xd8, 2, 3, 4, 0xff, 0xd9])
        photos.input = fixtures(secondBytes)
        let second = try await export(false)
        let single = try fm.contentsOfDirectory(at: second, includingPropertiesForKeys: nil)
        let secondPhoto = try Data(contentsOf: single[0]), preserved = try Data(contentsOf: existing)
        precondition(second != first && single.count == 1 && secondPhoto == secondBytes && preserved == mov)
        let expected = try names(root)
        func expectFailure() async throws {
            do { _ = try await export(); fatalError("unexpected success") } catch {}
            let remaining = try names(root)
            precondition(remaining == expected, "incomplete export: \(remaining)")
        }
        photos.onRead = { _ in
            let entries = try Set(fm.contentsOfDirectory(atPath: root.path))
            precondition(entries == expected, "incomplete resources are visible in the user destination")
            throw CocoaError(.fileReadUnknown)
        }
        try await expectFailure()
        photos.onRead = { r in if r.kind == .pairedVideo { throw CocoaError(.fileReadUnknown) } }
        try await expectFailure()
        photos.onRead = { _ in photos.status = .denied }; try await expectFailure()
        photos.status = .authorized
        photos.onRead = { _ in photos.asset.version = Date() }; try await expectFailure()
        photos.asset.version = nil; photos.onRead = nil
        photos.pause = true
        let task = Task.detached { try await export() }
        let didStart = await Task.detached { photos.waitForRequest() }.value
        precondition(didStart); task.cancel()
        do { _ = try await task.value; fatalError("cancelled export published") } catch {}
        let afterCancel = try names(root)
        precondition(afterCancel == expected)
        photos.pause = false
        photos.input.removeAll { $0.kind == .pairedVideo }; try await expectFailure()
        photos.input = fixtures(jpg)
        photos.input.removeAll { $0.kind == .photo }; try await expectFailure()
        photos.input = fixtures(jpg) + [Resource(.alternatePhoto, "IMG.jpg", .jpeg, secondBytes, owner: photos.asset.id)]
        let duplicate = try await export()
        let duplicates = try fm.contentsOfDirectory(at: duplicate, includingPropertiesForKeys: nil)
        let jpegs = try duplicates.filter { UTType(filenameExtension: $0.pathExtension) == .jpeg }.map { try Data(contentsOf: $0) }
        precondition(jpegs.count == 2 && Set(jpegs) == Set([jpg, secondBytes]) && duplicates.count == 4)
        let package = root.appendingPathComponent("Synthetic.photoslibrary")
        let alias = root.appendingPathComponent("alias")
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: package)
        do { _ = try LibraryOriginalDestination(alias); fatalError("accepted Photos package alias") } catch {}
        let chosen = root.appendingPathComponent("chosen"), moved = root.appendingPathComponent("moved")
        try fm.createDirectory(at: chosen, withIntermediateDirectories: false)
        let pinned = try LibraryOriginalDestination(chosen)
        photos.onRead = { _ in
            try fm.moveItem(at: chosen, to: moved)
            try fm.createSymbolicLink(at: chosen, withDestinationURL: package)
        }
        do {
            _ = try await LibraryOriginals.export(item: item(), to: pinned, companions: false, access: photos)
            fatalError("published to a different directory after selection")
        } catch {}
        let originalFolder = try names(moved), replacementFolder = try names(package)
        precondition(originalFolder.isEmpty && replacementFolder.isEmpty)
        print("ORIGINALSTEST passed: resource identity, original roles, companion selection, exact bytes, format, collisions, partial failure, cancellation, scope and version changes")
    }
}
