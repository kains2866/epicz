import Foundation
#if canImport(CleanupCore)
import CleanupCore
#endif

struct CleanupFolderResources {
    /// Build once per scan. Include the live directory so a newly created XMP
    /// cannot disappear from the group while FolderModel is awaiting refresh.
    struct Inventory {
        private let directories: [URL: Listing]
        private let known: [URL: [String: [URL]]]

        private struct Listing {
            let directory: RawFileSafety.Directory
            let modified: Date

            init?(_ folder: URL) {
                guard let date = Inventory.modified(folder), let directory = RawFileSafety.Directory(at: folder),
                      Inventory.modified(folder) == date else { return nil }
                self.directory = directory
                modified = date
            }
        }

        fileprivate static func modified(_ folder: URL) -> Date? {
            try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }

        init(knownPhotoFiles: [URL]) {
            let folders = Dictionary(grouping: knownPhotoFiles, by: RawFileSafety.parent)
            known = folders.mapValues { Dictionary(grouping: $0, by: RawFileSafety.stem) }
            var directories: [URL: Listing] = [:]
            for folder in folders.keys { directories[folder] = Listing(folder) }
            self.directories = directories
        }

        fileprivate func files(for unit: CleanupUnit) -> (urls: [URL], modified: Date)? {
            let primary = unit.primary, parent = primary.deletingLastPathComponent()
            let directoryKey = RawFileSafety.parent(of: primary)
            guard !Video.isVideo(primary), let listing = directories[directoryKey] else { return nil }
            let directory = listing.directory
            let siblings = directory.members(of: primary)
            let listed = known[directoryKey]?[RawFileSafety.stem(primary)] ?? []
            let names = Set(siblings.map(\.lastPathComponent))
            // Directory enumeration can resolve an alias such as /var to /private/var.
            // Preserve the caller's URL spelling in the trash snapshot.
            let members = Set(unit.allURLs.map(\.lastPathComponent))
            guard listed.allSatisfy({ names.contains($0.lastPathComponent) }) else { return nil }

            let raws = siblings.filter(CleanupUnit.isRaw)
            let xmps = siblings.filter(RawFileSafety.isSidecar)
            guard raws.count <= 1, xmps.count <= 1 else { return nil }
            if let raw = raws.first, CleanupUnit.isRaw(primary) || RawFileSafety.jpegAliases.contains(primary.pathExtension.lowercased()) {
                if let pair = RawFileSafety.uniquePair(in: siblings) {
                    guard members.contains(pair.jpeg.lastPathComponent), members.contains(pair.raw.lastPathComponent) else { return nil }
                } else if primary.lastPathComponent != raw.lastPathComponent || siblings.contains(where: { RawFileSafety.jpegAliases.contains($0.pathExtension.lowercased()) }) {
                    return nil
                }
            }

            var files = ViewerViewController.trashFiles(for: unit.allURLs)
            if let xmp = xmps.first {
                let owner = raws.first ?? primary
                guard members.contains(owner.lastPathComponent), directory.sidecar(for: owner) == xmp else { return nil }
                if !files.contains(where: RawFileSafety.isSidecar) { files.append(parent.appendingPathComponent(xmp.lastPathComponent)) }
            }
            guard files.filter(RawFileSafety.isSidecar).map(\.lastPathComponent) == xmps.map(\.lastPathComponent),
                  files.allSatisfy({ RawFileSafety.parent(of: $0) == directoryKey }) else { return nil }
            return (files, listing.modified)
        }
    }

    let id: String
    let version: String
    let urls: [URL]
    let bytes: Int64
    let hardLink: Bool
    let candidate: String
    let identities: [URL: RawFileSafety.FileIdentity]
    private let resources: [CleanupResourceIdentity]
    let companionResources: [CleanupResource]
    var companionIDs: [String] { companionResources.map(\.id) }
    private let unit: CleanupUnit
    private let directoryModified: Date

    init?(unit: CleanupUnit, knownPhotoFiles: [URL]) {
        self.init(unit: unit, inventory: Inventory(knownPhotoFiles: knownPhotoFiles))
    }

    init?(unit: CleanupUnit, inventory: Inventory) {
        guard let (files, modified) = inventory.files(for: unit) else { return nil }
        let identities = RawFileSafety.FileIdentity.snapshot(files)
        guard identities.count == files.count else { return nil }
        var resources: [CleanupResourceIdentity] = []
        for url in files {
            let ext = url.pathExtension.lowercased()
            let role: String
            if CleanupUnit.isRaw(url) { role = "raw" }
            else if url == unit.primary { role = "still" }
            else if ext == "mov" { role = "movie" }
            else if ext == "xmp" { role = "xmp" }
            else { role = "linked" }
            let format = RawFileSafety.jpegAliases.contains(ext) ? "jpeg" : ext
            guard let resource = CleanupResourceIdentity(url: url, role: role, format: format),
                  identities[url]?.stillMatches(url) == true else { return nil }
            resources.append(resource)
        }
        guard let primary = resources.first else { return nil }
        id = primary.id
        version = CleanupResourceIdentity.groupKey(resources.map(\.version))
        candidate = CleanupResourceIdentity.groupKey(resources.map(\.candidate))
        urls = files
        bytes = resources.reduce(0) { $0 + $1.bytes }
        hardLink = resources.contains(where: \.hardLink)
        self.identities = identities
        self.resources = resources
        let sidecars = resources.filter { RawFileSafety.isSidecar($0.url) }
        companionResources = resources.dropFirst().map { resource in
            let standaloneVersion = CleanupUnit.isRaw(resource.url)
                ? CleanupResourceIdentity.groupKey([resource.version] + sidecars.map(\.version)) : nil
            return CleanupResource(id: "files:" + resource.id, bytes: 0, standaloneVersion: standaloneVersion)
        }
        self.unit = unit
        directoryModified = modified
    }

    func digest() -> String? {
        guard let digest = CleanupResourceIdentity.digest(resources) else { return nil }
        // New sidecars do not change the primary's stat. Re-list only if directory
        // membership changed since enumeration, including during the byte read.
        if Inventory.modified(unit.primary.deletingLastPathComponent()) != directoryModified {
            guard Inventory(knownPhotoFiles: urls).files(for: unit)?.urls == urls else { return nil }
        }
        return digest
    }
}
