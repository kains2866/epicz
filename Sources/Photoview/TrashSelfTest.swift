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
        try checkBrowser(in: parent)
        try checkFrameRestoration()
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

    @MainActor private static func checkBrowser(in parent: URL) throws {
        typealias Browser = TrashBrowserWindowController
        var scans: [Browser.DetailedCompletion] = []
        let browser = Browser(detailedScan: { scans.append($0) })
        browser.show()
        defer { browser.close() }
        guard let window = browser.window, let view = window.contentView else { throw CocoaError(.fileReadUnknown) }
        window.setContentSize(window.contentMinSize)
        browser.startScan()
        guard browser.state == .scanning else { throw CocoaError(.fileReadUnknown) }
        scans[1]([], "denied")
        scans[0]([], nil)
        guard browser.state == .failed && browser.status.stringValue.contains("denied") else { throw CocoaError(.fileReadUnknown) }
        let detail = String(repeating: "folder/very-long-name/", count: 150)
        browser.finish(done: 0, total: 1, blockedReason: detail)
        scans[2]([], nil)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.layoutIfNeeded()
            guard browser.state == .empty, browser.status.isSelectable, browser.status.stringValue.contains(detail),
                  !browser.detailsButton.isHidden, view.bounds.contains(browser.status.frame),
                  !browser.detailsButton.frame.intersects(browser.status.frame) else { throw CocoaError(.fileReadUnknown) }
            if CommandLine.arguments.contains("--trash-layout"), let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                let snapshot = NSImage(size: view.bounds.size)
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    snapshot.lockFocus()
                    window.backgroundColor.setFill()
                    view.bounds.fill()
                    bitmap.draw(in: view.bounds)
                    snapshot.unlockFocus()
                }
                if let data = snapshot.tiffRepresentation, let output = NSBitmapImageRep(data: data) {
                    try output.representation(using: .png, properties: [:])?.write(to: parent.appendingPathComponent(appearance.rawValue + ".png"), options: .withoutOverwriting)
                }
            }
        }
        browser.detailsButton.performClick(nil)
        guard let sheet = window.attachedSheet else { throw CocoaError(.fileReadUnknown) }
        window.endSheet(sheet)
        print("trashtest browser scan generations, minimum layout and details passed")
    }

    @MainActor private static func checkFrameRestoration() throws {
        guard let visible = NSScreen.main?.visibleFrame else { throw CocoaError(.fileReadUnknown) }
        guard Set(UtilityWindowFrame.allCases.map(\.name)).count == 5 else { throw CocoaError(.fileReadUnknown) }
        let browser = TrashBrowserWindowController(scan: { $0([]) })
        browser.show()
        guard let window = browser.window else { throw CocoaError(.fileReadUnknown) }
        let frame = NSRect(x: visible.minX + 13, y: visible.minY + 15,
                           width: max(650, window.contentMinSize.width), height: 412)
        window.setFrame(frame, display: true)
        let saved = window.frame
        browser.close()
        browser.show()
        defer { browser.close() }
        print("trashtest frame before=\(saved) after=\(window.frame)")
        guard saved == window.frame, visible.contains(window.frame) else { throw CocoaError(.fileReadUnknown) }
        let fixed = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        defer { fixed.close() }
        let originalSize = fixed.frame.size
        window.saveFrame(usingName: UtilityWindowFrame.feedback.name)
        UtilityWindowFrame.feedback.restore(fixed)
        guard fixed.frame.size == originalSize, abs(fixed.frame.minX - saved.minX) < 2,
              abs(fixed.frame.maxY - saved.maxY) < 2 else { throw CocoaError(.fileReadUnknown) }
        let first = CleanupWindowController(parent: window, source: .folder(FolderModel())) { _ in }
        let second = CleanupWindowController(parent: window, source: .folder(FolderModel())) { _ in }
        defer { second.close(); first.close() }
        first.present()
        second.present()
        guard let a = first.window, let b = second.window, a.frame.origin != b.frame.origin,
              a.frameAutosaveName != b.frameAutosaveName, visible.contains(a.frame), visible.contains(b.frame) else {
            throw CocoaError(.fileReadUnknown)
        }
        print("trashtest concurrent Cleanup frames \(a.frame) and \(b.frame), fixed size \(fixed.frame.size)")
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
