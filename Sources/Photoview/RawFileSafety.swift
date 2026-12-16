import Foundation
import Darwin

enum RawFileSafety {
    static let jpegExtensions: Set<String> = ["jpg", "jpeg"]
    static let jpegAliases = jpegExtensions.union(["jpe", "jfif"])

    static func stem(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func exactStem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    static func parent(of url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    }

    struct GroupKey: Hashable {
        let directory: URL
        let stem: String

        init(_ url: URL) {
            directory = RawFileSafety.parent(of: url)
            stem = RawFileSafety.stem(url)
        }
    }

    static func isSidecar(_ url: URL) -> Bool { url.pathExtension.lowercased() == "xmp" }

    private static func isRawGroupMember(_ url: URL) -> Bool {
        CleanupUnit.isRaw(url) || jpegAliases.contains(url.pathExtension.lowercased()) || isSidecar(url)
    }

    private static func isRelated(_ url: URL, to members: [URL]) -> Bool {
        isRawGroupMember(url) || (url.pathExtension.lowercased() == "mov" && members.contains {
            jpegExtensions.contains($0.pathExtension.lowercased())
        })
    }

    enum PathStatus {
        case vacant, occupied, unverified
    }

    static func pathStatus(_ url: URL) -> PathStatus {
        var info = stat()
        if lstat(url.path, &info) == 0 { return .occupied }
        return errno == ENOENT ? .vacant : .unverified
    }

    static func pathExists(_ url: URL) -> Bool { pathStatus(url) != .vacant }

    struct FileIdentity: Codable, Equatable {
        private let device: dev_t
        let volumeUUID: String?
        private let inode: ino_t
        private let birthSeconds: Int
        private let birthNanoseconds: Int
        private let changeSeconds: Int
        private let changeNanoseconds: Int

        init?(at url: URL, directory: Bool = false) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else { return nil }
            self.init(info, volumeUUID: Self.volumeID(at: url))
        }

        init(_ info: stat, volumeUUID: String?) {
            device = info.st_dev
            self.volumeUUID = volumeUUID
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
        }

        static func snapshot(_ urls: [URL]) -> [URL: Self] {
            var result: [URL: Self] = [:]
            for url in urls { result[url] = Self(at: url) }
            return result
        }

        static func volumeID(at url: URL) -> String? {
            let fresh = URL(fileURLWithPath: url.path)
            return try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }

        func matchesSnapshot(_ current: Self) -> Bool {
            isSameFile(as: current) && changeSeconds == current.changeSeconds
                && changeNanoseconds == current.changeNanoseconds
        }

        func stillMatches(_ url: URL) -> Bool { Self(at: url).map(matchesSnapshot) == true }

        func isSameFile(as other: Self) -> Bool {
            (volumeUUID.map { $0 == other.volumeUUID } ?? (device == other.device)) && inode == other.inode
                && birthSeconds == other.birthSeconds && birthNanoseconds == other.birthNanoseconds
        }

        func sharesVolume(withDirectory directory: URL) -> Bool? {
            var info = stat()
            guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            if let volumeUUID { return Self.volumeID(at: directory).map { $0 == volumeUUID } }
            return device == info.st_dev
        }
    }

    struct FileMove: Codable {
        let source: URL
        let destination: URL
        let identity: FileIdentity
    }

    struct MoveError: LocalizedError {
        let cause: Error
        let remaining: [FileMove]
        var rolledBack: [URL: FileIdentity] = [:]

        var errorDescription: String? {
            guard !remaining.isEmpty else { return cause.localizedDescription }
            return cause.localizedDescription + "\n" + remaining.map { "\($0.source.path) → \($0.destination.path)" }.joined(separator: "\n")
        }
    }

    static func safetyError(_ message: String) -> NSError {
        NSError(domain: "RawFileSafety", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func moveTogether(_ moves: [FileMove], didMove: (Int) throws -> Void = { _ in }) throws {
        var completed: [FileMove] = []
        do {
            for move in moves {
                guard move.identity.stillMatches(move.source) else { throw safetyError(unverifiedMessage) }
                try renameExclusively(move.source, to: move.destination)
                completed.append(move)
                try didMove(completed.count)
            }
        } catch {
            throw rollback(completed, because: error)
        }
    }

    private static func rollback(_ completed: [FileMove], because error: Error) -> MoveError {
        var rolledBack: [URL: FileIdentity] = [:]
        let remaining = completed.reversed().filter { move in
            guard let current = FileIdentity(at: move.destination), move.identity.isSameFile(as: current),
                  (try? renameExclusively(move.destination, to: move.source)) != nil
            else { return true }
            if let restored = FileIdentity(at: move.source), move.identity.isSameFile(as: restored) {
                rolledBack[move.source] = restored
            }
            return false
        }
        return MoveError(cause: error, remaining: remaining, rolledBack: rolledBack)
    }

    static func restoreTogether(_ moves: [FileMove], originals: [URL],
                                originalVolumeUUIDs: [URL: String]) throws -> String? {
        guard let first = moves.first else { return nil }
        let directory = parent(of: first.destination)
        let sameVolume = moves.compactMap { $0.identity.sharesVolume(withDirectory: directory) }
        guard sameVolume.count == moves.count else { throw safetyError(unverifiedMessage) }
        let direct = sameVolume.allSatisfy { $0 }
        let volumes = Set(moves.map { parent(of: $0.source) } + [directory])
        for path in volumes {
            let properties = try path.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey, .volumeUUIDStringKey,
                                                               .volumeSupportsHardLinksKey])
            guard properties.volumeSupportsPersistentIDs == true, properties.volumeUUIDString != nil,
                  direct || path != directory || properties.volumeSupportsHardLinks == true
            else {
                throw safetyError(CocoaError(.featureUnsupported).localizedDescription + "\n" + path.path)
            }
        }
        return try RawRestoreJournal.restore(moves, originals: originals, originalVolumeUUIDs: originalVolumeUUIDs,
                                             in: directory, direct: direct)
    }

    static func matchingContents(_ source: URL, _ copy: URL) throws -> Bool {
        let original = try FileHandle(forReadingFrom: source)
        defer { try? original.close() }
        let duplicate = try FileHandle(forReadingFrom: copy)
        defer { try? duplicate.close() }
        while true {
            let sourceBytes = try original.read(upToCount: 1 << 20)
            let copyBytes = try duplicate.read(upToCount: 1 << 20)
            if sourceBytes != copyBytes { return false }
            if sourceBytes?.isEmpty ?? true { return true }
        }
    }

    static func renameExclusively(_ source: URL, to destination: URL) throws {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSFilePathErrorKey: source.path])
        }
    }

    static func uniquePair(in files: [URL]) -> (jpeg: URL, raw: URL)? {
        let raws = files.filter(CleanupUnit.isRaw)
        let jpegs = files.filter { jpegAliases.contains($0.pathExtension.lowercased()) }
        guard raws.count == 1, jpegs.count == 1,
              let raw = raws.first, let jpeg = jpegs.first,
              jpegExtensions.contains(jpeg.pathExtension.lowercased()), exactStem(raw) == exactStem(jpeg)
        else { return nil }
        return (jpeg, raw)
    }

    static var linkedMessage: String {
        L10n.t("rawFiles.linked", "已阻止操作。同名的 RAW、照片或旁车文件可能被拆散。")
    }

    static var unverifiedMessage: String {
        L10n.t("rawFiles.unverified", "已阻止操作。无法确认文件或旁车的状态。请刷新文件夹后重试。")
    }

    static var restoreCollisionMessage: String {
        L10n.t("rawFiles.restoreCollision", "无法放回。原位置已有文件。请移走冲突文件后重试。")
    }

    struct Directory {
        let files: [URL]
        private let byStem: [String: [URL]]

        init?(at directory: URL) {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: []
            ) else { return nil }
            files = entries.filter { !$0.hasDirectoryPath }
            byStem = Dictionary(grouping: files, by: RawFileSafety.stem)
        }

        func members(of url: URL) -> [URL] { byStem[RawFileSafety.stem(url)] ?? [] }

        func isStandalonePhoto(_ url: URL) -> Bool {
            let sidecars = members(of: url) + (byStem[url.lastPathComponent.lowercased()] ?? [])
            guard !sidecars.contains(where: { ["dop", "pp3"].contains($0.pathExtension.lowercased()) }) else { return false }
            let photos = members(of: url).filter { member in
                RawFileSafety.isRawGroupMember(member) || Video.isVideo(member) ||
                    ImageLoader.isSupportedExtension(member.lastPathComponent)
            }
            return photos.count == 1 && photos[0].lastPathComponent == url.lastPathComponent
        }

        func availableDestinations(in directory: URL, base: String, names: (String) -> [String]) -> [URL]? {
            for suffix in 1...500 {
                let stem = suffix == 1 ? base : "\(base) \(suffix)"
                let destinations = names(stem).map { directory.appendingPathComponent($0) }
                let statuses = destinations.map(RawFileSafety.pathStatus)
                if statuses.contains(.unverified) { return nil }
                if statuses.allSatisfy({ $0 == .vacant })
                    && !destinations.contains(where: { destinationConflicts(with: $0) }) { return destinations }
            }
            return nil
        }

        func destinationConflicts(with url: URL, ignoring names: Set<String> = []) -> Bool {
            let existing = members(of: url).filter { !names.contains($0.lastPathComponent) }
            let hasRAW = existing.contains(where: CleanupUnit.isRaw)
            let isRelated = RawFileSafety.isRelated(url, to: existing)
            return (existing.contains(where: RawFileSafety.isSidecar) && (!hasRAW || isRelated))
                || (RawFileSafety.isSidecar(url) && !existing.isEmpty)
                || (isRelated && hasRAW)
                || (CleanupUnit.isRaw(url) && existing.contains(where: RawFileSafety.isRawGroupMember))
        }

        func sidecar(for url: URL) -> URL? {
            let siblings = members(of: url)
            guard siblings.contains(where: { $0.lastPathComponent == url.lastPathComponent }),
                  RawFileSafety.FileIdentity(at: url) != nil else { return nil }
            let raw = siblings.filter(CleanupUnit.isRaw)
            let sidecars = siblings.filter(RawFileSafety.isSidecar)
            guard raw.count <= 1, sidecars.count <= 1,
                  raw.isEmpty || raw[0].lastPathComponent == url.lastPathComponent else { return nil }
            if raw.isEmpty {
                let photos = siblings.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
                if photos.count > 1 {
                    guard let side = sidecars.first else { return nil }
                    let owners = photos.filter { RawFileSafety.exactStem($0) == RawFileSafety.exactStem(side) }
                    guard owners.count == 1, owners[0].lastPathComponent == url.lastPathComponent else { return nil }
                }
            }
            if let side = sidecars.first {
                guard (try? side.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                    $0.isRegularFile == true && $0.isSymbolicLink != true
                }) == true else { return nil }
                if RawFileSafety.exactStem(url) != RawFileSafety.exactStem(side),
                   siblings.contains(where: {
                       $0.pathExtension.lowercased() != "xmp" && RawFileSafety.exactStem($0) == RawFileSafety.exactStem(side)
                   }) { return nil }
                return side
            }
            return Rating.sidecarURL(for: url)
        }
    }

    /// Only a reviewed, restorable unit can replace the usual single-file linked-file veto.
    /// Re-list before each move, subtracting just the files verified at their Trash destinations.
    static func cleanupGroupBlock(_ unit: [URL], known: [URL], expected: [URL: FileIdentity],
                                  moved: [URL: URL], identities: [URL: FileIdentity]) -> String? {
        guard let first = unit.first, isRestorableGroup(unit),
              Set(unit.map(GroupKey.init)).count == 1 else { return linkedMessage }
        let names = Set(unit.map(\.lastPathComponent))
        guard names.count == unit.count, known.allSatisfy({ names.contains($0.lastPathComponent) }) else {
            return linkedMessage
        }
        guard let inventory = Directory(at: parent(of: first)) else { return unverifiedMessage }
        let remaining = unit.filter { moved[$0] == nil }
        let siblings = inventory.members(of: first)
        guard siblings.count == remaining.count,
              Set(siblings.map(\.lastPathComponent)) == Set(remaining.map(\.lastPathComponent)) else {
            return linkedMessage
        }
        if remaining.count == unit.count, let sidecar = unit.first(where: isSidecar) {
            guard let owner = unit.first(where: CleanupUnit.isRaw) ?? unit.first(where: {
                ImageLoader.isSupportedExtension($0.lastPathComponent)
            }), inventory.sidecar(for: owner)?.lastPathComponent == sidecar.lastPathComponent else {
                return linkedMessage
            }
        }
        var seen: [FileIdentity] = []
        for file in unit {
            guard let original = expected[file], !seen.contains(where: { original.isSameFile(as: $0) }) else {
                return unverifiedMessage
            }
            seen.append(original)
            if let destination = moved[file] {
                guard pathStatus(file) == .vacant, identities[file]?.stillMatches(destination) == true,
                      original.volumeUUID == FileIdentity.volumeID(at: parent(of: file)) else {
                    return unverifiedMessage
                }
            } else if FileIdentity(at: file) != original { return unverifiedMessage }
        }
        return nil
    }

    static func destructiveBlock(for urls: [URL], known: [URL] = [], leaveSidecars: Bool = false,
                                 standaloneOnly: Bool = false) -> String? {
        let groups = Dictionary(grouping: Set(urls), by: parent)
        let knownGroups = Dictionary(grouping: Set(known + urls), by: GroupKey.init)
        for (directory, requested) in groups {
            guard let inventory = Directory(at: directory) else { return unverifiedMessage }
            let names = Set(inventory.files.map(\.lastPathComponent))
            for file in requested {
                guard names.contains(file.lastPathComponent), FileIdentity(at: file) != nil else { return unverifiedMessage }
                if standaloneOnly && !inventory.isStandalonePhoto(file) { return linkedMessage }
                let members = inventory.members(of: file) + (knownGroups[GroupKey(file)] ?? [])
                let hasRAW = members.contains(where: CleanupUnit.isRaw)
                let isRelated = isRelated(file, to: members)
                if leaveSidecars, members.contains(where: isSidecar),
                   members.contains(where: { $0.lastPathComponent != file.lastPathComponent }),
                   !hasRAW || isRelated { return linkedMessage }
                guard hasRAW, isRelated else { continue }
                let group = Set(members.filter(isRawGroupMember).map(\.lastPathComponent))
                if group.count > 1 { return linkedMessage }
            }
        }
        return nil
    }

    static func validRename(from source: URL, to destination: URL, known: [URL] = []) -> String? {
        if let reason = destructiveBlock(for: [source], known: known) { return reason }
        guard let inventory = Directory(at: parent(of: destination)) else { return unverifiedMessage }
        var ignored = Set<String>()
        guard let sourceInventory = GroupKey(source).directory == GroupKey(destination).directory ? inventory
                : Directory(at: parent(of: source)) else { return unverifiedMessage }
        let sidecar = sourceInventory.sidecar(for: source)
        if GroupKey(source) == GroupKey(destination) {
            ignored.insert(source.lastPathComponent)
            if let sidecar { ignored.insert(sidecar.lastPathComponent) }
        } else {
            let members = sourceInventory.members(of: source)
            if members.contains(where: isSidecar), !members.contains(where: CleanupUnit.isRaw), sidecar == nil {
                return linkedMessage
            }
            if let sidecar, pathExists(sidecar) {
                let target = destination.deletingPathExtension().appendingPathExtension(sidecar.pathExtension)
                if pathExists(target) || inventory.destinationConflicts(with: target) { return linkedMessage }
            }
        }
        return inventory.destinationConflicts(with: destination, ignoring: ignored) ? linkedMessage : nil
    }

    static func restoreBlock(for originals: [URL]) -> String? {
        let statuses = originals.map(pathStatus)
        if statuses.contains(.occupied) { return restoreCollisionMessage }
        if statuses.contains(.unverified) { return unverifiedMessage }
        guard let first = originals.first, let inventory = Directory(at: parent(of: first)) else { return unverifiedMessage }
        if !isRestorableGroup(originals) { return linkedMessage }
        if inventory.changesPairing(adding: originals) { return linkedMessage }
        for original in originals {
            if inventory.members(of: original).contains(where: {
                $0.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
                    == original.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
            }) { return restoreCollisionMessage }
            if inventory.destinationConflicts(with: original) { return linkedMessage }
        }
        return nil
    }

    static func isRestorableGroup(_ files: [URL]) -> Bool {
        guard files.count > 1 else {
            return files.first.map { !isSidecar($0) && VideoCompanions.possibleOwners(of: $0).isEmpty } ?? false
        }
        let videoExtras = files.filter { !VideoCompanions.possibleOwners(of: $0).isEmpty }
        if !videoExtras.isEmpty {
            let videos = files.filter(Video.isVideo)
            guard videos.count == 1, let video = videos.first,
                  Set(VideoCompanions.match(video: video.lastPathComponent, among: files.map(\.lastPathComponent)))
                    == Set(videoExtras.map(\.lastPathComponent)) else { return false }
            return isRestorableGroup(files.filter { !videoExtras.contains($0) })
        }
        guard Set(files.map { $0.pathExtension.lowercased() }).count == files.count else { return false }
        if Set(files.map(exactStem)).count != 1 {
            // Only Live Photo lookup accepts a case alias. RAW and XMP retain their exact spelling rules.
            guard let movie = files.first(where: isLiveMovie), Set(files.map(stem)).count == 1,
                  Set(files.filter { $0 != movie }.map(exactStem)).count == 1,
                  (try? parent(of: movie).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                    .volumeSupportsCaseSensitiveNames == false else { return false }
        }
        let photos = files.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
        let movies = files.filter { $0.pathExtension.lowercased() == "mov" }
        let sidecars = files.filter(isSidecar)
        guard files.count == photos.count + movies.count + sidecars.count,
              sidecars.count <= 1, movies.count <= 1,
              movies.isEmpty || photos.filter(isLiveStill).count == 1
        else { return false }
        if photos.contains(where: CleanupUnit.isRaw), photos.count > 1 {
            return uniquePair(in: photos) != nil && photos.count == 2
        }
        return photos.count == 1 && (sidecars.count == 1 || movies.count == 1)
    }

    fileprivate static func isLiveMovie(_ url: URL) -> Bool { url.pathExtension.lowercased() == "mov" }
    fileprivate static func isLiveStill(_ url: URL) -> Bool {
        ["heic", "heif", "jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }

    // Construct disjoint sets before selecting a row. An ambiguous owner joins the set so
    // validation rejects the whole operation, even when just one member was selected.
    static func groupMembers(in urls: [URL]) -> [URL: [URL]] {
        var edges: [URL: [URL]] = [:]
        func join(_ members: [URL]) {
            guard let head = members.first else { return }
            for other in members.dropFirst() {
                edges[head, default: []].append(other)
                edges[other, default: []].append(head)
            }
        }
        for files in Dictionary(grouping: urls, by: parent).values {
            let stems = Dictionary(grouping: files, by: stem)
            for siblings in stems.values where siblings.count > 1 {
                if siblings.contains(where: CleanupUnit.isRaw) {
                    join(siblings.filter(isRawGroupMember))
                } else if siblings.contains(where: isSidecar) {
                    join(siblings.filter { isSidecar($0) || ImageLoader.isSupportedExtension($0.lastPathComponent) })
                }
                let stills = siblings.filter(isLiveStill)
                for movie in siblings where isLiveMovie(movie) && !stills.isEmpty {
                    let exact = stills.filter { exactStem($0) == exactStem(movie) }
                    let sensitive = (try? parent(of: movie).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames
                    join([movie] + (sensitive == true ? exact : stills))
                }
            }
            for file in files {
                let owners = VideoCompanions.possibleOwners(of: file)
                if !owners.isEmpty { join([file] + owners.flatMap { stems[$0] ?? [] }.filter(Video.isVideo)) }
            }
        }
        var result: [URL: [URL]] = [:]
        for seed in urls where result[seed] == nil {
            var group = [seed], seen: Set<URL> = [seed], cursor = 0
            while cursor < group.count {
                for peer in edges[group[cursor]] ?? [] where seen.insert(peer).inserted { group.append(peer) }
                cursor += 1
            }
            for file in group { result[file] = group }
        }
        return result
    }
}

extension RawFileSafety.Directory {
    /// Neither direction may acquire an unrelated still, video, or camera companion.
    func changesPairing(adding files: [URL], removing sources: Set<URL> = []) -> Bool {
        // The inventory was enumerated through the resolved parent. Compare directory entries
        // by their literal names so aliases of that parent do not introduce a second owner.
        let removed = Set(sources.map(\.lastPathComponent))
        for file in files {
            let existing = members(of: file).filter { !removed.contains($0.lastPathComponent) }
            for other in existing where (RawFileSafety.isLiveMovie(file) && RawFileSafety.isLiveStill(other)) ||
                                        (RawFileSafety.isLiveStill(file) && RawFileSafety.isLiveMovie(other)) {
                if RawFileSafety.exactStem(file) == RawFileSafety.exactStem(other) ||
                    (try? RawFileSafety.parent(of: file).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                        .volumeSupportsCaseSensitiveNames != true { return true }
            }
            if Video.isVideo(file), self.files.contains(where: {
                !removed.contains($0.lastPathComponent) && VideoCompanions.possibleOwners(of: $0).contains(RawFileSafety.stem(file))
            }) { return true }
            let owners = VideoCompanions.possibleOwners(of: file)
            if !owners.isEmpty, self.files.contains(where: {
                !removed.contains($0.lastPathComponent) && Video.isVideo($0) && owners.contains(RawFileSafety.stem($0))
            }) { return true }
        }
        return false
    }
}
