#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
import os
import PhotoKitProtocolCore
import SQLite3
import XCTest
@testable import Flipic

@MainActor final class CleanupPipelineTests: XCTestCase {
    private let stamp = Date(timeIntervalSince1970: 42)

    private func waitUntil(_ ready: () -> Bool, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !ready() {
            if Date() >= deadline { throw CocoaError(.userCancelled) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    private func fixture() throws -> (URL, CleanupIndex) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .sevenDays,
                                 trash: { try FileManager.default.removeItem(at: $0) })
        return (root, index)
    }

    private func provider() throws -> SearchFakeLibrary {
        let library = SearchFakeLibrary()
        library.cleanupNamespace = "fixture"
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for i in 0..<bitmap.bytesPerPlane { bitmap.bitmapData?[i] = UInt8(truncatingIfNeeded: i * 17) }
        library.analysisResult = .image(try XCTUnwrap(bitmap.cgImage), final: true)
        return library
    }

    private func scan(_ provider: SearchFakeLibrary, _ assets: LibraryAssets, index: CleanupIndex,
                      full: Bool = false) async throws -> CleanupRun {
        let run = CleanupRun(.photos(provider, assets, "Test", nil, false), full: full, index: index)
        run.start()
        try await waitUntil({ run.finished }, timeout: 30)
        XCTAssertFalse(run.indexFailed)
        return run
    }

    private func history(_ token: UInt8, changes: Set<String>? = [], scope: String = "all") -> CleanupHistory {
        CleanupHistory(scope: scope, libraryIdentifier: "fixture", token: Data([token]),
                       changes: { old in old == Data([token]) ? [] : changes }, isCurrent: { true })
    }

    private func deletion(_ ids: Set<String>) -> CleanupHistory {
        CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(deleted: ids)
        }, isCurrent: { true })
    }

    private func assertEquivalent(_ run: CleanupRun, _ fresh: CleanupRun) throws {
        XCTAssertEqual(run.order, fresh.order)
        XCTAssertEqual(run.photos.mapValues(\.key), fresh.photos.mapValues(\.key))
        XCTAssertEqual(run.session.duplicates, fresh.session.duplicates)
        XCTAssertEqual(run.missing, fresh.missing)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(run.matches), try encoder.encode(fresh.matches))
        let decisions = try CleanupDecisions(directory: nil)
        for section in CleanupSection.allCases {
            let actual = CleanupReviewState.rows(section, run: run, decisions: decisions)
            let expected = CleanupReviewState.rows(section, run: fresh, decisions: decisions)
            XCTAssertEqual(actual.map(\.ids), expected.map(\.ids))
            XCTAssertEqual(actual.map(\.keeper), expected.map(\.keeper))
            XCTAssertEqual(actual.map(\.keeperReasons), expected.map(\.keeperReasons))
            XCTAssertEqual(actual.map(\.keeperVotes), expected.map(\.keeperVotes))
        }
        func warnings(_ scan: CleanupRun) -> [Bool] {
            let groups = Array(scan.session.duplicates.values) + scan.matches.map { [$0.a, $0.b] }
            let items = scan.order.compactMap { scan.photos[$0]?.key }.map { CleanupDeletionItem(key: $0, verified: !scan.missing.contains($0.id)) }
            return (0...items.count).map { count in
                CleanupDeletionPlan(items: items, groups: groups.map { ids in Set(ids.compactMap { scan.photos[$0]?.key }) },
                    requested: Set(items.prefix(count).map(\.key)), decisions: decisions, mode: .manual).requiresConfirmation
            }
        }
        XCTAssertEqual(warnings(run), warnings(fresh))
    }

    func testTypedDeletionMatchesCleanScanAndReopenAcrossBurstBoundary() async throws {
        let library = try provider()
        library.identity = { item in
            let digest = SHA256.hash(data: Data((item.id == "copy" ? "A" : item.id).utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let items = zip(["A", "copy", "B", "C"], [0.0, 0, 30, 60]).map { id, offset in
            LibraryImageItem(id: id, pixelSize: CGSize(width: 80, height: 60), modificationDate: stamp,
                             captureDate: stamp.addingTimeInterval(offset))
        }
        for removed: Set<String> in [["copy"], ["A"], ["B"], Set(items.map(\.id))] {
            let (_, index) = try fixture()
            _ = try await scan(library, OrderedAssets(items, history(1)), index: index)
            let assets = OrderedAssets(items.filter { !removed.contains($0.id) }, deletion(removed))
            let delta = try await scan(library, assets, index: index)
            XCTAssertEqual(delta.refreshedCount, removed.count)
            XCTAssertTrue(delta.snapshotPersisted)
            XCTAssertTrue(assets.lookups.isEmpty)
            let reopened = try await scan(library, assets, index: index)
            XCTAssertTrue(assets.reads.isEmpty)
            let fresh = try await scan(library, assets, index: fixture().1)
            try assertEquivalent(delta, fresh)
            try assertEquivalent(reopened, fresh)
        }
    }

    func testRestoredIdentifierAndUnchangedCountRequireReadingTheNewAsset() async throws {
        let library = try provider()
        let old = LibraryImageItem(id: "same", pixelSize: CGSize(width: 80, height: 60), modificationDate: stamp)
        let new = LibraryImageItem(id: "same", pixelSize: old.pixelSize, modificationDate: stamp.addingTimeInterval(1))
        for changes in [CleanupDelta(inserted: ["same"], deleted: ["same"]), CleanupDelta(deleted: ["same"])] {
            let (_, index) = try fixture()
            _ = try await scan(library, OrderedAssets([old], history(1)), index: index)
            let next = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]),
                                      delta: { _ in changes }, isCurrent: { true })
            let assets = OrderedAssets([new], next)
            let delta = try await scan(library, assets, index: index)
            XCTAssertEqual(assets.reads, ["same"])
            let fresh = try await scan(library, assets, index: fixture().1)
            try assertEquivalent(delta, fresh)
        }
    }

    func testDeletingMiddleOfThirtySecondChainDropsBothEdges() async throws {
        let library = try provider()
        guard case .image(let image, _) = library.analysisResult else { return XCTFail("missing fixture") }
        var features = await CleanupFeatures.analyze(image)
        features.signature = nil // Only the burst window can supply a candidate.
        let items = (0..<3).map { i in
            LibraryImageItem(id: String(i), pixelSize: CGSize(width: 80 + i, height: 60), modificationDate: stamp,
                             captureDate: stamp.addingTimeInterval(Double(i) * 30))
        }
        func run(_ assets: OrderedAssets, _ index: CleanupIndex) async throws -> CleanupRun {
            let scan = CleanupRun(.photos(library, assets, "All", nil, false), full: false, index: index)
            scan.debugScaleFeatures = features
            scan.start()
            try await waitUntil { scan.finished }
            XCTAssertTrue(scan.snapshotPersisted)
            return scan
        }
        let (_, index) = try fixture()
        let seed = try await run(OrderedAssets(items, history(1)), index)
        XCTAssertEqual(seed.matches.map { [$0.a, $0.b] }, [["photos:fixture:0", "photos:fixture:1"], ["photos:fixture:1", "photos:fixture:2"]])
        let assets = OrderedAssets([items[0], items[2]], deletion(["1"]))
        let delta = try await run(assets, index)
        let reopened = try await run(assets, index)
        XCTAssertTrue(assets.reads.isEmpty)
        let fresh = try await run(assets, fixture().1)
        XCTAssertTrue(fresh.matches.isEmpty)
        try assertEquivalent(delta, fresh)
        try assertEquivalent(reopened, fresh)
    }

    func testPureDeletionStillRetriesMissingDigestsForSurvivors() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let initial = FakeAssets(count: 3, modificationDate: stamp)
        initial.cleanupHistory = history(1)
        let seed = try await scan(library, initial, index: index)
        XCTAssertEqual(seed.missing.count, 3)
        var reads = Set<String>()
        library.identity = { item in
            reads.insert(item.id)
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: SHA256.hash(data: Data()))])
        }
        let assets = FakeAssets(count: 2, modificationDate: stamp)
        assets.cleanupHistory = deletion(["2"])
        let delta = try await scan(library, assets, index: index)
        XCTAssertEqual(reads, ["0", "1"])
        XCTAssertTrue(delta.missing.isEmpty)
        let fresh = try await scan(library, assets, index: fixture().1)
        try assertEquivalent(delta, fresh)
    }

    func testSnapshotWriteFailurePreservesSinglePhotoCacheForRecovery() async throws {
        let (root, index) = try fixture()
        let ticket = await index.begin(namespace: "photos:fixture")
        XCTAssertTrue(ticket.persistent)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(root.appendingPathComponent("index/index.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER block_snapshot BEFORE INSERT ON snapshots
            BEGIN SELECT RAISE(ABORT, 'synthetic snapshot failure'); END;
            """, nil, nil, nil), SQLITE_OK)
        let library = try provider()
        let assets = FakeAssets(count: 2, modificationDate: stamp)
        assets.cleanupHistory = history(1)
        let first = CleanupRun(.photos(library, assets, "All", nil, false), full: false, index: index)
        first.start()
        try await waitUntil { first.finished }
        XCTAssertTrue(first.indexFailed)
        let missing = try await index.snapshot(ticket: ticket)
        XCTAssertNil(missing)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER block_snapshot", nil, nil, nil), SQLITE_OK)
        let retry = try await scan(library, assets, index: index)
        XCTAssertEqual(retry.reused, 2)
        XCTAssertEqual(retry.analyzed, 0)
        XCTAssertEqual(retry.restored, 0)
        let saved = try await index.snapshot(ticket: ticket)
        XCTAssertEqual(saved?.token, Data([1]))
        await index.end(ticket)
    }

    func testIncrementalProgressUsesCurrentPassInsteadOfRestoredCount() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let first = FakeAssets(count: 4, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)
        let photos = FakeAssets(count: 6, modificationDate: stamp)
        let video = LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 4))
        let assets = OrderedAssets((0..<6).map { photos.item(at: $0) } + [video],
                                   history(2, changes: ["4", "5", "v"]))
        let source = CleanupSource.photos(library, assets, "Test", nil, false)
        let run = CleanupRun(source, full: false, index: index)
        _ = NSApplication.shared
        let parent = NSWindow()
        let controller = CleanupWindowController(parent: parent, source: source) { _ in }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let controls = views(try XCTUnwrap(controller.window?.contentView))
        let label = try XCTUnwrap(controls.first { $0.identifier?.rawValue == "cleanup.scanProgress" } as? NSTextField)
        let bar = try XCTUnwrap(controls.compactMap { $0 as? NSProgressIndicator }.first { $0.style == .bar })
        var passes = [CleanupRun.SyncProgress]()
        XCTAssertEqual(controller.debugScopeText, "Test (6)")
        run.update = { [weak run] _ in
            guard let run else { return }
            controller.updateProgress(run)
            XCTAssertEqual(controller.debugScopeText, "Test (6)")
            guard let pass = run.syncProgress else { return }
            passes.append(pass)
            XCTAssertTrue(label.stringValue.contains(pass.text))
            XCTAssertEqual(bar.isIndeterminate, pass.total == 0)
            if pass.total > 0 {
                XCTAssertEqual(bar.maxValue, Double(pass.total))
                XCTAssertEqual(bar.doubleValue, Double(pass.completed))
            }
            if pass.phase == .syncVisual, pass.completed == 0 {
                run.paused = true
                controller.updateProgress(run)
                XCTAssertTrue(label.stringValue.contains(cleanupText("paused")))
                XCTAssertTrue(label.stringValue.contains(pass.text))
                for (width, appearance) in [(640, NSAppearance.Name.aqua), (1040, .darkAqua)] {
                    controller.window?.appearance = NSAppearance(named: appearance)
                    controller.window?.setContentSize(NSSize(width: width, height: 620))
                    controller.window?.contentView?.layoutSubtreeIfNeeded()
                    let prefix = "\(cleanupText("paused")) · \(pass.text)" as NSString
                    XCTAssertGreaterThanOrEqual(label.bounds.width, prefix.size(withAttributes: [.font: label.font!]).width)
                }
                run.paused = false
            }
        }
        run.start()
        await run.waitForCompletion()
        XCTAssertTrue(run.finished)
        XCTAssertNil(run.syncProgress)
        XCTAssertFalse(bar.isIndeterminate)
        XCTAssertEqual(passes.first?.phase, .syncChanges)
        XCTAssertEqual(passes.first?.total, 3)
        XCTAssertEqual(run.session.skippedVideos, 1)
        XCTAssertEqual(assets.reads, ["4", "5", "v"])
        XCTAssertTrue(passes.contains { $0.phase == .syncPreparing })
        let visual = passes.filter { $0.phase == .syncVisual }
        XCTAssertEqual(visual.first?.completed, 0)
        XCTAssertEqual(visual.last?.completed, visual.first?.total)
        XCTAssertEqual(passes.last?.phase, .syncSaving)
    }

    func testSnapshotFallbackKeepsPhotoCountStableWithVideos() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let first = FakeAssets(count: 3, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)
        let photos = FakeAssets(count: 5, modificationDate: stamp)
        let video = LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 4))
        let items = (0..<5).map { photos.item(at: $0) } + [video]
        let base = OrderedAssets(items, history(2, changes: ["3", "4", "v"]))
        let assets = MismatchedAssets(base: base)
        let source = CleanupSource.photos(library, assets, "Test", nil, false)
        let run = CleanupRun(source, full: false, index: index)
        _ = NSApplication.shared
        let parent = NSWindow()
        let controller = CleanupWindowController(parent: parent, source: source) { _ in }
        var sawPreview = false
        var sawFallbackReset = false
        XCTAssertEqual(controller.debugScopeText, "Test (5)")
        run.update = { [weak run] _ in
            guard let run else { return }
            controller.updateProgress(run)
            XCTAssertEqual(run.total, 5)
            XCTAssertEqual(controller.debugScopeText, "Test (5)")
            if run.restoring { sawPreview = true }
            if sawPreview && run.enumerating && run.completed == 0 { sawFallbackReset = true }
        }
        run.start()
        await run.waitForCompletion()
        XCTAssertTrue(run.finished)
        XCTAssertTrue(sawPreview)
        XCTAssertTrue(sawFallbackReset)
        XCTAssertTrue(run.enumerating)
        XCTAssertEqual(run.total, 5)
        XCTAssertEqual(run.completed, 5)
        XCTAssertEqual(run.session.skippedVideos, 1)
        XCTAssertEqual(controller.debugScopeText, "Test (5)")
    }

    func testFilteredAndSearchAssetsCachePhotoCountWithoutExtraReads() throws {
        let items = [
            LibraryImageItem(id: "0", pixelSize: CGSize(width: 100, height: 100), modificationDate: stamp, nativeRating: 3),
            LibraryImageItem(id: "1", pixelSize: CGSize(width: 100, height: 100), modificationDate: stamp),
            LibraryImageItem(id: "2", pixelSize: CGSize(width: 100, height: 100), modificationDate: stamp, nativeRating: 4),
            LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 4), nativeRating: 5),
        ]
        let base = OrderedAssets(items, history(1))
        let filtered = try XCTUnwrap(LibraryFilteredAssets(base: base, filter: .init(minRating: 1), state: .init()))
        let readsAfterInit = base.reads.count
        XCTAssertEqual(filtered.count, 3)
        XCTAssertEqual(filtered.photoCount, 2)
        XCTAssertEqual(base.reads.count, readsAfterInit)

        let search = LibrarySearchFilter([items[0], items[3], items[2]])
        XCTAssertEqual(search.count, 3)
        XCTAssertEqual(search.photoCount, 2)
    }

    func testUnchangedPhotosDoNotWalkAssetsAfterReopen() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let assets = FakeAssets(count: 64, modificationDate: stamp)
        assets.cleanupHistory = history(1)
        let digest = SHA256.hash(data: Data("original".utf8))
        var originals = 0
        library.identity = { _ in
            originals += 1
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let start = Date()
        let first = try await scan(library, assets, index: index)
        let cold = Date().timeIntervalSince(start)
        let baseline = assets.reads
        library.requests.removeAll()
        let cached = FakeAssets(count: 64, modificationDate: stamp)
        let cachedStart = Date()
        _ = try await scan(library, cached, index: index)
        let replay = Date().timeIntervalSince(cachedStart)
        let hotStart = Date()
        let candidates = library.cleanupReads.count, names = library.analysisNames.count, hashes = originals
        let reopened = try await scan(library, assets, index: index)
        print("Cleanup reopen count=64 cold=\(cold) replay=\(replay) hot=\(Date().timeIntervalSince(hotStart)) reads=\(assets.reads - baseline) replayReads=\(cached.reads) candidates=\(library.cleanupReads.count - candidates) names=\(library.analysisNames.count - names) hashes=\(originals - hashes) images=\(library.requests.count)")
        XCTAssertEqual(library.cleanupReads.count, candidates)
        XCTAssertEqual(library.analysisNames.count, names)
        XCTAssertEqual(originals, hashes)
        XCTAssertEqual(reopened.order, first.order)
        XCTAssertEqual(reopened.session.duplicates, first.session.duplicates)
        XCTAssertEqual(reopened.analyzed, 0)
        XCTAssertEqual(reopened.restored, 64)
        XCTAssertEqual(reopened.reused, 0, "restoring saved groups must not report per-photo cache lookups")
        XCTAssertTrue(library.requests.isEmpty)
        XCTAssertEqual(assets.reads - baseline, 0)
    }

    func testRepresentativeDeletionAndSameCountReplacementMatchFreshResults() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        library.identity = { item in
            let digest = SHA256.hash(data: Data(String(Int(item.id)! / 3).utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let first = FakeAssets(count: 10, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)
        for (token, offset, changes) in [(2, 1, ["0"]), (3, 2, ["1", "10"])] {
            let assets = FakeAssets(count: 9, offset: offset, modificationDate: stamp)
            assets.cleanupHistory = history(UInt8(token), changes: Set(changes))
            let before = library.cleanupReads.count
            let delta = try await scan(library, assets, index: index)
            XCTAssertEqual(assets.reads, token == 2 ? 0 : 1)
            XCTAssertEqual(library.cleanupReads.count - before, assets.reads)
            XCTAssertEqual(delta.analyzed, token == 2 ? 0 : 1)
            let fresh = try await scan(library, assets, index: fixture().1)
            XCTAssertEqual(delta.session.duplicates, fresh.session.duplicates)
            XCTAssertEqual(delta.order, fresh.order)
            XCTAssertEqual(delta.missing, fresh.missing)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(delta.matches), try encoder.encode(fresh.matches))
        }
    }

    func testHistoryGapOrSortChangeRebuildsUsingCachedFeatures() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let assets = FakeAssets(count: 3, modificationDate: stamp)
        assets.cleanupHistory = history(1)
        _ = try await scan(library, assets, index: index)
        for next in [history(2, changes: nil), history(3, scope: "reversed")] {
            let before = assets.reads
            assets.cleanupHistory = next
            let run = try await scan(library, assets, index: index)
            XCTAssertEqual(assets.reads - before, 3)
            XCTAssertEqual(run.analyzed, 0)
        }
    }

    func testFullVerificationSupersedesSavedGroupsEvenWhenTokenDidNotChange() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let items = FakeAssets(count: 2, modificationDate: stamp)
        items.cleanupHistory = history(1)
        var second: String? = "a"
        library.identity = { asset in
            guard let value = asset.id == "0" ? "a" : second else { return nil }
            let digest = SHA256.hash(data: Data(value.utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let original = try await scan(library, items, index: index)
        XCTAssertEqual(original.session.duplicates.count, 1)
        for value in ["b", nil, "a"] {
            second = value
            let verified = try await scan(library, items, index: index, full: true)
            let restored = try await scan(library, items, index: index)
            XCTAssertEqual(restored.session.duplicates, verified.session.duplicates)
            XCTAssertEqual(restored.missing, verified.missing)
        }
        let reads = items.reads
        let warm = try await scan(library, items, index: index)
        XCTAssertEqual(warm.session.duplicates.count, 1)
        XCTAssertEqual(items.reads, reads)
    }

    func testUnavailablePreviewRecoversWithoutAChangeToken() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let items = FakeAssets(count: 1, modificationDate: stamp)
        items.cleanupHistory = history(1)
        let image = library.analysisResult
        library.analysisResult = .cloud
        let unavailable = try await scan(library, items, index: index)
        XCTAssertEqual(unavailable.missing.count, 1)
        library.analysisResult = image
        let restored = try await scan(library, items, index: index)
        XCTAssertEqual(restored.analyzed, 1)
        XCTAssertTrue(restored.missing.isEmpty)
        let reads = items.reads
        _ = try await scan(library, items, index: index)
        XCTAssertEqual(items.reads, reads)
    }

    func testEqualDatesUseStableRepresentativesAcrossFetchOrders() async throws {
        let library = try provider()
        library.identity = { _ in
            let digest = SHA256.hash(data: Data("same".utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        func photo(_ id: String) -> LibraryImageItem {
            .init(id: id, pixelSize: CGSize(width: 80, height: 60), modificationDate: stamp, captureDate: stamp)
        }
        let video = LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 1), captureDate: stamp)
        for reversed in [false, true] {
            let (_, index) = try fixture()
            let scope = "all:captureDate:" + (reversed ? "reverse" : "forward")
            var first = history(1, scope: scope)
            var next = history(2, changes: ["Z", "C"], scope: scope)
            first.dateSort = .init(key: .captureDate, reversed: reversed)
            next.dateSort = first.dateSort
            let before = OrderedAssets([photo("Z"), video, photo("B"), photo("A")], first)
            _ = try await scan(library, before, index: index)
            let final = OrderedAssets([photo("A"), photo("C"), photo("B"), video], next)
            let delta = try await scan(library, final, index: index)
            XCTAssertEqual(final.reads, ["C"])
            let fresh = try await scan(library, final, index: fixture().1)
            XCTAssertEqual(delta.order, fresh.order)
            XCTAssertEqual(delta.session.duplicates, fresh.session.duplicates)
            XCTAssertEqual(delta.order.first, reversed ? "photos:fixture:C" : "photos:fixture:A")
            XCTAssertEqual(delta.session.skippedVideos, 1)
        }
    }

    func testLibraryOrderRecomputesPairsWhenRemovingASeparatorJoinsDateTies() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        // X duplicates B, so removing it alone does not change the set of representatives.
        library.identity = { item in
            let digest = SHA256.hash(data: Data((item.id == "X" ? "B" : item.id).utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        func photo(_ id: String, _ date: Date) -> LibraryImageItem {
            .init(id: id, pixelSize: CGSize(width: 80, height: 60), modificationDate: stamp, captureDate: date)
        }
        let b = photo("B", stamp), x = photo("X", stamp.addingTimeInterval(120)), a = photo("A", stamp)
        var first = history(1), next = deletion(["X"])
        first.dateSort = .init(key: .libraryOrder, reversed: false)
        next.dateSort = first.dateSort
        let original = try await scan(library, OrderedAssets([b, x, a], first), index: index)
        XCTAssertEqual(original.order, ["photos:fixture:B", "photos:fixture:X", "photos:fixture:A"])
        let final = OrderedAssets([b, a], next)
        let delta = try await scan(library, final, index: index)
        XCTAssertTrue(final.reads.isEmpty)
        XCTAssertEqual(delta.analyzed, 0)
        let fresh = try await scan(library, final, index: fixture().1)
        XCTAssertEqual(fresh.order, ["photos:fixture:A", "photos:fixture:B"])
        try assertEquivalent(delta, fresh)
        XCTAssertEqual(delta.order, fresh.order)
        XCTAssertEqual(fresh.matches.count, 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(delta.matches), try encoder.encode(fresh.matches))
    }

    private final class OrderedAssets: LibraryAssets {
        var photoCount: Int { items.filter { !$0.isVideo }.count }
        let items: [LibraryImageItem]
        let cleanupHistory: CleanupHistory?
        private(set) var reads = [String]()
        var count: Int { items.count }
        init(_ items: [LibraryImageItem], _ history: CleanupHistory) {
            self.items = items
            cleanupHistory = history
        }
        func item(at index: Int) -> LibraryImageItem {
            reads.append(items[index].id)
            return items[index]
        }
        private(set) var lookups = [String]()
        func index(of id: String) -> Int? {
            lookups.append(id)
            return items.firstIndex { $0.id == id }
        }
    }

    private struct MismatchedAssets: LibraryAssets {
        let base: OrderedAssets
        var count: Int { base.count }
        var photoCount: Int { base.photoCount }
        var cleanupHistory: CleanupHistory? { base.cleanupHistory }
        func item(at index: Int) -> LibraryImageItem { base.item(at: index) }
        func index(of id: String) -> Int? {
            base.index(of: id == "3" ? "4" : id == "4" ? "3" : id)
        }
    }

    func testReorderEditsVideoAndNewCandidateMatchCleanScan() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        library.identity = { item in
            let digest = SHA256.hash(data: Data(item.id.utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        func item(_ id: String, _ time: Double, edited: Bool = false, favorite: Bool = false) -> LibraryImageItem {
            .init(id: id, pixelSize: CGSize(width: 1024, height: 768), modificationDate: edited ? stamp.addingTimeInterval(1) : stamp,
                  hasAdjustments: edited, isFavorite: favorite, captureDate: stamp.addingTimeInterval(time))
        }
        let video = LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 4))
        let first = OrderedAssets([item("A", 100), video, item("B", 90), item("C", 70), item("D", 0)], history(1))
        _ = try await scan(library, first, index: index)
        let final = OrderedAssets([item("A", 100), item("E", 92), item("B", 90, favorite: true), item("D", 0), item("C", -10, edited: true)],
                                  history(2, changes: ["v", "E", "B", "C"]))
        let result = try await scan(library, final, index: index)
        XCTAssertEqual(final.reads, ["E", "B", "C"])
        XCTAssertEqual(result.analyzed, 2)
        XCTAssertEqual(result.session.skippedVideos, 0)
        let clean = try await scan(library, final, index: fixture().1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(result.matches), try encoder.encode(clean.matches))
        XCTAssertEqual(result.order, clean.order)
        XCTAssertEqual(result.photos.mapValues(\.key), clean.photos.mapValues(\.key))
        XCTAssertEqual(result.session.duplicates, clean.session.duplicates)
    }

    func testHistoryBecomingStaleCannotAuthorizeOrReplacePreviousSnapshot() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let first = FakeAssets(count: 1, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)
        let next = FakeAssets(count: 2, modificationDate: stamp)
        let current = OSAllocatedUnfairLock(initialState: true)
        next.cleanupHistory = .init(scope: "all", libraryIdentifier: "fixture", token: Data([2]), changes: { _ in ["1"] },
                                    isCurrent: { current.withLock { $0 } })
        let run = CleanupRun(.photos(library, next, "Test", nil, false), full: false, index: index)
        var preview = false
        run.update = { [weak run] _ in
            guard let run, run.restoring, !run.stopped, !preview else { return }
            XCTAssertFalse(run.finished)
            preview = true
            current.withLock { $0 = false }
        }
        run.start()
        try await waitUntil { run.stopped || run.finished }
        XCTAssertTrue(preview)
        XCTAssertFalse(run.finished)
        XCTAssertFalse(run.canResume)
        let ticket = await index.begin(namespace: "photos:fixture")
        let saved = try await index.snapshot(ticket: ticket)
        XCTAssertEqual(saved?.token, Data([1]))
        await index.end(ticket)
    }

    func testCancelledDeltaKeepsLastCompletedResultAcrossIndexReopen() async throws {
        let library = try provider()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("index")
        let assets = FakeAssets(count: 1, modificationDate: stamp)
        assets.cleanupHistory = history(1)
        weak var originalIndex: CleanupIndex?
        func seed() async throws {
            let index = CleanupIndex(root: url, retention: .forever)
            originalIndex = index
            _ = try await scan(library, assets, index: index)
        }
        try await seed()
        // The window can display finished results before the final checkpoint ends.
        // A relaunch must wait for the first index to release its process lock.
        try await waitUntil { originalIndex == nil }
        let index = CleanupIndex(root: url, retention: .forever)
        let next = FakeAssets(count: 2, modificationDate: stamp)
        next.cleanupHistory = history(2, changes: ["1"])
        let run = CleanupRun(.photos(library, next, "Test", nil, false), full: false, index: index)
        let image = library.analysisResult
        library.analysisResult = nil
        library.requests.removeAll()
        run.start()
        try await waitUntil { !library.requests.isEmpty }
        XCTAssertTrue(run.restoring)
        XCTAssertEqual(library.requests.map(\.asset), ["1"])
        run.cancel()
        XCTAssertNil(run.syncProgress)
        try await waitUntil { !library.cancelled.isEmpty }
        XCTAssertFalse(run.finished)
        library.analysisResult = image
        let before = assets.reads
        let reopened = try await scan(library, assets, index: index)
        XCTAssertEqual(reopened.refreshedCount, 0)
        XCTAssertEqual(assets.reads, before)
        XCTAssertEqual(reopened.order, ["photos:fixture:0"])
    }

    func testKeptRowsShowEachProtectedPhotoOnceInScanOrder() async throws {
        let library = try provider()
        let run = try await scan(library, FakeAssets(count: 7, modificationDate: stamp), index: CleanupIndex(root: nil))
        let keys = try run.order.map { try XCTUnwrap(run.photos[$0]?.key) }
        guard keys.count == 7 else { return XCTFail("Expected seven scanned photos") }
        let decisions = try CleanupDecisions(directory: nil)
        try decisions.retain([keys[4]])
        try decisions.setDecision(.keepBoth, among: [keys[5], keys[3], keys[1]])
        try decisions.setDecision(.keepBoth, between: keys[3], and: keys[4])
        try decisions.setLocked(true, for: CleanupKey(id: keys[2].id, version: keys[2].version + "-old"))
        try decisions.setLocked(true, for: keys[5])
        try decisions.retain([CleanupKey(id: keys[0].id, version: keys[0].version + "-old")])
        try decisions.retain([CleanupKey(id: "photos:fixture:outside-scope", version: "1")])
        try decisions.setStaged(true, for: [keys[6]])

        let expected = keys[1...5].map(\.id)
        let kept = CleanupReviewState.rows(.kept, run: run, decisions: decisions)
        XCTAssertTrue(CleanupSection.kept.flat)
        XCTAssertEqual(kept.map(\.id), expected)
        XCTAssertEqual(kept.map(\.ids), expected.map { [$0] })
    }

    func testSavedLegacyDecisionsLeaveExactDuplicatesToReview() async throws {
        let (root, index) = try fixture()
        let library = try provider()
        let digest = SHA256.hash(data: Data("identical originals".utf8))
        library.identity = { _ in LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)]) }
        let run = try await scan(library, FakeAssets(count: 3, modificationDate: stamp), index: index)
        let keys = try run.order.map { try XCTUnwrap(run.photos[$0]?.key) }
        guard keys.count == 3 else { return XCTFail("Expected a scan of three identical photos") }
        let directory = root.appendingPathComponent("decisions")
        do {
            let legacy = try CleanupDecisions(directory: directory)
            try legacy.setDecision(.later, between: keys[0], and: keys[1])
            try legacy.setDecision(.notSimilar, between: keys[0], and: keys[2])
            try legacy.setDecision(.completed, between: keys[1], and: keys[2])
        }
        let reopened = try CleanupDecisions(directory: directory)
        XCTAssertEqual(Set(reopened.history.map(\.kind)), [.later, .notSimilar, .completed])
        func groups() -> Set<Set<String>> {
            Set(CleanupReviewState.rows(.duplicate, run: run, decisions: reopened).map { Set($0.ids) })
        }
        XCTAssertEqual(groups(), [Set(run.order)])
        try reopened.retain([keys[0], keys[1]])
        XCTAssertEqual(groups(), [[keys[0].id, keys[2].id], [keys[1].id, keys[2].id]])
    }

    func testLargeSavedResultDeletesSixWithoutReadingSurvivors() async throws {
        // Seed a completed scan rather than benchmarking Vision on identical images.
        let scale = ProcessInfo.processInfo.environment["EPICZ_CLEANUP_SCALE"] == "1"
        let count = scale ? 41_103 : 2_003
        let (_, index) = try fixture()
        let library = try provider()
        let prefix = "photos:fixture:"
        let initial = FakeAssets(count: count, modificationDate: stamp)
        let old = history(1)
        let ticket = await index.begin(namespace: "photos:fixture")
        let scope = "cleanup-1/\(CleanupScanner.metricsVersion)/\(CleanupScanner.printRevision)/\(old.scope)"
        guard case .image(let image, _) = library.analysisResult else { return XCTFail("missing fixture") }
        let features = await CleanupFeatures.analyze(image)
        var saved = CleanupSavedLibrary()
        // Six redundant copies at the end match the first six photos across
        // batch boundaries. Removing them keeps all visual representatives.
        for i in Array(6..<count) + Array(0..<6) {
            let asset = initial.item(at: i), id = prefix + asset.id
            let group = String(i < 6 ? i + 6 : i)
            let photo = CleanupPhoto(key: .init(id: id, version: "stable"), file: nil, unit: nil, asset: asset,
                                     name: asset.id, pixels: asset.pixelSize, date: nil, digest: i < 12 ? group : nil)
            saved.ids.append(id)
            saved.entries[id] = .init(photo, asset: asset, bucket: group, features: features)
        }
        let original = await saved.project()
        XCTAssertEqual(original.session.duplicates.count, 6)
        let snapshot = CleanupSnapshot(scope: scope, token: old.token, contents: try await saved.encoded())
        let inserted = try await index.publish(snapshot, replacing: nil, ticket: ticket)
        XCTAssertTrue(inserted)
        await index.end(ticket)
        let removed = Set((0..<6).map(String.init))
        let assets = FakeAssets(count: count - 6, offset: 6, modificationDate: stamp)
        assets.cleanupHistory = deletion(removed)
        let start = Date()
        let run = CleanupRun(.photos(library, assets, "Test", nil, false), full: false, index: index)
        var events = [String]()
        run.debugEvent = { events.append($0) }
        var preview: TimeInterval?
        run.update = { [weak run] _ in
            if run?.restoring == true, preview == nil { preview = Date().timeIntervalSince(start) }
        }
        run.start()
        try await waitUntil({ run.finished }, timeout: 60)
        let syncTime = Date().timeIntervalSince(start)
        XCTAssertNotNil(preview)
        XCTAssertEqual(events.filter { $0 == "snapshotProject" }.count, 2)
        XCTAssertEqual(events.filter { $0 == "snapshotQueries" }.count, 1)
        XCTAssertFalse(events.contains("snapshotFeatureRead"))
        XCTAssertFalse(events.contains("snapshotCompare"))
        XCTAssertFalse(run.indexFailed)
        XCTAssertEqual(run.refreshedCount, 6)
        XCTAssertEqual(run.restored, count - 6)
        XCTAssertEqual(run.reused, 0)
        XCTAssertTrue(run.session.duplicates.isEmpty)
        XCTAssertEqual(run.order.count, count - 6)
        XCTAssertEqual(run.order.first, prefix + "6")
        let decisions = try CleanupDecisions(directory: nil)
        let expected = [prefix + "6", prefix + "7"]
        try decisions.retain(expected.map { try XCTUnwrap(run.photos[$0]?.key) })
        var samples = [Double]()
        for _ in 0..<21 {
            let start = ProcessInfo.processInfo.systemUptime
            let kept = CleanupReviewState.rows(.kept, run: run, decisions: decisions)
            samples.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertEqual(kept.map(\.ids), expected.map { [$0] })
        }
        samples.sort()
        print("Cleanup kept count=\(run.photos.count) medianMs=\(samples[10]) p95Ms=\(samples[19])")
        XCTAssertEqual(assets.reads, 0)
        XCTAssertTrue(library.cleanupReads.isEmpty)
        XCTAssertTrue(library.analysisNames.isEmpty)
        XCTAssertTrue(library.requests.isEmpty)
        XCTAssertEqual(run.analyzed, 0)
        let hotStart = Date()
        let reopened = try await scan(library, assets, index: index)
        let hotTime = Date().timeIntervalSince(hotStart)
        XCTAssertEqual(reopened.order, run.order)
        XCTAssertEqual(assets.reads, 0)
        XCTAssertTrue(library.requests.isEmpty)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Cleanup delta count=\(count) survivors=\(run.order.count) reads=\(assets.reads) preview=\(preview ?? -1) seconds=\(syncTime) hot=\(hotTime) snapshot=\(snapshot.contents.count) peak=\(usage.ru_maxrss)")

        // Replay the same snapshot through the union-only reconciliation path.
        let (_, baselineIndex) = try fixture()
        let baselineTicket = await baselineIndex.begin(namespace: "photos:fixture")
        let seeded = try await baselineIndex.publish(snapshot, replacing: nil, ticket: baselineTicket)
        await baselineIndex.end(baselineTicket)
        XCTAssertTrue(seeded)
        let legacy = FakeAssets(count: count - 6, offset: 6, modificationDate: stamp)
        legacy.cleanupHistory = history(2, changes: removed)
        let baseline = CleanupRun(.photos(library, legacy, "Test", nil, false), full: false, index: baselineIndex)
        var baselineEvents = [String]()
        baseline.debugEvent = { baselineEvents.append($0) }
        let baselineStart = Date()
        baseline.start()
        try await waitUntil({ baseline.finished }, timeout: 60)
        print("Cleanup union count=\(count) seconds=\(Date().timeIntervalSince(baselineStart))")
        XCTAssertTrue(baseline.snapshotPersisted)
        XCTAssertEqual(baseline.order, run.order)
        XCTAssertEqual(baselineEvents.filter { $0 == "snapshotProject" }.count, 3)
        XCTAssertEqual(baselineEvents.filter { $0 != "snapshotProject" }, events.filter { $0 != "snapshotProject" })
    }

    func testHotRescanSkipsWritesAndStillVerifiesOriginalsOnDemand() async throws {
        let (root, index) = try fixture()
        let library = try provider()
        let assets = FakeAssets(count: 64, modificationDate: stamp)
        let digest = SHA256.hash(data: Data("original".utf8))
        let identity = LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        var reads = 0
        library.identity = { _ in reads += 1; return identity }
        let wal = root.appendingPathComponent("index/index.sqlite-wal")
        func bytes() throws -> Int { try wal.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
        let start = Date()
        let first = try await scan(library, assets, index: index)
        let cold = Date().timeIntervalSince(start)
        XCTAssertEqual(first.analyzed, 64)
        XCTAssertEqual(reads, 64)
        let before = try bytes()
        let next = Date()
        let hot = try await scan(library, assets, index: index)
        let after = try bytes()
        print("Cleanup 64 cold=\(cold)s hot=\(Date().timeIntervalSince(next))s WAL=\(before)->\(after)")
        XCTAssertEqual(hot.reused, 64)
        XCTAssertEqual(hot.analyzed, 0)
        XCTAssertEqual(hot.session.duplicates.values.first, first.order)
        XCTAssertEqual(reads, 64)
        XCTAssertLessThanOrEqual(after, before)
        let full = try await scan(library, assets, index: index, full: true)
        XCTAssertEqual(full.verified, 64)
        XCTAssertEqual(reads, 128)
        XCTAssertLessThanOrEqual(try bytes(), before)
    }

    func testSubscopeKeepsComparisonsWithAbsentPeers() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let all = FakeAssets(count: 3, modificationDate: stamp)
        let first = try await scan(library, all, index: index)
        XCTAssertTrue(library.requests.contains { $0.size.width == 512 })
        library.requests.removeAll()
        let subset = LibrarySearchFilter([all.item(at: 1), all.item(at: 2)])
        let limited = try await scan(library, subset, index: index)
        XCTAssertEqual(limited.reused, 2)
        XCTAssertTrue(library.requests.isEmpty)
        let repeated = try await scan(library, all, index: index)
        XCTAssertEqual(repeated.matches.count, first.matches.count)
        XCTAssertTrue(library.requests.isEmpty, "a smaller scope must preserve previous comparison results, including non-matches")
    }

    func testBoundedOutOfOrderReadsPauseAtBatchAndRetainInputOrder() async throws {
        let library = SearchFakeLibrary()
        let assets = FakeAssets(count: 4501)
        let run = CleanupRun(.photos(library, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        var batches = [Int]()
        run.update = { [weak run] batch in
            guard let run, batch else { return }
            batches.append(run.completed)
            if batches.count == 1 { run.paused = true }
        }
        let start = Date()
        run.start()
        var delivered = 0, peak = 0
        while !run.finished && Date().timeIntervalSince(start) < 30 {
            try await Task.sleep(nanoseconds: 1_000_000)
            if run.paused {
                XCTAssertEqual(library.requests.count, 2000)
                run.paused = false
            }
            let end = library.requests.count
            peak = max(peak, end - delivered)
            for request in library.requests[delivered..<end].reversed() { request.finish(.cloud) }
            delivered = end
        }
        print("Cleanup 4501 simulated local reads elapsed=\(Date().timeIntervalSince(start))s peak=\(peak)")
        XCTAssertTrue(run.finished)
        XCTAssertTrue((2...4).contains(peak))
        XCTAssertEqual(assets.reads, 4501)
        XCTAssertEqual(delivered, 4501)
        XCTAssertEqual(batches, [2000, 4000, 4501])
        XCTAssertEqual(run.order, (0..<4501).map { "session:\($0)" })
    }

    func testInvalidatedTicketDoesNotReportAWriteFailure() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let image = try XCTUnwrap(library.analysisResult)
        library.analysisResult = nil
        let assets = FakeAssets(count: 8, modificationDate: stamp)
        let run = CleanupRun(.photos(library, assets, "All", nil, false), full: false, index: index)
        defer { run.cancel() }
        run.start()
        try await waitUntil { !library.requests.isEmpty }
        try await index.applyRetention(.thirtyDays)
        library.analysisResult = image
        library.requests[0].finish(image)
        try await waitUntil { run.finished }
        XCTAssertFalse(run.indexFailed)
        XCTAssertTrue(run.canResume)
        let next = try await scan(library, assets, index: index)
        XCTAssertGreaterThan(next.reused, 0)
    }

    func testClearAndDisableDuringReadDoNotRestoreOldEntries() async throws {
        let (root, index) = try fixture()
        let library = try provider()
        let image = try XCTUnwrap(library.analysisResult)
        let assets = FakeAssets(count: 3, modificationDate: stamp)
        let priorRevision = CleanupStorage.indexRevision
        defer { CleanupStorage.indexRevision = priorRevision }
        for disable in [false, true] {
            library.requests.removeAll()
            library.analysisResult = nil
            let run = CleanupRun(.photos(library, assets, "All", nil, false), full: false, index: index)
            defer { run.cancel() }
            run.start()
            try await waitUntil { !library.requests.isEmpty }
            if disable { try await index.applyRetention(.disabled) }
            else { try await index.clear() }
            CleanupStorage.indexRevision = UUID()
            library.analysisResult = image
            library.requests[0].finish(image)
            try await waitUntil { run.finished }
            XCTAssertFalse(run.indexFailed)
            XCTAssertEqual(run.indexDisabled, disable)
            XCTAssertEqual(run.canResume, !disable)
            XCTAssertEqual(run.completed, 3)
            XCTAssertEqual(FileManager.default.fileExists(atPath: root.appendingPathComponent("index").path), !disable)
            if !disable {
                let first = try await scan(library, FakeAssets(count: 1, modificationDate: stamp), index: index)
                XCTAssertEqual(first.analyzed, 1, "a pre-clear rendition must not be committed to the new index")
                try await index.clear()
            }
        }
    }

    func testSuspendedPrefixResumesOnceAndCancelReachesEveryPendingRequest() async throws {
        let (_, index) = try fixture()
        let library = SearchFakeLibrary()
        library.cleanupNamespace = "fixture"
        let assets = FakeAssets(count: 41_097, modificationDate: stamp)
        let source = CleanupSource.photos(library, assets, "All", nil, false)
        let review = CleanupLibraryReview(source: source, index: index)
        let run = CleanupRun(source, full: false, index: index)
        defer { run.cancel() }
        run.start()
        try await waitUntil { !library.requests.isEmpty }
        library.requests[0].finish(.cloud)
        try await waitUntil { library.requests.count >= 2 }
        review.suspend(run)
        library.requests[1].finish(.cloud)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(run.completed, 1)
        XCTAssertEqual(library.requests.map(\.asset), ["0", "1"])
        XCTAssertTrue(review.take() === run)
        try await waitUntil { library.requests.count >= 3 }
        XCTAssertEqual(library.requests.map(\.asset), ["0", "1", "2"])
        XCTAssertEqual(assets.reads, assets.count)
        library.requests[2].finish(.cloud)
        try await waitUntil { library.requests.count >= 5 }
        run.paused = true
        let outstanding = Array(library.requests.dropFirst(3))
        run.cancel()
        try await waitUntil { outstanding.allSatisfy { library.cancelled.contains($0.token) } }
        for request in outstanding { request.finish(.cloud) }
        XCTAssertEqual(run.completed, 3)
        XCTAssertEqual(library.requests.count, 3 + outstanding.count)
        XCTAssertTrue(run.stopped)
        XCTAssertFalse(run.canResume)
    }

    func testMetadataOnlyUpdatedDeltaAdvancesTokenWithoutRereadingOrRecomparing() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        library.identity = { item in
            let digest = SHA256.hash(data: Data(item.id.utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let photos = FakeAssets(count: 4, modificationDate: stamp)
        let video = LibraryImageItem(id: "v", pixelSize: .zero, modificationDate: stamp, media: .video(duration: 4))
        let items = (0..<4).map { photos.item(at: $0) } + [video]
        _ = try await scan(library, OrderedAssets(items, history(1)), index: index)

        let cleanupReadsBefore = library.cleanupReads.count
        let namesBefore = library.analysisNames.count
        library.requests.removeAll()
        let nextHistory = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(updated: ["0", "1", "2", "3", "v"])
        }, isCurrent: { true })
        let run = CleanupRun(.photos(library, OrderedAssets(items, nextHistory), "Test", nil, false), full: false, index: index)
        var events = [String]()
        run.debugEvent = { events.append($0) }
        run.start()
        try await waitUntil { run.finished }

        XCTAssertTrue(run.snapshotPersisted)
        XCTAssertEqual(run.refreshedCount, 0)
        XCTAssertEqual(run.analyzed, 0)
        XCTAssertEqual(run.reused, 0)
        XCTAssertEqual(run.restored, 4)
        XCTAssertEqual(library.cleanupReads.count, cleanupReadsBefore)
        XCTAssertEqual(library.analysisNames.count, namesBefore)
        XCTAssertTrue(library.requests.isEmpty)
        XCTAssertFalse(events.contains("snapshotFeatureRead"))
        XCTAssertFalse(events.contains("snapshotCompare"))

        let ticket = await index.begin(namespace: "photos:fixture")
        let saved = try await index.snapshot(ticket: ticket)
        await index.end(ticket)
        XCTAssertEqual(saved?.token, Data([2]))
    }

    func testMetadataOnlyUpdatedMixedWithRealEditOnlyProcessesEditedAsset() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        library.identity = { item in
            let digest = SHA256.hash(data: Data(item.id.utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        func photo(_ id: String, edited: Bool = false) -> LibraryImageItem {
            .init(id: id, pixelSize: CGSize(width: 1024, height: 768),
                  modificationDate: edited ? stamp.addingTimeInterval(10) : stamp,
                  hasAdjustments: edited, captureDate: stamp.addingTimeInterval(Double(id) ?? 0))
        }
        let first = OrderedAssets(["0", "1", "2", "3"].map { photo($0) }, history(1))
        _ = try await scan(library, first, index: index)

        let cleanupReadsBefore = library.cleanupReads.count
        let namesBefore = library.analysisNames.count
        library.requests.removeAll()
        let nextItems = [photo("0"), photo("1"), photo("2", edited: true), photo("3")]
        let nextHistory = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(updated: ["0", "1", "2", "3"])
        }, isCurrent: { true })
        let nextAssets = OrderedAssets(nextItems, nextHistory)
        let run = CleanupRun(.photos(library, nextAssets, "Test", nil, false), full: false, index: index)
        var syncTotals = [Int]()
        run.update = { [weak run] _ in
            if let sync = run?.syncProgress, sync.phase == .syncChanges { syncTotals.append(sync.total) }
        }
        run.start()
        try await waitUntil { run.finished }

        XCTAssertTrue(run.snapshotPersisted)
        XCTAssertEqual(run.refreshedCount, 1)
        XCTAssertEqual(run.analyzed, 1)
        XCTAssertEqual(syncTotals.first, 1)
        XCTAssertEqual(library.cleanupReads.count - cleanupReadsBefore, 1)
        XCTAssertEqual(library.analysisNames.count - namesBefore, 1)
        XCTAssertEqual(library.cleanupReads.last, "2")

        let fresh = try await scan(library, OrderedAssets(nextItems, history(2)), index: fixture().1)
        try assertEquivalent(run, fresh)
    }

    func testMetadataOnlyUpdatedWithReorderedAssetsStillRecomputesOrder() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        func photo(_ id: String, _ offset: Double) -> LibraryImageItem {
            .init(id: id, pixelSize: CGSize(width: 80, height: 60), modificationDate: stamp,
                  captureDate: stamp.addingTimeInterval(offset))
        }
        let a = photo("A", 0), b = photo("B", 10), c = photo("C", 20)
        _ = try await scan(library, OrderedAssets([a, b, c], history(1)), index: index)

        let reordered = [c, a, b]
        let nextHistory = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(updated: ["A", "B", "C"])
        }, isCurrent: { true })
        let run = try await scan(library, OrderedAssets(reordered, nextHistory), index: index)
        XCTAssertEqual(run.order, ["photos:fixture:C", "photos:fixture:A", "photos:fixture:B"])
        let fresh = try await scan(library, OrderedAssets(reordered, history(2)), index: fixture().1)
        try assertEquivalent(run, fresh)
    }

    func testCompareChangesRespectsBackgroundBudgetUnderCriticalPressure() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        let first = FakeAssets(count: 2, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)

        let next = FakeAssets(count: 3, modificationDate: stamp)
        next.cleanupHistory = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(inserted: ["2"])
        }, isCurrent: { true })
        let run = CleanupRun(.photos(library, next, "Test", nil, false), full: false, index: index)
        run.setBackground(true)
        var reachedQueries = false
        var sawCompare = false
        run.debugEvent = { [weak run] event in
            if event == "snapshotQueries" {
                reachedQueries = true
                run?.receiveMemoryPressure(.critical)
            } else if event == "snapshotCompare" {
                sawCompare = true
            }
        }
        run.start()
        try await waitUntil { reachedQueries }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(sawCompare, "critical memory pressure must hold background visual comparison")
        XCTAssertFalse(run.finished)
        run.setBackground(false)
        try await waitUntil { run.finished }
        XCTAssertTrue(sawCompare)
        XCTAssertTrue(run.snapshotPersisted)
    }

    func testUnresolvedCloudDigestsDoNotTriggerVisualCompareOrRewriteSnapshot() async throws {
        let (_, index) = try fixture()
        let library = try provider()
        var identityChecks = 0
        library.identity = { _ in
            identityChecks += 1
            return nil
        }
        let first = FakeAssets(count: 2, modificationDate: stamp)
        first.cleanupHistory = history(1)
        _ = try await scan(library, first, index: index)

        let ticketBefore = await index.begin(namespace: "photos:fixture")
        let rawBefore = try await index.snapshot(ticket: ticketBefore)
        let beforeSnapshot = try XCTUnwrap(rawBefore)
        await index.end(ticketBefore)

        identityChecks = 0
        let readsBefore = library.cleanupReads.count
        let next = FakeAssets(count: 2, modificationDate: stamp)
        next.cleanupHistory = CleanupHistory(scope: "all", libraryIdentifier: "fixture", token: Data([2]), delta: { old in
            old == Data([2]) ? CleanupDelta() : CleanupDelta(updated: ["0", "1"])
        }, isCurrent: { true })
        let run = CleanupRun(.photos(library, next, "Test", nil, false), full: false, index: index)
        var events = [String]()
        run.debugEvent = { events.append($0) }
        run.start()
        try await waitUntil { run.finished }

        XCTAssertTrue(run.snapshotPersisted)
        XCTAssertEqual(identityChecks, 2, "unresolved digests should still check whether originals became locally available")
        XCTAssertEqual(library.cleanupReads.count, readsBefore, "unchanged assets must not re-read PHAssetResource")
        XCTAssertFalse(events.contains("snapshotQueries"))
        XCTAssertFalse(events.contains("snapshotCompare"))

        let ticketAfter = await index.begin(namespace: "photos:fixture")
        let rawAfter = try await index.snapshot(ticket: ticketAfter)
        let afterSnapshot = try XCTUnwrap(rawAfter)
        await index.end(ticketAfter)
        XCTAssertEqual(afterSnapshot.token, Data([2]))
        XCTAssertEqual(afterSnapshot.contents, beforeSnapshot.contents)
    }
}
#endif
