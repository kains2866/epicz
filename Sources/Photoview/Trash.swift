import AppKit
import Darwin

/// 删除照片统一走这里。
///
/// 默认和访达一致：文件进它**所在卷**的废纸篓。外置盘（U 盘、移动硬盘）有自己的废纸篓，
/// 在 `<卷>/.Trashes/<uid>`，不在本机 `~/.Trash` 里，盘拔掉以后就看不到了——用户很容易以为没删成功。
///
/// 打开「删除外置盘上的照片时，复制到本机废纸篓」以后，外置盘上的文件先复制进 `~/.Trash` 再删原文件：
/// 这样所有删除都集中在本机废纸篓，缺点是要多复制一份（跨卷没有真正的移动），大文件会慢、会临时占本机空间。
/// 复制失败（空间不够、盘只读、盘中途拔掉）时自动退回该盘自己的废纸篓，保证文件一定有个去处。
enum Trash {
    static let writes = DispatchGroup()
    static var busy: Bool { writes.wait(timeout: .now()) == .timedOut }
    /// 一次删除的结果
    struct Outcome {
        /// 原位置 → 废纸篓里的位置；只有这里面的文件才真的挪走了（可以 ⌘Z 放回）
        var moved: [URL: URL] = [:]
        var trashedIdentities: [URL: RawFileSafety.FileIdentity] = [:]
        var originalVolumeUUIDs: [URL: String] = [:]
        /// 没能挪走的，文件还在原处
        var failed: [URL] = []
        var blockedReason: String?
        /// 参与删除的外置盘名字（从卷名取，比如「LaCie」）；没有外置盘时 nil
        var volumeName: String?
        /// 这次是不是复制进了本机废纸篓（而不是盘上自己的废纸篓）
        var usedLocalTrash = false
    }

    // MARK: - 设置

    /// 设置项：外置盘上的照片删除时复制到本机废纸篓。默认关，和访达行为一致
    static var copyExternalToLocal: Bool {
        get { UserDefaults.standard.bool(forKey: "trashExternalToLocal") }
        set { UserDefaults.standard.set(newValue, forKey: "trashExternalToLocal") }
    }

    /// 这次删除会走「复制到本机废纸篓」吗（调用方据此先给个「正在复制…」提示）
    static func usesLocalCopy(_ urls: [URL]) -> Bool {
        copyExternalToLocal && urls.contains { externalVolume(of: $0) != nil }
    }

    // MARK: - 位置

    static var localTrashFolder: URL {
        FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
    }

    /// 文件所在的卷；启动盘返回 nil，外置盘返回比如 `/Volumes/LaCie`
    static func externalVolume(of url: URL) -> URL? {
        guard let vol = try? url.resourceValues(forKeys: [.volumeURLKey]).volume,
              vol.path != "/" else { return nil }
        return vol
    }

    /// 卷的名字（`/Volumes/LaCie` → `LaCie`）
    static func volumeName(of url: URL) -> String? {
        externalVolume(of: url)?.lastPathComponent
    }

    /// 外置盘自己的废纸篓位置：`<卷>/.Trashes/<uid>`（只是用来「在 Finder 中显示」，取不到就算了）
    static func volumeTrashFolder(of volume: URL) -> URL {
        volume.appendingPathComponent(".Trashes").appendingPathComponent(String(getuid()))
    }

    static func volumeTrashFolder(forFile url: URL) -> URL? {
        externalVolume(of: url).map(volumeTrashFolder(of:))
    }

    /// 真能打开的位置：用户废纸篓 → 整块盘的 .Trashes → 盘根目录（目录不存在时逐级退，别点了没反应）
    static func existingVolumeTrashFolder(of volume: URL) -> URL {
        let fm = FileManager.default
        let byUser = volumeTrashFolder(of: volume)
        if fm.fileExists(atPath: byUser.path) { return byUser }
        let all = volume.appendingPathComponent(".Trashes")
        if fm.fileExists(atPath: all.path) { return all }
        return volume
    }

    /// 现在挂着的本地外置卷（网络盘不算：它们多半没有废纸篓）
    static var mountedExternalVolumes: [URL] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsBrowsableKey]
        let all = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                        options: [.skipHiddenVolumes]) ?? []
        return all.filter { vol in
            guard vol.path != "/" else { return false }
            let values = try? vol.resourceValues(forKeys: Set(keys))
            return values?.volumeIsLocal ?? false
        }
    }

    // MARK: - 删除

    /// 把文件移到废纸篓；completion 一定回到主线程。
    /// 先按卷分组：要复制到本机的走复制，其余用系统的 trashItem（进所在卷的废纸篓）。
    static func trash(_ urls: [URL], known: [URL] = [], expected: [URL: RawFileSafety.FileIdentity]? = nil,
                      units: [[URL]] = [], standaloneOnly: Bool = false, reviewedCleanup: Bool = false,
                      copyExternal: Bool = copyExternalToLocal, completion: @escaping (Outcome) -> Void) {
        var seen = Set<URL>()
        let files = urls.filter { seen.insert($0).inserted }
        guard !files.isEmpty else {
            completion(Outcome())
            return
        }
        guard !busy, !reviewedCleanup || (!standaloneOnly && expected != nil && units.flatMap({ $0 }) == files) else {
            var rejected = Outcome()
            rejected.failed = files
            rejected.blockedReason = RawFileSafety.unverifiedMessage
            completion(rejected)
            return
        }
        writes.enter()
        var out = Outcome()
        #if DEBUG
        let testRoot = TrashSelfTest.directory ?? RawPairSelfTest.requestedFixtures
        #else
        let testRoot = RawPairSelfTest.requestedFixtures
        #endif

        // 以实际落点为准：复制成功进了 ~/.Trash 的才算「本机废纸篓」，
        // 复制不成退回盘上废纸篓的那些不能被说成本机废纸篓
        let localRoot = localTrashFolder.standardizedFileURL.path
        DispatchQueue.global(qos: .userInitiated).async {
            out.volumeName = files.lazy.compactMap(volumeName(of:)).first
            let copyLocally = !standaloneOnly && copyExternal && out.volumeName != nil
            let knownGroups = Dictionary(grouping: known + files, by: RawFileSafety.GroupKey.init)
            var blocked = Set<URL>()
            var reviewed: [URL: [URL]] = [:]
            // Standalone items have no multi-file unit to preflight. Verify the live directory at each move.
            for unit in units where !standaloneOnly {
                if reviewedCleanup, unit.count > 1 || unit.contains(where: { CleanupUnit.isRaw($0) || RawFileSafety.isSidecar($0) }) {
                    for file in unit { reviewed[file] = unit }
                    continue
                }
                if let expected, unit.contains(where: { expected[$0]?.stillMatches($0) != true }) {
                    blocked.formUnion(unit)
                    out.blockedReason = RawFileSafety.unverifiedMessage
                    continue
                }
                for file in unit {
                    if let reason = RawFileSafety.destructiveBlock(
                        for: [file], known: knownGroups[RawFileSafety.GroupKey(file)] ?? [], leaveSidecars: true
                    ) {
                        blocked.formUnion(unit)
                        out.blockedReason = reason
                        break
                    }
                }
            }
            var moved: [URL: URL] = [:]
            var identities: [URL: RawFileSafety.FileIdentity] = [:]
            var originalVolumeUUIDs: [URL: String] = [:]
            var failed: [URL] = []
            var localCount = 0
            var ledgerFailed = false
            for url in files {
                if ledgerFailed { failed.append(url); continue }
                if blocked.contains(url) {
                    failed.append(url)
                    continue
                }
                let siblings = knownGroups[RawFileSafety.GroupKey(url)] ?? []
                let reason: String?
                if let unit = reviewed[url], let expected {
                    reason = RawFileSafety.cleanupGroupBlock(unit, known: siblings, expected: expected,
                                                           moved: moved, identities: identities)
                } else {
                    reason = RawFileSafety.destructiveBlock(for: [url], known: siblings, leaveSidecars: true,
                                                           standaloneOnly: standaloneOnly)
                }
                if let reason {
                    if let unit = reviewed[url] { blocked.formUnion(unit) }
                    failed.append(url)
                    out.blockedReason = reason
                    continue
                }
                guard let identity = RawFileSafety.FileIdentity(at: url),
                      expected.map({ $0[url] == identity }) ?? true else {
                    if let unit = reviewed[url] { blocked.formUnion(unit) }
                    failed.append(url)
                    out.blockedReason = RawFileSafety.unverifiedMessage
                    continue
                }
                let dest: URL?
                if let fixtures = testRoot {
                    dest = RawPairSelfTest.trashFixture(url, within: fixtures)
                } else if copyLocally, externalVolume(of: url) != nil {
                    // 复制到本机废纸篓；失败就退回这块盘自己的废纸篓，别让文件没地方去
                    dest = copyIntoLocalTrash(url, identity: identity)
                        ?? (identity.stillMatches(url) ? moveToVolumeTrash(url) : nil)
                } else {
                    dest = moveToVolumeTrash(url)
                }
                if let dest {
                    moved[url] = dest
                    identities[url] = RawFileSafety.FileIdentity(at: dest)
                    originalVolumeUUIDs[url] = identity.volumeUUID
                    if standaloneOnly {
                        do {
                            try TrashLedger.persist(.init(moved: moved, photo: nil, trashedIdentities: identities,
                                                          originalVolumeUUIDs: originalVolumeUUIDs))
                        } catch {
                            ledgerFailed = true
                            out.blockedReason = error.localizedDescription
                        }
                    }
                    if dest.standardizedFileURL.path.hasPrefix(localRoot + "/") { localCount += 1 }
                } else {
                    if let unit = reviewed[url] { blocked.formUnion(unit) }
                    failed.append(url)
                    if let expected, expected[url]?.stillMatches(url) != true {
                        out.blockedReason = RawFileSafety.unverifiedMessage
                    }
                }
            }
            // A native move may fail halfway through a reviewed group. Rejoin it only if the
            // untouched members and Trash receipts still match. Never overwrite a new arrival.
            if reviewedCleanup, let expected, !blocked.isEmpty {
                for unit in units {
                    guard let first = unit.first, reviewed[first] != nil, blocked.contains(first), moved[first] != nil,
                          RawFileSafety.cleanupGroupBlock(unit, known: knownGroups[RawFileSafety.GroupKey(first)] ?? [],
                                                         expected: expected, moved: moved, identities: identities) == nil
                    else { continue }
                    let originals = unit.filter { moved[$0] != nil }
                    let moves = originals.compactMap { original -> RawFileSafety.FileMove? in
                        guard let source = moved[original], let identity = identities[original] else { return nil }
                        return .init(source: source, destination: original, identity: identity)
                    }
                    guard moves.count == originals.count else { continue }
                    do {
                        let volumes = originals.reduce(into: [URL: String]()) { $0[$1] = originalVolumeUUIDs[$1] }
                        if let warning = try RawFileSafety.restoreTogether(moves, originals: originals, originalVolumeUUIDs: volumes) {
                            out.blockedReason = warning
                            continue
                        }
                        for move in moves {
                            if move.source.standardizedFileURL.path.hasPrefix(localRoot + "/") { localCount -= 1 }
                            moved[move.destination] = nil
                            identities[move.destination] = nil
                            originalVolumeUUIDs[move.destination] = nil
                            failed.append(move.destination)
                        }
                    } catch {
                        if let failure = error as? RawFileSafety.MoveError {
                            for move in moves {
                                if let stamp = failure.rolledBack[move.source] { identities[move.destination] = stamp }
                            }
                        }
                        out.blockedReason = error.localizedDescription
                    }
                }
            }
            DispatchQueue.main.async {
                out.moved = moved
                out.trashedIdentities = identities
                out.originalVolumeUUIDs = originalVolumeUUIDs
                out.failed = failed
                out.usedLocalTrash = localCount > 0
                writes.leave()
                completion(out)
            }
        }
    }

    static let didRestore = Notification.Name("epicz.trash.didRestore")

    struct Recovery {
        let id = UUID()
        var destinations: [URL: RawFileSafety.FileIdentity] = [:]

        func affects(_ directory: RawFileSafety.FileIdentity?) -> Bool {
            guard let directory else { return false }
            return destinations.values.contains { $0.isSameFile(as: directory) }
        }

        @MainActor func publish() {
            guard !destinations.isEmpty else { return }
            NotificationCenter.default.post(name: Trash.didRestore, object: self)
        }
    }

    struct RestoreOutcome {
        var recovery = Recovery()
        var restored: Set<URL> = []
        var blockedReason: String?
        var identities: [URL: RawFileSafety.FileIdentity]?
        // A legacy record has no complete identity table. Only members actually
        // rolled back acquire a persistent receipt, independently of scan snapshots.
        var rollbackIdentities: [URL: RawFileSafety.FileIdentity] = [:]
    }

    static func restore(_ moved: [URL: URL], identities: [URL: RawFileSafety.FileIdentity]?,
                        originalVolumeUUIDs: [URL: String] = [:],
                        rollbackIdentities: [URL: RawFileSafety.FileIdentity] = [:],
                        reviewed: [URL: RawFileSafety.FileIdentity]? = nil,
                        selected: Set<URL>? = nil, to directory: URL? = nil) -> RestoreOutcome {
        var out = RestoreOutcome(identities: identities, rollbackIdentities: rollbackIdentities)
        if RawRestoreJournal.hasPending {
            out.blockedReason = RawRestoreJournal.recoveryError().localizedDescription
            return out
        }
        let groups = RawFileSafety.groupMembers(in: Array(moved.keys))
        let reusedSources = Dictionary(grouping: Array(moved.values)) { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        var attempted = Set<URL>()
        for original in moved.keys.sorted(by: { $0.path < $1.path }) where selected?.contains(original) ?? true {
            guard !attempted.contains(original) else { continue }
            guard !RawRestoreJournal.hasPending else { break }
            let group = (groups[original] ?? [original]).sorted { $0.path < $1.path }
            attempted.formUnion(group)
            let destinations: [URL]
            if let directory {
                guard RawFileSafety.isRestorableGroup(group) else {
                    out.blockedReason = out.blockedReason ?? RawFileSafety.linkedMessage
                    continue
                }
                let main = group.first(where: Video.isVideo) ?? original
                guard let inventory = RawFileSafety.Directory(at: directory),
                      let available = inventory.availableDestinations(in: directory, base: RawFileSafety.exactStem(main),
                        names: { stem in
                            group.map { ViewerViewController.companionName($0, main: main, newStem: stem) }
                        })
                else {
                    out.blockedReason = out.blockedReason ?? RawFileSafety.unverifiedMessage
                    continue
                }
                destinations = available
            } else {
                destinations = group
            }
            if let reason = RawFileSafety.restoreBlock(for: destinations) {
                out.blockedReason = out.blockedReason ?? reason
                continue
            }
            let plan = zip(group, destinations).compactMap { original, destination -> RawFileSafety.FileMove? in
                guard let source = moved[original] else { return nil }
                let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL
                if let fixtures = RawPairSelfTest.requestedFixtures,
                   ![sourcePath, destination.resolvingSymlinksInPath().standardizedFileURL].allSatisfy({
                       RawPairSelfTest.contains($0, in: fixtures)
                   }) { return nil }
                guard reusedSources[sourcePath.path]?.count == 1,
                      let current = RawFileSafety.FileIdentity(at: source),
                      identities.map({ $0[original]?.matchesSnapshot(current) == true }) ?? true,
                      rollbackIdentities[original]?.matchesSnapshot(current) != false,
                      reviewed.map({ $0[original]?.matchesSnapshot(current) == true }) ?? true
                else { return nil }
                return RawFileSafety.FileMove(source: source, destination: destination, identity: current)
            }
            guard plan.count == group.count else {
                out.blockedReason = out.blockedReason ?? RawFileSafety.unverifiedMessage
                continue
            }
            do {
                let parent = RawFileSafety.parent(of: destinations[0])
                guard let directoryID = RawFileSafety.FileIdentity(at: parent, directory: true) else {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                let groupVolumes = group.reduce(into: [URL: String]()) { $0[$1] = originalVolumeUUIDs[$1] }
                if directory == nil, !groupVolumes.allSatisfy({ original, expected in
                    RawFileSafety.FileIdentity.volumeID(at: RawFileSafety.parent(of: original)) == expected
                }) {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                if plan.count == 1, let move = plan.first {
                    guard move.identity.stillMatches(move.source) else { throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage) }
                    try FileManager.default.moveItem(at: move.source, to: move.destination)
                } else if let warning = try RawFileSafety.restoreTogether(plan, originals: group,
                        originalVolumeUUIDs: groupVolumes,
                        legacyReceipts: identities == nil ? rollbackIdentities.filter { group.contains($0.key) } : nil) {
                    out.blockedReason = warning
                    continue
                }
                out.restored.formUnion(group)
                if let current = RawFileSafety.FileIdentity(at: parent, directory: true), current.isSameFile(as: directoryID) {
                    for destination in destinations where RawFileSafety.FileIdentity(at: destination) != nil {
                        out.recovery.destinations[destination] = current
                    }
                }
            } catch {
                if let failure = error as? RawFileSafety.MoveError, !failure.remaining.isEmpty {
                    out.blockedReason = failure.localizedDescription
                } else {
                    out.blockedReason = out.blockedReason ?? error.localizedDescription
                }
                if let failure = error as? RawFileSafety.MoveError {
                    let stranded = Set(failure.remaining.map(\.source))
                    for (original, planned) in zip(group, plan) {
                        guard let identity = failure.rolledBack[planned.source] ??
                            (stranded.contains(planned.source) ? planned.identity : nil) else { continue }
                        if out.identities != nil { out.identities?[original] = identity }
                        else { out.rollbackIdentities[original] = identity }
                    }
                }
            }
        }
        return out
    }

    /// 系统回收：进文件所在卷的废纸篓，返回废纸篓里的位置
    private static func moveToVolumeTrash(_ url: URL) -> URL? {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            return resulting as URL?
        } catch {
            return nil
        }
    }

    /// 在 dir 里给 name 找一个不重名的位置：`IMG.jpg`、`IMG 2.jpg`、`IMG 3.jpg`…
    static func uniqueURL(named name: String, in dir: URL) -> URL {
        let fm = FileManager.default
        let probe = URL(fileURLWithPath: name)
        let base = probe.deletingPathExtension().lastPathComponent
        let ext = probe.pathExtension
        var dest = dir.appendingPathComponent(name)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            dest = dir.appendingPathComponent(candidate)
            n += 1
            if n > 500 { return dir.appendingPathComponent(UUID().uuidString) }
        }
        return dest
    }

    /// 复制进本机废纸篓再删原文件（跨卷没有真正的移动）。重名时加编号，不覆盖废纸篓里已有的东西
    private static func copyIntoLocalTrash(_ url: URL, identity: RawFileSafety.FileIdentity) -> URL? {
        let fm = FileManager.default
        let dir = localTrashFolder
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = uniqueURL(named: url.lastPathComponent, in: dir)
        do {
            try fm.copyItem(at: url, to: dest)
        } catch {
            return nil
        }
        guard identity.stillMatches(url) else {
            try? fm.removeItem(at: dest)
            return nil
        }
        do {
            try fm.removeItem(at: url)
        } catch {
            // 复制成了但原文件删不掉：删掉刚复制的那份，退回盘上废纸篓，避免留两个副本
            try? fm.removeItem(at: dest)
            return nil
        }
        return dest
    }

    // MARK: - 提示与找回

    /// 从实际操作的文件里算出照片张数（同名 JPG + RAW + XMP 算 1 张，视频连同 .LRF / .SRT 这些附属文件也算 1 个；全是附属文件时退回文件个数）
    static func photoCount(in urls: some Sequence<URL>) -> Int {
        var stems = Set<String>()
        var total = 0
        for u in urls {
            total += 1
            if ImageLoader.isSupportedExtension(u.lastPathComponent) || Video.isVideo(u) {
                stems.insert(u.deletingPathExtension().path.lowercased())
            }
        }
        return stems.isEmpty ? total : stems.count
    }

    /// 把实际操作到的文件扩展名整理成紧凑提示，例如「仅 JPG」「JPG + NEF + XMP」「JPG + NEF + XMP · 共 9 个文件」
    static func fileTypesLabel(for urls: [URL], photoCount: Int = 1, includeFileCount: Bool = true) -> String? {
        guard !urls.isEmpty else { return nil }
        var seen = Set<String>()
        var std: [String] = []
        var raws: [String] = []
        var sidecars: [String] = []
        for u in urls {
            let ext = u.pathExtension.uppercased()
            guard !ext.isEmpty, seen.insert(ext).inserted else { continue }
            if CleanupUnit.isRaw(u) {
                raws.append(ext)
            } else if ImageLoader.isSupportedExtension(u.lastPathComponent) || Video.isVideo(u) {
                std.append(ext)
            } else {
                sidecars.append(ext)
            }
        }
        std.sort()
        raws.sort()
        sidecars.sort()
        let ordered = std + raws + sidecars
        guard !ordered.isEmpty else { return nil }
        let body: String
        if ordered.count == 1 {
            body = L10n.f("fileops.onlyType", "仅 %@", ordered[0])
        } else if ordered.count <= 4 {
            body = ordered.joined(separator: " + ")
        } else {
            body = ordered.prefix(4).joined(separator: " + ") + "…"
        }
        if includeFileCount && photoCount > 1 && urls.count > photoCount {
            return L10n.f("fileops.typesWithCount", "%1$@ · 共 %2$d 个文件", body, urls.count)
        }
        return body
    }

    /// 在一条操作提示后附上实际处理到的文件类型（例如「（JPG + NEF + XMP）」或「（仅 JPG）」）
    static func appendingTypes(_ base: String, files: [URL], photoCount: Int = 1, includeFileCount: Bool = true) -> String {
        guard let label = fileTypesLabel(for: files, photoCount: photoCount, includeFileCount: includeFileCount) else { return base }
        return L10n.f("fileops.withTypes", "%1$@（%2$@）", base, label)
    }

    /// 「已移到…废纸篓 N 张（JPG + NEF + XMP）· ⌘Z 撤销」的提示；一个都没挪成时只说失败，不报「0 张」
    static func summary(_ out: Outcome, count: Int) -> String {
        if out.moved.isEmpty {
            if let reason = out.blockedReason { return reason }
            guard !out.failed.isEmpty else { return "" }
            return L10n.f("trash.someFailed", "%d 个没挪动成功，还在原处", out.failed.count)
        }
        let movedFiles = Array(out.moved.keys)
        let types = fileTypesLabel(for: movedFiles, photoCount: count)
        var text: String
        if out.usedLocalTrash {
            if let types {
                text = L10n.f("trash.movedLocalTypes", "已移到本机废纸篓 %1$d 张（%2$@）· ⌘Z 撤销", count, types)
            } else {
                text = L10n.f("trash.movedLocal", "已移到本机废纸篓 %d 张 · ⌘Z 撤销", count)
            }
        } else if let vol = out.volumeName {
            if let types {
                text = L10n.f("trash.movedVolumeTypes", "已移到「%1$@」的废纸篓 %2$d 张（%3$@）· ⌘Z 撤销", vol, count, types)
            } else {
                text = L10n.f("trash.movedVolume", "已移到「%@」的废纸篓 %d 张 · ⌘Z 撤销", vol, count)
            }
        } else {
            if let types {
                text = L10n.f("trash.movedTypes", "已移到废纸篓 %1$d 张（%2$@）· ⌘Z 撤销", count, types)
            } else {
                text = L10n.f("cleanup.trashed", "已移到废纸篓 %d 张 · ⌘Z 撤销", count)
            }
        }
        if !out.failed.isEmpty {
            text += " · " + L10n.f("trash.someFailed", "%d 个没挪动成功，还在原处", out.failed.count)
        }
        if let reason = out.blockedReason { text += " · " + reason }
        return text
    }

    /// 在 Finder 里选中这些已经删掉的文件（本机废纸篓、盘上废纸篓都行）
    static func revealInFinder(_ trashed: [URL]) {
        guard !trashed.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(trashed)
    }

    /// 用 Finder 打开一个文件夹（废纸篓这种隐藏目录也能直接打开）
    static func openFolder(_ folder: URL) {
        NSWorkspace.shared.open(folder)
    }
}

/// 把「最近一次删除」存一份到磁盘。退出 Flipic、装上更新以后，
/// 「文件 › 放回刚才删掉的照片」「在 Finder 中显示刚才删掉的照片」仍然可用——
/// 前提是废纸篓还没清空、或者那块盘还接得上。
enum TrashLedger {
    /// 超过这个天数就不认了，免得翻出很久以前的记录
    static let keepDays: Double = 14

    private static var folderURL: URL {
        #if DEBUG
        if let directory = TrashSelfTest.directory { return directory }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppInfo.dataFolderName, isDirectory: true)
    }

    static var fileURL: URL { folderURL.appendingPathComponent("last-trash.json") }

    static func save(_ rec: ViewerViewController.TrashRecord?) {
        try? persist(rec)
    }

    // Snapshot membership before any rename. Cleanup has a separate undo stack,
    // while a replacement of a participating receipt during recovery is a conflict.
    static func restoreMembers(originals: [URL], moves: [RawFileSafety.FileMove]) throws -> Set<URL> {
        guard let record = load() else {
            guard !RawFileSafety.pathExists(fileURL) else { throw RawRestoreJournal.recoveryError() }
            return Set(originals) // A crash can leave this group without any other receipt.
        }
        return Set(zip(originals, moves).compactMap { original, move in
            guard record.moved[original]?.standardizedFileURL.path == move.source.standardizedFileURL.path else { return nil }
            let stamp = record.trashedIdentities?[original] ?? record.rollbackIdentities[original]
            return stamp?.isSameFile(as: move.identity) == false ? nil : original
        })
    }

    static func reconcileRestore(originals: [URL], sources: [URL], identities: [URL: RawFileSafety.FileIdentity],
                                 originalVolumeUUIDs: [URL: String] = [:],
                                 committed: Bool, recovering: Bool, originalMoves: [RawFileSafety.FileMove] = [],
                                 ledgerMembers: Set<URL>? = nil,
                                 legacyReceipts: [URL: RawFileSafety.FileIdentity]? = nil) throws {
        let record = load()
        if record == nil, RawFileSafety.pathExists(fileURL) { throw RawRestoreJournal.recoveryError() }
        var moved = record?.moved ?? [:]
        var stamps = record?.trashedIdentities
        var rollbacks = record?.rollbackIdentities ?? [:]
        let initial = Dictionary(uniqueKeysWithValues: originalMoves.map { ($0.source, $0.identity) })
        var volumes = record?.originalVolumeUUIDs ?? [:]
        var changed = false
        for (original, source) in zip(originals, sources) {
            if let ledgerMembers, !ledgerMembers.contains(original) { continue }
            if let previous = moved[original] {
                let recorded = stamps?[original] ?? rollbacks[original]
                let matches = (identities[source] ?? initial[source]).map { recorded?.isSameFile(as: $0) != false }
                guard previous.standardizedFileURL.path == source.standardizedFileURL.path, matches != false else {
                    if !committed && ledgerMembers != nil { throw RawRestoreJournal.recoveryError() }
                    continue
                }
                if committed {
                    moved.removeValue(forKey: original)
                    stamps?.removeValue(forKey: original)
                    volumes.removeValue(forKey: original)
                    changed = true
                } else if let identity = identities[source] {
                    if stamps != nil { stamps?[original] = identity }
                    else { rollbacks[original] = identity }
                    changed = true
                }
            } else if recovering, !committed, original != source, initial[source] != nil {
                moved[original] = source
                if record == nil && legacyReceipts == nil && stamps == nil { stamps = [:] }
                let originalReceipt = legacyReceipts == nil ? initial[source] : legacyReceipts?[original]
                let identity = identities[source] ?? originalReceipt
                if stamps != nil { stamps?[original] = identity }
                else { rollbacks[original] = identity }
                volumes[original] = originalVolumeUUIDs[original]
                changed = true
            }
        }
        guard changed else { return }
        let photo = record?.photo.flatMap { moved[$0] == nil ? nil : $0 }
        try persist(moved.isEmpty ? nil : ViewerViewController.TrashRecord(
            moved: moved, photo: photo, trashedIdentities: stamps, originalVolumeUUIDs: volumes, rollbackIdentities: rollbacks
        ))
    }

    static func persist(_ rec: ViewerViewController.TrashRecord?) throws {
        let fm = FileManager.default
        guard let rec, !rec.moved.isEmpty else {
            if RawFileSafety.pathExists(fileURL) {
                guard RawFileSafety.FileIdentity(at: fileURL) != nil else { throw CocoaError(.fileWriteNoPermission) }
                try fm.removeItem(at: fileURL)
            }
            return
        }
        var pairs: [[String]] = rec.moved.map { [$0.key.path, $0.value.path] }
        pairs.sort { $0[0] < $1[0] }
        var payload: [String: Any] = [
            "date": Date().timeIntervalSince1970,
            "pairs": pairs,
        ]
        if let p = rec.photo?.path { payload["photo"] = p }
        for (key, table) in [("identities", rec.trashedIdentities),
                             ("rollbackIdentities", rec.rollbackIdentities.isEmpty ? nil : rec.rollbackIdentities)] {
            guard let identities = table else { continue }
            let encoded = try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: identities.map { ($0.key.path, $0.value) }))
            payload[key] = try JSONSerialization.jsonObject(with: encoded)
        }
        if !rec.originalVolumeUUIDs.isEmpty {
            payload["originalVolumeUUIDs"] = Dictionary(uniqueKeysWithValues:
                rec.originalVolumeUUIDs.map { ($0.key.path, $0.value) })
        }
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        try data.write(to: fileURL, options: [.atomic])
    }

    /// 读出还找得到的记录：文件还在废纸篓里，或者那块盘只是没插着（接上还能用）
    static func load() -> ViewerViewController.TrashRecord? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: fileURL),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any],
              let pairs = obj["pairs"] as? [[String]],
              let date = obj["date"] as? Double else { return nil }
        let recovering = RawRestoreJournal.hasPending
        guard recovering || Date().timeIntervalSince1970 - date <= keepDays * 86400 else {
            try? fm.removeItem(at: fileURL)
            return nil
        }
        var moved: [URL: URL] = [:]
        let validPairs = pairs.filter { $0.count == 2 && $0[0].hasPrefix("/") && $0[1].hasPrefix("/") }
        let groups = RawFileSafety.groupMembers(in: validPairs.map { URL(fileURLWithPath: $0[0]) })
        for pair in validPairs {
            let original = URL(fileURLWithPath: pair[0])
            let trashed = URL(fileURLWithPath: pair[1])
            if recovering || fm.fileExists(atPath: trashed.path) || !volumeRootExists(of: trashed)
                || (groups[original]?.count ?? 0) > 1 {
                moved[original] = trashed
            }
            // 盘在、文件不在：废纸篓已经清空，丢掉这条
        }
        guard !moved.isEmpty else {
            if !recovering { try? fm.removeItem(at: fileURL) }
            return nil
        }
        let photo = (obj["photo"] as? String).flatMap { p -> URL? in
            let u = URL(fileURLWithPath: p)
            return moved.keys.contains(u) ? u : nil
        }
        func decode(_ key: String) -> [URL: RawFileSafety.FileIdentity]? {
            guard let encoded = obj[key], JSONSerialization.isValidJSONObject(encoded),
                  let bytes = try? JSONSerialization.data(withJSONObject: encoded),
                  let decoded = try? JSONDecoder().decode([String: RawFileSafety.FileIdentity].self, from: bytes)
            else { return nil }
            return Dictionary(uniqueKeysWithValues: moved.keys.compactMap { url in decoded[url.path].map { (url, $0) } })
        }
        let identities = decode("identities"), rollbacks = decode("rollbackIdentities")
        guard obj["identities"] == nil || identities != nil,
              obj["rollbackIdentities"] == nil || rollbacks != nil else { return nil }
        let originalVolumeUUIDs: [URL: String]
        if let encoded = obj["originalVolumeUUIDs"] {
            guard let decoded = encoded as? [String: String] else { return nil }
            originalVolumeUUIDs = Dictionary(uniqueKeysWithValues: moved.keys.compactMap { url in
                decoded[url.path].map { (url, $0) }
            })
        } else {
            originalVolumeUUIDs = [:]
        }
        return ViewerViewController.TrashRecord(moved: moved, photo: photo, trashedIdentities: identities,
                                               originalVolumeUUIDs: originalVolumeUUIDs, rollbackIdentities: rollbacks ?? [:])
    }

    /// 记录里的文件所在的卷现在还挂着吗（`/Volumes/名字/…`）
    private static func volumeRootExists(of url: URL) -> Bool {
        let comps = url.pathComponents
        if comps.count > 2, comps[1] == "Volumes" {
            return FileManager.default.fileExists(atPath: "/Volumes/" + comps[2])
        }
        return FileManager.default.fileExists(atPath: "/")
    }
}
