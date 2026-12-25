import XCTest
import AppKit
import CleanupCore
@testable import Flipic

final class FolderCleanupTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func photo(_ name: String, stars: Int = 0) throws -> URL {
        let url = root.appendingPathComponent(name + ".jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: url)
        if stars > 0 { XCTAssertTrue(Rating.write(stars, to: url, allowsSidecar: false)) }
        return url
    }

    private func scope(_ urls: [URL], picked: Set<URL> = []) -> FolderCleanup.Scope {
        .init(directory: root, generation: 1, visible: urls, known: urls, picked: picked)
    }

    @MainActor func testInfoRequestSlotCancelsProviderAndRejectsLateResult() {
        let slot = InfoRequestSlot()
        let ticket = slot.begin()
        var cancelled = false
        slot.onCancel({ cancelled = true }, for: ticket)

        slot.invalidate()

        XCTAssertTrue(cancelled)
        XCTAssertFalse(slot.finish(ticket))
        XCTAssertFalse(slot.isPending)
    }

    @MainActor func testCloseBeforeFirstBatchReusesCompletedPhotosAndChecksReplacements() async throws {
        let originals = try [photo("a"), photo("b"), photo("c")]
        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .forever)
        let first = CleanupRun(.folder(folder), full: false, index: index)
        first.update = { [weak first] _ in
            if first?.session.checked == 1 { first?.cancel() }
        }
        first.start()
        for _ in 0..<500 where !first.stopped && !first.finished { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(first.analyzed, 1)

        func rescan() async throws -> CleanupRun {
            let scan = CleanupRun(.folder(folder), full: false, index: index)
            scan.start()
            for _ in 0..<500 where !scan.finished { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(scan.finished)
            XCTAssertFalse(scan.indexFailed)
            return scan
        }
        let resumed = try await rescan()
        XCTAssertEqual(resumed.analyzed, 2, "closing the window must save the partial batch")
        XCTAssertEqual(resumed.session.duplicates.values.first?.count, 3)
        let replaced = try XCTUnwrap(first.photos.values.first?.unit?.primary)
        XCTAssertTrue(originals.contains(replaced))
        try FileManager.default.removeItem(at: replaced)
        _ = try photo(replaced.deletingPathExtension().lastPathComponent, stars: 3)
        XCTAssertTrue(folder.open(url: root))
        let changed = try await rescan()
        XCTAssertEqual(changed.analyzed, 1)
        XCTAssertEqual(changed.session.duplicates.values.first?.count, 2)
    }

    @MainActor func testFolderIndexFollowsDirectoryWhileDecisionsFollowPhotos() async throws {
        let first = root.appendingPathComponent("one/photos"), second = root.appendingPathComponent("two/photos")
        for folder in [first, second] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let original = first.appendingPathComponent("same.jpg")
        try FileManager.default.moveItem(at: photo("same"), to: original)
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .forever)
        func scan(_ url: URL) async throws -> CleanupRun {
            let folder = FolderModel()
            XCTAssertTrue(folder.open(url: url))
            let run = CleanupRun(.folder(folder), full: false, index: index)
            run.start()
            for _ in 0..<500 where !run.finished { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(run.finished)
            XCTAssertFalse(run.indexFailed)
            XCTAssertEqual(run.namespace, "files")
            return run
        }
        let initial = try await scan(first)
        XCTAssertEqual(initial.analyzed, 1)
        XCTAssertTrue(try XCTUnwrap(initial.order.first).hasPrefix("files:"))
        try FileManager.default.moveItem(at: original, to: second.appendingPathComponent("same.jpg"))
        let moved = try await scan(second)
        XCTAssertEqual(moved.order, initial.order)
        XCTAssertEqual(moved.analyzed, 1, "same directory name and item count must not share an index")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        let aliasNamespace = await CleanupSource.folderIndexNamespace(alias)
        let directoryNamespace = await CleanupSource.folderIndexNamespace(second)
        XCTAssertNotNil(directoryNamespace)
        XCTAssertEqual(aliasNamespace, directoryNamespace)
        let reopened = try await scan(second)
        XCTAssertEqual(reopened.reused, 1)
    }

    @MainActor func testFolderScanCountExcludesVideos() throws {
        _ = try photo("a")
        _ = try photo("b")
        try Data().write(to: root.appendingPathComponent("clip.mp4"))
        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        let source = CleanupSource.folder(folder)
        XCTAssertEqual(source.count, 3)
        XCTAssertEqual(source.scanCount, 2)
        let run = CleanupRun(source, full: false, index: CleanupIndex(root: nil))
        XCTAssertEqual(run.total, 2)
    }

    @MainActor func testSlowVolumesUseOneCleanupReader() async {
        let original = Volumes.debugForceSlow
        defer { Volumes.debugForceSlow = original }
        Volumes.debugForceSlow = true
        let workers = await CleanupSource.workerCount(for: root)
        XCTAssertEqual(workers, 1)
    }

    func testOnlyEpiczTagsDrivePicksAndCleanup() throws {
        let plain = try photo("plain"), old = try photo("old"), current = try photo("current"), both = try photo("both")
        let otherTags = ["Flipic\n2", "Work\n5", "Green\n2"]
        XCTAssertTrue(Marks.writeTags(otherTags, to: old))
        XCTAssertTrue(Marks.writeTags(["epicz\n2"], to: current))
        XCTAssertTrue(Marks.writeTags(otherTags + ["epicz"], to: both))
        let files = [plain, old, current, both]
        XCTAssertEqual(files.map { Marks.isMarked($0) }, [false, false, true, true])
        XCTAssertEqual(Set(FinderTags.listing(of: both).map(\.name)), ["Flipic", "Work", "Green"])
        XCTAssertEqual(FolderCleanup.scan(scope(files), .unmarked)?.photos, [plain, old])
        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        _ = folder.setMarkedOnly(true)
        XCTAssertEqual(Set(folder.items.map { $0.url.lastPathComponent }), ["current.jpg", "both.jpg"])
        XCTAssertTrue(Marks.set(true, for: old))
        XCTAssertEqual(Marks.readTags(old), otherTags + ["epicz\n2"])
        for url in [old, both] {
            XCTAssertTrue(Marks.set(false, for: url))
            XCTAssertEqual(Marks.readTags(url), otherTags)
        }
    }

    func testFolderCountsAndBatchRatingMetadataKeepProjectionResults() throws {
        let marked = try photo("marked")
        let plain = try photo("plain")
        XCTAssertTrue(Marks.writeTags(["epicz"], to: marked))

        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        XCTAssertEqual(folder.markedCount, 1)
        XCTAssertEqual(folder.matchingCount, folder.allItems.count)

        _ = folder.setMarkedOnly(true)
        XCTAssertEqual(folder.items.map(\.url), [marked])
        XCTAssertEqual(folder.matchingCount, 1)

        let changed = folder.applyRatingMetadata([
            (url: marked, rating: 4, label: .red),
            (url: plain, rating: 2, label: .blue)
        ])
        XCTAssertTrue(changed)
        XCTAssertEqual(folder.markedCount, 1)
        XCTAssertEqual(folder.matchingCount, 1)
        XCTAssertEqual(folder.current?.rating, 4)
        XCTAssertTrue(folder.current?.tagColors.contains(.red) == true)

        _ = folder.setMarkedOnly(false)
        XCTAssertEqual(folder.matchingCount, 2)
        XCTAssertEqual(folder.allItems.first(where: { $0.url == plain })?.rating, 2)
        XCTAssertTrue(folder.allItems.first(where: { $0.url == plain })?.tagColors.contains(.blue) == true)
    }

    func testIndependentRulesAndSelection() throws {
        let plain = try photo("plain"), rated = try photo("rated", stars: 4), marked = try photo("marked")
        XCTAssertTrue(Marks.writeTags(["epicz\n2"], to: marked))
        let all = [plain, rated, marked]
        XCTAssertEqual(FolderCleanup.scan(scope(all), .unmarked)?.photos, [plain, rated])
        XCTAssertEqual(FolderCleanup.scan(scope(all), .unrated)?.photos, [plain, marked])
        XCTAssertNil(FolderCleanup.scan(scope(all, picked: [plain]), .outside))
        let selected = scope(all, picked: [plain, rated])
        XCTAssertEqual(FolderCleanup.scan(selected, .outside)?.photos, [marked])
        XCTAssertEqual(FolderCleanup.scan(selected, .unmarked)?.photos, [])
    }

    func testUnknownHiddenFilteredPairedAndLinkedAreProtected() throws {
        let plain = try photo("plain"), hidden = try photo(".hidden"), filtered = try photo("filtered")
        let broken = root.appendingPathComponent("broken.jpg"), unknown = try photo("badTags")
        try Data([1]).write(to: broken)
        XCTAssertEqual(setxattr(unknown.path, "com.apple.metadata:_kMDItemUserTags", "bad", 3, 0, 0), 0)
        XCTAssertFalse(Marks.set(true, for: unknown))
        XCTAssertNil(Marks.verifiedTags(unknown))
        var urls = [plain, hidden, broken, unknown]
        for ext in ["DNG", "MoV", "XMP", "DOP", "jpg.pp3"] {
            urls.append(try photo(ext))
            try Data().write(to: root.appendingPathComponent(ext + "." + ext))
        }
        let link = root.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: filtered)
        urls.append(link)
        try Data().write(to: root.appendingPathComponent("plain.custom"))
        XCTAssertEqual(FolderCleanup.scan(scope(urls), .unrated)?.photos, [plain])
    }

    func testCancelHandoffAndStaleSources() throws {
        let a = try photo("a"), b = try photo("b"), c = try photo("c")
        let source = scope([a,b,c], picked: [b,c])
        let preview = try XCTUnwrap(FolderCleanup.scan(source, .outside))
        XCTAssertNil(preview.handoff(confirmed: false, current: source))
        let transfer = try XCTUnwrap(preview.handoff(confirmed: true, current: source))
        XCTAssertEqual(transfer.photos, [a])
        XCTAssertEqual(transfer.expected, RawFileSafety.FileIdentity.snapshot([a]))
        XCTAssertNil(preview.handoff(confirmed: true, current: scope([a,b,c], picked: [a,b])))
        XCTAssertNil(preview.handoff(confirmed: true, current: scope([b,c], picked: [b,c])))
        try Data(contentsOf: a).write(to: a, options: .atomic)
        XCTAssertNil(preview.handoff(confirmed: true, current: source))
        let second = try XCTUnwrap(FolderCleanup.scan(source, .outside))
        try Data().write(to: root.appendingPathComponent("a.MOV"))
        XCTAssertNil(second.handoff(confirmed: true, current: source))
        XCTAssertNotNil(RawFileSafety.destructiveBlock(for: [a], leaveSidecars: true, standaloneOnly: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
    }

    func testMetadataChangesAndReopeningSameDirectoryInvalidatePreview() throws {
        let a = try photo("a"), b = try photo("b")
        let source = scope([a, b])
        let preview = try XCTUnwrap(FolderCleanup.scan(source, .unmarked))
        XCTAssertEqual(preview.photos, [a, b])
        let reopened = FolderCleanup.Scope(directory: root, generation: 2, visible: [a, b], known: [a, b], picked: [])
        XCTAssertNil(preview.handoff(confirmed: true, current: reopened))
        XCTAssertTrue(Marks.writeTags(["epicz\n2"], to: b))
        XCTAssertNil(preview.handoff(confirmed: true, current: source))
        let unrated = try XCTUnwrap(FolderCleanup.scan(source, .unrated))
        XCTAssertTrue(Rating.write(3, to: a, allowsSidecar: false))
        XCTAssertNil(unrated.handoff(confirmed: true, current: source))
        XCTAssertEqual(FolderCleanup.scan(source, .unrated)?.photos, [b])
    }
}
