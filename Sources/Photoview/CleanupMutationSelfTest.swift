#if DEBUG
import AppKit
import Photos
import CleanupCore

enum CleanupMutationSelfTest {
    private enum Failure: Error { case check(Int) }

    private static func check(_ condition: Bool, line: Int = #line) throws {
        if !condition { throw Failure.check(line) }
    }

    @MainActor
    static func run(in fixtures: URL) async -> Int32 {
        guard let root = RawPairSelfTest.requestedFixtures,
              RawPairSelfTest.canonical(fixtures.path) == root else { return 2 }
        do {
            try await testFiles(in: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
            try await testRestore(in: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
            try await testGroups(in: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
            try await testLibrary()
            try check(!CleanupMutation.busy && !Trash.busy)
            print("CleanupMutation PASS")
            return 0
        } catch {
            print("CleanupMutation FAIL \(error)")
            return 1
        }
    }

    @MainActor
    private static func testFiles(in directory: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        func write(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(name.utf8).write(to: url, options: .withoutOverwriting)
            return url
        }
        let a = try write("a.jpg"), b = try write("b.jpg"), c = try write("c.jpg")
        let raw = try write("raw.jpg"), side = try write("side.jpg")
        let link = directory.appendingPathComponent("kept.jpg")
        try fm.linkItem(at: a, to: link)
        let known = [a, b, c, raw, side, link]
        let expected = RawFileSafety.FileIdentity.snapshot(known)
        try Data("replacement".utf8).write(to: c, options: .atomic)
        _ = try write("raw.dng")
        _ = try write("side.xmp")
        let owner = NSWindow()
        let review = CleanupWindowController(parent: owner, source: .folder(FolderModel())) { _ in }
        let mutation = review.mutation
        let reviews = try CleanupDecisions(directory: nil)
        try reviews.setSeen(true, for: CleanupKey(id: "earlier", version: "1"))
        let files = ["a": [a], "b": [b], "c": [c], "raw": [raw], "side": [side]]
        let result: (Set<String>, String?) = await withCheckedContinuation { continuation in
            mutation.trash(files, known: known, expected: expected) { continuation.resume(returning: ($0, $1)) }
        }
        try check(result.0 == ["a", "b"] && result.1 != nil && mutation.canUndo)
        review.invalidate()
        try check(review.canUndo)
        try check(mutation.hasUndo(after: reviews.lastUndoTime))
        let later = CleanupKey(id: "later", version: "1")
        try reviews.setStaged(true, for: [later])
        try check(!mutation.hasUndo(after: reviews.lastUndoTime))
        try reviews.undo()
        try check(reviews.staged.isEmpty && mutation.hasUndo(after: reviews.lastUndoTime))
        try check([c, raw, side, link].allSatisfy { fm.fileExists(atPath: $0.path) })
        try check(!fm.fileExists(atPath: a.path) && !fm.fileExists(atPath: b.path))
        let journal = RawRestoreJournal.fileURL
        try fm.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("unreadable journal".utf8).write(to: journal, options: .withoutOverwriting)
        let blocked: String? = await withCheckedContinuation { continuation in
            mutation.undo { continuation.resume(returning: $0) }
        }
        try check(blocked != nil && mutation.canUndo && !mutation.isBusy && RawRestoreJournal.hasPending)
        try check(!fm.fileExists(atPath: a.path) && !fm.fileExists(atPath: b.path))
        try fm.removeItem(at: journal)
        // Interrupt a separate restore. Undo must reconcile it before taking its own write lock.
        let sourceDir = directory.appendingPathComponent("interrupted"), targetDir = directory.appendingPathComponent("restore")
        for url in [sourceDir, targetDir] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        let names = ["case.jpg", "case.nef", "case.xmp"]
        for name in names { try Data(name.utf8).write(to: sourceDir.appendingPathComponent(name)) }
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--rawpairtest", directory.path, "--rawpair-restore-child", "stamped-same-first", sourceDir.path, targetDir.path]
        try child.run()
        child.waitUntilExit()
        try check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL && RawRestoreJournal.hasPending)
        try Data("occupied".utf8).write(to: b, options: .withoutOverwriting)
        let message: String? = await withCheckedContinuation { continuation in
            mutation.undo { continuation.resume(returning: $0) }
        }
        try check(message != nil && mutation.canUndo && fm.fileExists(atPath: a.path))
        try check(!RawRestoreJournal.hasPending && ViewerViewController.lastTrash?.moved.count == names.count && names.allSatisfy {
            (try? Data(contentsOf: sourceDir.appendingPathComponent($0))) == Data($0.utf8)
        })
        ViewerViewController.lastTrash = nil
        try check(try Data(contentsOf: b) == Data("occupied".utf8))
        try fm.moveItem(at: b, to: directory.appendingPathComponent("occupied"))
        review.undo()
        let limit = Date().addingTimeInterval(10)
        while review.checking && Date() < limit { try await Task.sleep(for: .milliseconds(10)) }
        try check(!review.canUndo && !mutation.canUndo && !mutation.isBusy)
        try check(try Data(contentsOf: b) == Data("b.jpg".utf8))
        try check(try Data(contentsOf: link) == Data("a.jpg".utf8))

        let photo = try write("clip.jpg"), movie = try write("clip.mov")
        let partial: Set<String> = await withCheckedContinuation { continuation in
            mutation.trash(["clip": [photo, movie]], known: [photo, movie],
                           expected: RawFileSafety.FileIdentity.snapshot([photo])) { ids, _ in
                continuation.resume(returning: ids)
            }
        }
        try check(partial.isEmpty && !mutation.canUndo && [photo, movie].allSatisfy { fm.fileExists(atPath: $0.path) })
        let unrelated: Set<String> = await withCheckedContinuation { continuation in
            mutation.trash(["clip": [photo, movie]], known: [photo, movie],
                           expected: RawFileSafety.FileIdentity.snapshot([photo, movie])) { ids, _ in
                continuation.resume(returning: ids)
            }
        }
        try check(unrelated.isEmpty && !mutation.canUndo && [photo, movie].allSatisfy { fm.fileExists(atPath: $0.path) })

        let original = try write("restore-\(UUID().uuidString).jpg")
        let moved: Set<String> = await withCheckedContinuation { continuation in
            mutation.trash(["restore": [original]], known: [original],
                           expected: RawFileSafety.FileIdentity.snapshot([original])) { ids, _ in
                continuation.resume(returning: ids)
            }
        }
        try check(moved == ["restore"] && mutation.canUndo)
        let root = directory.deletingLastPathComponent()
        let destinations = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent(original.lastPathComponent) }
            .filter { fm.fileExists(atPath: $0.path) }
        guard destinations.count == 1, let destination = destinations.first,
              RawPairSelfTest.contains(destination.resolvingSymlinksInPath(), in: root) else { throw Failure.check(#line) }
        try Data("changed".utf8).write(to: destination, options: .atomic)
        await withCheckedContinuation { continuation in mutation.undo { _ in continuation.resume() } }
        try check(mutation.canUndo && !fm.fileExists(atPath: original.path))
        try check(try Data(contentsOf: destination) == Data("changed".utf8))

        let unrecorded = try write("unrecorded.jpg")
        let found = TrashBrowserWindowController.Found(url: unrecorded, date: Date(), place: "", original: nil)
        try Data("new".utf8).write(to: unrecorded, options: .atomic)
        try check(TrashBrowserWindowController.moveBack([found], to: root) == 0)
        try check(try Data(contentsOf: unrecorded) == Data("new".utf8))

        let holding = directory.appendingPathComponent("holding", isDirectory: true)
        try fm.createDirectory(at: holding, withIntermediateDirectories: false)
        let live = [try write("live.jpg"), try write("live.mov")]
        let otherCase = directory.appendingPathComponent("LIVE.heic")
        let aliases = RawFileSafety.groupMembers(in: live + [otherCase])
        if try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true {
            try check(Set(aliases[live[0]] ?? []) == Set(live) && aliases[otherCase] == [otherCase])
        } else {
            try check(aliases[otherCase]?.count == 3 && !RawFileSafety.isRestorableGroup(live + [otherCase]))
        }
        let independent = try write("live.png")
        var entries = [URL: URL]()
        for file in live + [independent] {
            let staged = holding.appendingPathComponent(file.lastPathComponent)
            try fm.moveItem(at: file, to: staged)
            entries[file] = staged
        }
        let identities = entries.compactMapValues { RawFileSafety.FileIdentity(at: $0) }
        let occupied = try write("live.mov")
        // requestedFixtures already verifies the canonical ledger and journal paths.
        try check(!fm.fileExists(atPath: TrashLedger.fileURL.path))
        let stale = TrashBrowserWindowController.Found(url: entries[live[0]]!, date: Date(), place: "", original: live[0])
        try check(TrashBrowserWindowController.moveBackToOriginals([stale]) == 0)
        try check(!fm.fileExists(atPath: live[0].path))
        ViewerViewController.lastTrash = .init(moved: entries, photo: independent, trashedIdentities: identities)
        let outcome = try ViewerViewController.restoreRecentTrash()?.1
        try check(outcome?.restored == [independent] && !fm.fileExists(atPath: live[0].path))
        try check(outcome?.recovery.destinations.keys.map { $0 } == [independent])
        ViewerViewController.reloadTrashRecord()
        try check(ViewerViewController.lastTrash?.moved == entries.filter { live.contains($0.key) })
        try fm.moveItem(at: occupied, to: directory.appendingPathComponent("occupied.mov"))
        try check(try ViewerViewController.restoreRecentTrash()?.1.restored == Set(live))
        try check(ViewerViewController.lastTrash == nil && !fm.fileExists(atPath: TrashLedger.fileURL.path))

        let reviewed = try write("reviewed.jpg"), peer = try write("peer.jpg")
        let edit = try write("edit.jpg"), sidecar = try write("edit.xmp")
        let attach = try write("attach.jpg")
        let items = try [peer, reviewed, edit, attach].map { url -> ImageItem in
            guard let stamp = FolderWatcher.stamp(of: url) else { throw Failure.check(#line) }
            return ImageItem(url: url, modified: stamp.modified, fileSize: stamp.size,
                             fileID: stamp.fileID, changed: stamp.changed)
        }
        let versions = BatchRenameEngine.review(items)
        try check(versions.count == 4)
        try check(versions[edit]?.values.contains(where: { $0.stillMatches(sidecar) }) == true)
        try Data("replacement".utf8).write(to: reviewed, options: .atomic)
        try Data("changed".utf8).write(to: sidecar, options: .atomic)
        let addedMovie = try write("attach.mov")
        let rename = BatchRenameEngine.execute(items: items, template: "review", startSeq: 1, reviewed: versions)
        try check(rename.failed == 3 && rename.renamed == 1 && rename.newNameMap[peer] != nil)
        try check(try Data(contentsOf: reviewed) == Data("replacement".utf8))
        try check(try Data(contentsOf: sidecar) == Data("changed".utf8))
        try check([edit, attach, addedMovie].allSatisfy { fm.fileExists(atPath: $0.path) })
        try check(BatchRenameEngine.undo(rename.undoGroups).renamed == 1)
        try check(try Data(contentsOf: peer) == Data("peer.jpg".utf8))

        let camera = try write("GX010123.MP4"), proxy = try write("GL010123.LRV")
        let newVideo = directory.appendingPathComponent("GH010123.MP4")
        let expectedCamera = RawFileSafety.FileIdentity.snapshot([camera, proxy])
        let cameraGroup = try ViewerViewController.renamePhoto(from: camera, to: newVideo, known: [camera], expected: expectedCamera)
        try check(expectedCamera[proxy]?.stillMatches(proxy) == true && RawFileSafety.pathExists(newVideo))
        try check(BatchRenameEngine.undo([cameraGroup]).renamed == 1 && RawFileSafety.pathExists(camera))
        let current = RawFileSafety.FileIdentity.snapshot([camera, proxy])
        try fm.moveItem(at: proxy, to: holding.appendingPathComponent(proxy.lastPathComponent))
        try check((try? ViewerViewController.renamePhoto(from: camera, to: newVideo, known: [camera], expected: current)) == nil)
        try Data().write(to: proxy, options: .atomic)
        try check((try? ViewerViewController.renamePhoto(from: camera, to: newVideo, known: [camera], expected: current)) == nil)
        let onlyVideo = RawFileSafety.FileIdentity.snapshot([camera])
        try check((try? ViewerViewController.renamePhoto(from: camera, to: newVideo, known: [camera], expected: onlyVideo)) == nil)
        let secondGroup = try ViewerViewController.renamePhoto(from: camera, to: newVideo, known: [camera],
                                                               expected: RawFileSafety.FileIdentity.snapshot([camera, proxy]))
        try Data().write(to: proxy, options: .atomic)
        try check(BatchRenameEngine.undo([secondGroup]).failed == 1 && RawFileSafety.pathExists(newVideo))
        let clip = try write("loose.mov"), still = try write("target.heic")
        let destinationMovie = directory.appendingPathComponent("target.mov")
        try check((try? ViewerViewController.renamePhoto(from: clip, to: destinationMovie, known: [clip, still],
                                                         expected: RawFileSafety.FileIdentity.snapshot([clip]))) == nil)
        try check(RawFileSafety.pathExists(clip) && !RawFileSafety.pathExists(destinationMovie))
        let liveGroup = try ["trip.jpg", "trip.mov", "trip.srt"].map(write)
        let group = BatchRenameEngine.execute(items: [ImageItem(url: liveGroup[0])], template: "travel", startSeq: 1)
        try check(group.renamed == 1 && liveGroup.allSatisfy { !RawFileSafety.pathExists($0) })
        let rollback = BatchRenameEngine.undo(group.undoGroups, migrateMark: { _, _ in false })
        try check(rollback.failed == 1 && rollback.undoGroups.count == 1 && liveGroup.allSatisfy { !RawFileSafety.pathExists($0) })
        try check(BatchRenameEngine.undo(rollback.undoGroups).renamed == 1 && liveGroup.allSatisfy(RawFileSafety.pathExists))
        _ = try write("trip.heic")
        let ambiguous = BatchRenameEngine.execute(items: [ImageItem(url: liveGroup[0])], template: "travel", startSeq: 1)
        try check(ambiguous.failed == 1 && liveGroup.allSatisfy(RawFileSafety.pathExists))
    }

    @MainActor
    private static func testRestore(in directory: URL) async throws {
        typealias Viewer = ViewerViewController
        typealias Browser = TrashBrowserWindowController
        let fm = FileManager.default
        let bin = directory.appendingPathComponent("bin"), custom = directory.appendingPathComponent("custom")
        for folder in [bin, custom] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        func entries(_ names: [String]) throws -> [URL: URL] {
            var result: [URL: URL] = [:]
            for name in names {
                let source = bin.appendingPathComponent(name)
                try Data(name.utf8).write(to: source, options: .withoutOverwriting)
                result[directory.appendingPathComponent(name)] = source
            }
            return result
        }
        func save(_ entries: [URL: URL], legacy: Bool = false) {
            Viewer.lastTrash = .init(moved: entries, photo: nil, trashedIdentities: legacy ? nil :
                entries.compactMapValues { RawFileSafety.FileIdentity(at: $0) })
            Viewer.reloadTrashRecord()
        }
        func found(_ original: URL, _ entries: [URL: URL]) -> Browser.Found {
            .init(url: entries[original]!, date: Date(), place: "test", original: original)
        }
        defer { Viewer.lastTrash = nil }
        let redirected = try entries(["redirected.jpg"])
        save(redirected)
        let target = custom.appendingPathComponent("redirected.jpg")
        try Data("occupied".utf8).write(to: target, options: .withoutOverwriting)
        let redirects = redirected.keys.map { found($0, redirected) }
        let redirectedResult = await withCheckedContinuation { continuation in
            Browser.recover(redirects, to: custom) { continuation.resume(returning: $0) }
        }
        guard let actual = redirectedResult.outcome.recovery.destinations.keys.first else { throw Failure.check(#line) }
        try check(redirectedResult.count == 1 && actual != target && actual.deletingLastPathComponent().path == custom.path)
        try check(try Data(contentsOf: target) == Data("occupied".utf8))
        try check(try Data(contentsOf: actual) == Data("redirected.jpg".utf8))
        try check(Viewer.lastTrash == nil && !Trash.busy)
        let previous = try entries(["reused.jpg"])
        let original = directory.appendingPathComponent("reused.jpg")
        let source = previous[original]!
        save(previous)
        let saved = try Data(contentsOf: TrashLedger.fileURL)
        let other = bin.appendingPathComponent("reused 2.jpg")
        for path in [other, source] {
            try Data("different photo".utf8).write(to: path, options: .atomic)
            guard let identity = RawFileSafety.FileIdentity(at: path) else { throw Failure.check(#line) }
            let move = RawFileSafety.FileMove(source: path, destination: original, identity: identity)
            let members = try TrashLedger.restoreMembers(originals: [original], moves: [move])
            try check(members.isEmpty)
            try TrashLedger.reconcileRestore(originals: [original], sources: [path],
                identities: [path: identity], committed: false, recovering: true, originalMoves: [move], ledgerMembers: members)
            try check(try Data(contentsOf: TrashLedger.fileURL) == saved)
        }
        Viewer.lastTrash = nil
        let unrecorded = try entries(["orphan.jpg", "orphan.mov"])
        let rows = unrecorded.values.map { Browser.Found(url: $0, date: Date(), place: "test", original: nil) }
        try check(Browser.moveBack([rows[0]], to: custom) == 0 && unrecorded.values.allSatisfy(RawFileSafety.pathExists))
        try check(Browser.moveBack(rows, to: custom) == 2 && unrecorded.values.allSatisfy { !RawFileSafety.pathExists($0) })

        let rolledBack = try entries(["rolled.jpg", "rolled.mov"])
        let photoSource = bin.appendingPathComponent("rolled.jpg"), locked = bin.appendingPathComponent("rolled.mov")
        save(rolledBack, legacy: true)
        try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        try check(try Viewer.restoreRecentTrash()?.1.restored.isEmpty == true && RawFileSafety.pathExists(photoSource))
        try fm.setAttributes([.immutable: false], ofItemAtPath: locked.path)
        try Data("replacement".utf8).write(to: photoSource, options: .atomic)
        Viewer.reloadTrashRecord()
        try check(try Viewer.restoreRecentTrash()?.1.restored.isEmpty == true && rolledBack.values.allSatisfy(RawFileSafety.pathExists))
        for mode in ["occupied", "missing", "changed"] {
            let mixed = try entries(["\(mode).dng", "\(mode).heic", "\(mode).mov"])
            let movie = directory.appendingPathComponent("\(mode).mov")
            let raw = directory.appendingPathComponent("\(mode).dng")
            save(mixed)
            if mode == "occupied" { try Data().write(to: movie) }
            else if mode == "missing" { try fm.moveItem(at: mixed[movie]!, to: bin.appendingPathComponent("held")) }
            else { try Data().write(to: mixed[movie]!, options: .atomic) }
            try check(try Viewer.restoreRecentTrash()?.1.restored == [raw])
            Viewer.reloadTrashRecord()
            try check(Viewer.lastTrash?.moved.count == 2)
            if mode == "occupied" {
                try fm.removeItem(at: movie)
                try check(try Viewer.restoreRecentTrash()?.1.restored.count == 2)
            }
        }
        for mode in ["original", "custom", "retry"] {
            let pair = try entries(["\(mode).jpg", "\(mode).mov"])
            let jpg = directory.appendingPathComponent("\(mode).jpg"), movie = directory.appendingPathComponent("\(mode).mov")
            save(pair, legacy: true)
            let choice = found(jpg, pair), held = bin.appendingPathComponent("\(mode).held")
            try fm.moveItem(at: pair[movie]!, to: held)
            if mode != "retry" { try Data().write(to: pair[movie]!) }
            try check((mode == "custom" ? Browser.moveBack([choice], to: custom) : Browser.moveBackToOriginals([choice])) == 0)
            try check(RawFileSafety.pathExists(pair[jpg]!) && TrashLedger.load()?.trashedIdentities == nil)
            if mode == "retry" {
                try fm.moveItem(at: held, to: pair[movie]!)
                Viewer.reloadTrashRecord()
                try check(Browser.moveBackToOriginals([found(jpg, pair)]) == 1)
                try check(RawFileSafety.pathExists(movie) && Viewer.lastTrash == nil)
            } else { try check(try Data(contentsOf: pair[movie]!).isEmpty) }
        }
        let video = try entries(["GX010321.MP4", "GX010321.SRT", "GL010321.LRV"])
        let main = directory.appendingPathComponent("GX010321.MP4")
        save(video)
        try Data().write(to: main)
        try check(Browser.moveBackToOriginals([found(main, video)]) == 0)
        try check(video.values.allSatisfy(RawFileSafety.pathExists) && Viewer.lastTrash?.moved == video)
        try fm.removeItem(at: main)
        try check(Browser.moveBackToOriginals([found(main, video)]) == 1 && video.keys.allSatisfy(RawFileSafety.pathExists))

        let still = directory.appendingPathComponent("Case.heic"), movie = directory.appendingPathComponent("case.mov")
        try Data().write(to: still); try Data().write(to: movie)
        if try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            try check(LivePhoto.movie(for: still) == movie)
            let files = Viewer.trashFiles(for: [still])
            let deleted: Trash.Outcome = await withCheckedContinuation { continuation in
                Trash.trash(files, expected: RawFileSafety.FileIdentity.snapshot(files), units: [files]) { continuation.resume(returning: $0) }
            }
            try check(deleted.moved.count == 2)
            Viewer.lastTrash = .init(moved: deleted.moved, photo: still, trashedIdentities: deleted.trashedIdentities)
            Viewer.reloadTrashRecord()
            try check(try Viewer.restoreRecentTrash()?.1.restored == [still, movie])
        }

        let partial = try entries(["free.jpg", "blocked.jpg"])
        try Data().write(to: directory.appendingPathComponent("blocked.jpg"))
        save(partial)
        let ledger = TrashLedger.fileURL, backup = bin.appendingPathComponent("ledger")
        try fm.moveItem(at: ledger, to: backup)
        try fm.createDirectory(at: ledger, withIntermediateDirectories: false)
        try Data().write(to: ledger.appendingPathComponent("occupied"))
        try check(try Viewer.restoreRecentTrash()?.1.restored.count == 1)
        try fm.moveItem(at: ledger, to: bin.appendingPathComponent("fault"))
        try fm.moveItem(at: backup, to: ledger)
        try check(try Viewer.restoreRecentTrash()?.1.restored.isEmpty == true)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: ledger)) as? [String: Any]
        try check((json?["pairs"] as? [[String]])?.count == 1)
    }

    @MainActor
    private static func testGroups(in directory: URL) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        func write(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(name.utf8).write(to: url, options: .withoutOverwriting)
            return url
        }
        func group(_ stem: String) throws -> [URL] {
            try ["jpg", "dng", "xmp"].map { try write("\(stem).\($0)") }
        }
        let valid = try group("valid")
        let unchanged: Trash.Outcome = await withCheckedContinuation { continuation in
            Trash.trash(valid, known: valid, expected: RawFileSafety.FileIdentity.snapshot(valid), units: [valid]) {
                continuation.resume(returning: $0)
            }
        }
        try check(unchanged.moved.isEmpty && unchanged.failed.count == valid.count)

        let changed = try group("changed"), omitted = try group("omitted"), ambiguous = try group("ambiguous")
        let mismatch = try group("mismatch"), missing = try group("missing")
        let other = try write("other.xmp")
        let pair = [try write("pair.jpg"), try write("pair.dng")]
        let added = [try write("added.jpg"), try write("added.dng")]
        let single = [try write("single.jpg"), try write("single.xmp")]
        let shared = [try write("shared.jpg"), try write("shared.jpeg"), try write("shared.xmp")]
        let linked = [try write("linked.jpg"), directory.appendingPathComponent("linked.xmp")]
        try fm.createSymbolicLink(at: linked[1], withDestinationURL: other)
        let known = [valid, changed, omitted, ambiguous, mismatch, missing, pair, added, single, shared, linked, [other]].flatMap { $0 }
        var expected = RawFileSafety.FileIdentity.snapshot(known)
        expected[missing[2]] = nil
        try Data("new".utf8).write(to: changed[2], options: .atomic)
        let newSidecar = try write("added.xmp")
        let secondRaw = try write("ambiguous.nef")
        let mutation = CleanupMutation()
        let groups = ["valid": valid, "changed": changed, "omitted": Array(omitted.prefix(2)),
                      "ambiguous": ambiguous, "mismatch": Array(mismatch.prefix(2)) + [other],
                      "missing": missing, "pair": pair, "added": added, "single": single, "shared": shared, "linked": linked]
        let result: (Set<String>, String?) = await withCheckedContinuation { continuation in
            mutation.trash(groups, known: known, expected: expected) { continuation.resume(returning: ($0, $1)) }
        }
        try check(result.0 == ["valid", "pair", "single"] && result.1 != nil && mutation.canUndo)
        let moved = Set(valid + pair + single)
        try check((known + [newSidecar, secondRaw]).allSatisfy { fm.fileExists(atPath: $0.path) != moved.contains($0) })
        let collision = try write("valid.xmp")
        await withCheckedContinuation { continuation in mutation.undo { _ in continuation.resume() } }
        try check(mutation.canUndo && valid.prefix(2).allSatisfy { !fm.fileExists(atPath: $0.path) })
        try fm.moveItem(at: collision, to: directory.appendingPathComponent("collision"))
        await withCheckedContinuation { continuation in mutation.undo { _ in continuation.resume() } }
        try check(!mutation.canUndo)
        for url in moved { try check(try Data(contentsOf: url) == Data(url.lastPathComponent.utf8)) }

        // Force the second native move to fail after a successful first move.
        let locked = try group("locked")
        try fm.setAttributes([.immutable: true], ofItemAtPath: locked[1].path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked[1].path) }
        let rejected: Set<String> = await withCheckedContinuation { continuation in
            mutation.trash(["locked": locked], known: locked, expected: RawFileSafety.FileIdentity.snapshot(locked)) { ids, _ in
                continuation.resume(returning: ids)
            }
        }
        try check(rejected.isEmpty && !mutation.canUndo && locked.allSatisfy { fm.fileExists(atPath: $0.path) })
    }

    // Simulate a main thread waiting for PhotoKit while the transaction
    // needs a fresh review decision. A stalled review must reject the write.
    @MainActor
    private static func testStalledReview(_ review: @escaping () -> Bool) throws {
        let rejected = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            if !review() { rejected.signal() }
        }
        try check(rejected.wait(timeout: .now() + 5) == .success)
    }

    @MainActor
    private static func testLibrary() async throws {
        let source = Source()
        let mutation = CleanupMutation()
        let item = LibraryImageItem(id: "photo", pixelSize: .zero, modificationDate: nil)
        let album = LibraryAlbum(id: "album", title: "Test", membership: .remove)
        var results: [(Set<String>, String?)] = []
        func submit(_ selection: [LibraryImageItem], current: Bool = true) {
            mutation.delete(selection, source: source, removingFrom: nil, whileCurrent: { current }) {
                results.append(($0, $1))
            }
        }
        source.permission = .denied
        submit([item])
        source.permission = .allowed
        submit([item], current: false)
        submit([item, LibraryImageItem(id: item.id, pixelSize: .zero, modificationDate: .now)])
        try check(source.requests.isEmpty && results.count == 3 && results.allSatisfy { $0.0.isEmpty && $0.1 != nil })
        submit([item, item])
        submit([item])
        try check(source.requests.count == 1 && source.requests[0].0 == [item] && results.count == 4)
        try check(mutation.isBusy && CleanupMutation.busy && !mutation.canUndo)
        try check(AppDelegate.updateBlocker(in: NSApp) != nil)
        try check(AppDelegate().applicationShouldTerminate(NSApp) == .terminateCancel && mutation.isBusy)
        guard let review = source.transactionCheck else { throw Failure.check(#line) }
        try testStalledReview(review)
        source.requests[0].1(.failure(.cancelled))
        try check(results.count == 5 && results.last?.0 == [] && results.last?.1 == nil && !CleanupMutation.busy)
        submit([item])
        source.requests[0].1(.success(()))
        try check(results.count == 5 && mutation.isBusy && source.requests.count == 2)
        source.requests[1].1(.success(()))
        try check(results.count == 6 && results.last?.0 == [item.id] && !mutation.isBusy)

        func remove(current: @escaping () -> Bool) async -> Set<String> {
            await withCheckedContinuation { continuation in
                mutation.delete([item], source: source, removingFrom: album, whileCurrent: current) { ids, _ in
                    continuation.resume(returning: ids)
                }
            }
        }
        var checks = 0
        let stale = await remove { checks += 1; return checks <= 2 }
        try check(stale.isEmpty && source.albumWrites == 0 && !CleanupMutation.busy)
        let removed = await remove { true }
        try check(removed == [item.id] && source.albumWrites == 1 && source.requests.count == 2)
    }

    private final class Source: SystemLibraryProviding, LibraryDeletionProviding, LibraryMembershipAccess {
        var permission = LibraryPermission.allowed
        var deletionProvider: LibraryDeletionProviding? { self }
        var membershipProvider: SystemPhotoLibraryMembership? { SystemPhotoLibraryMembership(access: self) }
        var canEditAlbumMembership: Bool { permission == .allowed }
        var requests: [([LibraryImageItem], (Result<Void, LibraryDeletionError>) -> Void)] = []
        var transactionCheck: (() -> Bool)?
        var albumWrites = 0

        func delete(_ items: [LibraryImageItem], whileCurrent: @escaping () -> Bool,
                    completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
            guard whileCurrent() else { return completion(.failure(.changed)) }
            transactionCheck = whileCurrent
            delete(items, completion: completion)
        }

        func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
            requests.append((items, completion))
        }

        func inspect(_ intent: LibraryMembershipIntent) throws -> LibraryMembershipState {
            guard intent.sourceAlbumID == "album", intent.target.id == "album", intent.action == .remove else {
                throw LibraryMembershipError.stale
            }
            return LibraryMembershipState(targetPath: "Test", capabilities: .remove, assets: intent.selection,
                                          targetMembers: ["photo"], sourceContainsSelection: true)
        }

        func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool) throws -> (() -> Bool)? {
            guard whileCurrent() else { throw LibraryMembershipError.stale }
            albumWrites += 1
            return nil
        }

        func isCurrent(_ item: LibraryImageItem) -> Bool { true }
        func authorize(_ completion: @escaping (LibraryPermission) -> Void) { completion(permission) }
        func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {}
        func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                     resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 { 0 }
        func cancel(_ request: Int32) {}
        func observe(_ changed: @escaping (Set<String>?) -> Void) {}
        func stop() {}
    }
}
#endif
