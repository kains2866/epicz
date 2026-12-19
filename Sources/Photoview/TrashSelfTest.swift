#if DEBUG
import AppKit
import Darwin

/// --trashtest <parent> confines the simulated Trash and its ledger to a unique child directory.
enum TrashSelfTest {
    private(set) static var directory: URL?

    @MainActor static func run(folder: URL) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { exit(124) }
        Task { @MainActor in
            do {
                try await exercise(in: folder)
                print("trashtest done")
                exit(0)
            } catch {
                print("trashtest FAIL \(error)")
                exit(1)
            }
        }
    }

    @MainActor private static func exercise(in parent: URL) async throws {
        let fm = FileManager.default
        let dir = parent.resolvingSymlinksInPath().appendingPathComponent("epicz-trash-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let owner = RawFileSafety.FileIdentity(at: dir, directory: true) else { throw CocoaError(.fileReadUnknown) }
        func requireOwner() throws {
            guard let current = RawFileSafety.FileIdentity(at: dir, directory: true), owner.isSameFile(as: current) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        directory = dir
        defer { directory = nil }
        print("trashtest folder=\(dir.path) external=\(Trash.externalVolume(of: dir) != nil)")
        let missing = dir.appendingPathComponent("missing.jpg")
        for local in [false, true] {
            try requireOwner()
            let file = dir.appendingPathComponent("\(UUID()).jpg")
            let bytes = Data(file.lastPathComponent.utf8)
            try bytes.write(to: file, options: .withoutOverwriting)
            let out: Trash.Outcome = await withCheckedContinuation { continuation in
                Trash.trash([file, missing], expected: RawFileSafety.FileIdentity.snapshot([file]),
                            copyExternal: local) { continuation.resume(returning: $0) }
            }
            try requireOwner()
            guard out.failed == [missing], let source = out.moved[file], let identity = out.trashedIdentities[file],
                  RawPairSelfTest.contains(source, in: dir), identity.stillMatches(source) else { throw CocoaError(.fileReadCorruptFile) }
            print("trashtest copy=\(local) usedLocal=\(out.usedLocalTrash) dest=\(source.path)")
            try TrashLedger.persist(.init(moved: out.moved, photo: file, trashedIdentities: out.trashedIdentities,
                                          originalVolumeUUIDs: out.originalVolumeUUIDs))
            ViewerViewController.reloadTrashRecord()
            guard ViewerViewController.lastTrash?.moved == out.moved else { throw CocoaError(.fileReadCorruptFile) }
            let found = TrashBrowserWindowController.scan(days: 1, limit: 1, includeSystemTrash: false)
            guard found.first?.original == file else { throw CocoaError(.fileReadUnknown) }
            if CommandLine.arguments.contains("--trashtest-block-restore") {
                try Data().write(to: file, options: .withoutOverwriting)
                print("trashtest injected restore conflict")
            }
            let host = ViewerWindowController()
            host.showWindow(nil)
            defer { host.close() }
            guard let viewer = host.contentViewController as? ViewerViewController else { throw CocoaError(.fileReadUnknown) }
            viewer.open(url: dir)
            viewer.debugStopFolderWatcher()
            viewer.toggleCleanup(nil)
            let other = ViewerWindowController()
            other.showWindow(nil)
            defer { other.close() }
            guard let untouched = other.contentViewController as? ViewerViewController else { throw CocoaError(.fileReadUnknown) }
            untouched.open(url: source.deletingLastPathComponent())
            untouched.debugStopFolderWatcher()
            let result = await withCheckedContinuation { continuation in
                TrashBrowserWindowController.recover(found) { continuation.resume(returning: $0) }
                precondition(Trash.busy)
            }
            guard result.count == 1, !Trash.busy, result.outcome.recovery.destinations[file] != nil,
                  !RawFileSafety.pathExists(TrashLedger.fileURL), try Data(contentsOf: file) == bytes else {
                throw CocoaError(.fileWriteUnknown)
            }
            let deadline = Date().addingTimeInterval(5)
            while viewer.folder.index(of: file) == nil && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
            guard viewer.folder.index(of: file) != nil, viewer.cleanup?.stale == true,
                  untouched.folder.index(of: source) != nil else {
                print("trashtest FAIL viewer scope destination=\(viewer.folder.count) stale=\(String(describing: viewer.cleanup?.stale)) other=\(untouched.folder.count)")
                throw CocoaError(.fileReadUnknown)
            }
            viewer.cleanup?.finish(nil)
            print("trashtest verified recovery without watchers, only the destination and its review changed")
            try requireOwner()
            guard let restored = RawFileSafety.FileIdentity(at: file), identity.isSameFile(as: restored),
                  unlink(file.path) == 0, rmdir(source.deletingLastPathComponent().path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try requireOwner()
        guard rmdir(dir.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func scanOnly(limit: Int) {
        let found = TrashBrowserWindowController.scan(days: TrashBrowserWindowController.scanDays, limit: limit)
        print("trashscan found=\(found.count)")
        for f in found {
            print("trashscan \(f.place) | \(f.url.lastPathComponent) | original=\(f.original?.path ?? "-")")
        }
        exit(0)
    }
}
#endif
