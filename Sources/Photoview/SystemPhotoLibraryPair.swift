import AppKit
@preconcurrency import Photos
import UniformTypeIdentifiers

/// Resource lookups are optional for sources without PhotoKit originals (including synthetic viewers).
protocol LibraryPairSource {
    var pairAccess: LibraryOriginalAccess? { get }
}

extension SystemPhotoLibrarySource: LibraryPairSource {
    var pairAccess: LibraryOriginalAccess? { SystemDetailsAccess() }
}

struct LibraryResourcePair: Equatable {
    struct Member: Hashable {
        let role: PHAssetResourceType
        let type: UTType
        var isRAW: Bool { type.conforms(to: .rawImage) }
        var label: String { isRAW ? "RAW" : type.preferredFilenameExtension?.uppercased() ?? type.localizedDescription ?? type.identifier }
    }
    let raw: Member, compressed: Member

    private static func resolve(_ item: LibraryImageItem, access: LibraryOriginalAccess) throws -> (Self, [PHAssetResource]) {
        let resources = access.resources(try access.current(item)).filter { [.photo, .alternatePhoto].contains($0.type) }
        guard resources.count == 2, resources[0].type != resources[1].type,
              resources.allSatisfy({ $0.assetLocalIdentifier == item.id }) else { throw CocoaError(.fileNoSuchFile) }
        let members = resources.compactMap { resource in resource.libraryContentType.map { Member(role: resource.type, type: $0) } }
        guard let raw = members.first(where: \.isRAW),
              let compressed = members.first(where: { !$0.isRAW && $0.type.conforms(to: .image) })
        else { throw CocoaError(.fileNoSuchFile) }
        return (Self(raw: raw, compressed: compressed), resources)
    }

    static func discover(_ item: LibraryImageItem, access: LibraryOriginalAccess) async -> Self? {
        try? resolve(item, access: access).0
    }

    func image(_ member: Member, item: LibraryImageItem, access: LibraryOriginalAccess, network: Bool,
               progress: @escaping @Sendable (Double) -> Void) async throws -> CGImage {
        func resource() throws -> PHAssetResource {
            let (fresh, resources) = try Self.resolve(item, access: access)
            guard fresh == self, let selected = resources.first(where: { $0.type == member.role && $0.libraryContentType == member.type })
            else { throw CocoaError(.fileNoSuchFile) }
            return selected
        }
        let selected = try resource()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let file = directory.appendingPathComponent("original").appendingPathExtension(member.type.preferredFilenameExtension ?? "image")
        try Data().write(to: file, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try await ResourceTransfer(access).copy(selected, into: handle, network: network, progress: progress)
        _ = try resource()
        let image = try EditRaster.read(file, expectedRAW: member.isRAW)
        _ = try resource()
        return image
    }
}

extension SystemPhotoLibraryViewController {
    func photoMenu(for item: LibraryImageItem) -> NSMenu {
        let menu = NSMenu()
        if item.isVideo {
            let play = menu.addItem(withTitle: ShortcutAction.playVideo.title,
                                    action: #selector(toggleVideoPlayback(_:)), keyEquivalent: "")
            play.target = self
            play.representedObject = item
            return menu
        }
        if item.isLivePhoto {
            let play = menu.addItem(withTitle: L10n.t("menu.playLive", "播放实况照片"),
                                    action: #selector(playLivePhoto(_:)), keyEquivalent: "")
            play.target = self
            play.representedObject = item
        }
        for (title, action) in [(L10n.t("menu.switchPair", "切换看 JPG / RAW"), #selector(switchRawJPEGMember(_:))),
                                (L10n.t("photoLibrary.showSaved", "显示已保存的照片"), #selector(showSavedPhoto(_:)))] {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = item
        }
        return menu
    }
}

@MainActor
final class LibraryPairPreview {
    private var lookup: Task<Void, Never>?
    private var transfer: Task<Void, Never>?
    private let access: LibraryOriginalAccess?
    private(set) var pair: LibraryResourcePair?
    private(set) var member: LibraryResourcePair.Member?

    init(source: SystemLibraryProviding) { access = (source as? LibraryPairSource)?.pairAccess }

    func reset() {
        lookup?.cancel()
        lookup = nil
        cancelTransfer()
        pair = nil
        member = nil
    }

    func refresh(_ item: LibraryImageItem, changed: @escaping (_ leftPreview: Bool) -> Void) {
        lookup?.cancel()
        guard !item.isVideo, let access else { return }
        lookup = Task { [weak self] in
            let result = await LibraryResourcePair.discover(item, access: access)
            guard let self, !Task.isCancelled, result != pair else { return }
            let leftPreview = member != nil
            pair = result
            member = nil
            changed(leftPreview)
        }
    }

    func switchMember() {
        guard let pair else { return }
        member = member == pair.raw ? pair.compressed : pair.raw
    }

    func showCurrent() { member = nil }

    func position(_ index: Int, of count: Int) -> String {
        let position = L10n.f("photoLibrary.position", "%d / %d", index + 1, count)
        return member.map { position + " · " + $0.label } ?? position
    }

    func cancelTransfer() {
        transfer?.cancel()
        transfer = nil
    }

    func request(_ item: LibraryImageItem, network: Bool, progress: @escaping @MainActor (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) {
        guard let pair, let member, let access else { return }
        transfer = Task {
            let result: LibraryImageResult
            do {
                let image = try await pair.image(member, item: item, access: access, network: network) { value in
                    Task { @MainActor in progress(value) }
                }
                result = .image(image, final: true)
            } catch let error as NSError {
                let cloud = error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.networkAccessRequired.rawValue
                result = !network && cloud ? .cloud : .failure
            }
            guard !Task.isCancelled else { return }
            transfer = nil
            completion(result)
        }
    }
}
