#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
import PhotoKitProtocolCore
import Photos
import XCTest
@testable import Flipic

@MainActor final class CleanupPendingReviewTests: XCTestCase {
    private actor Reads {
        var active = 0
        var peak = 0
        var count = 0
        func read() async {
            active += 1
            peak = max(peak, active)
            count += 1
            try? await Task.sleep(for: .milliseconds(5))
            active -= 1
        }
    }

    private final class Source: SystemLibraryProviding, LibraryDeletionProviding {
        var permission = LibraryPermission.allowed
        var hasLimitedAccess = false
        var cleanupNamespace: String? = "fixture"
        var deletionProvider: LibraryDeletionProviding? { self }
        var stale = Set<String>()
        var unavailable = Set<String>()
        var cloud = Set<String>()
        var canRemove = true
        var bytes = "original"
        var writes = [[String]]()
        var onRead: ((String) -> Void)?
        var beforeIdentity: ((String) async -> Void)?
        var reads: Reads?
        var filenames = 0
        func analysisFilename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
            filenames += 1
            completion(nil)
        }
        let image: CGImage

        init() throws {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image = try XCTUnwrap(bitmap.cgImage)
        }

        func isCurrent(_ item: LibraryImageItem) -> Bool { !stale.contains(item.id) }
        func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool {
            operation == .delete && canRemove
        }
        func reviewCandidate(for item: LibraryImageItem) async -> String? { "photo" }
        func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity? {
            await beforeIdentity?(item.id)
            await reads?.read()
            guard !unavailable.contains(item.id) else { return nil }
            let digest = SHA256.hash(data: Data(bytes.utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                     resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
            XCTAssertFalse(network)
            onRead?(item.id)
            completion(cloud.contains(item.id) ? .cloud : .image(image, final: true), nil)
            return 1
        }
        func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
            writes.append(items.map(\.id))
            completion(.success(()))
        }
        func authorize(_ completion: @escaping (LibraryPermission) -> Void) { XCTFail("Unexpected authorization") }
        func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) { XCTFail("Unexpected load") }
        func cancel(_ request: Int32) {}
        func observe(_ changed: @escaping (Set<String>?) -> Void) {}
        func stop() {}
    }

    private let stamp = Date(timeIntervalSince1970: 42)
    private func history(library: String = "fixture", current: Bool = true) -> CleanupHistory {
        CleanupHistory(scope: "all", libraryIdentifier: library, token: Data([1]), changes: { _ in [] }, isCurrent: { current })
    }

    private func staged(_ run: CleanupRun, _ ids: [Int]) async throws -> CleanupDecisions {
        let decisions = try CleanupDecisions(directory: nil)
        var keys = Set<CleanupKey>()
        for id in ids {
            let item = LibraryImageItem(id: String(id), pixelSize: CGSize(width: 2400, height: 1600), modificationDate: stamp)
            let value = await run.readAsset(item)
            keys.insert(try XCTUnwrap(value?.0.key))
        }
        try decisions.setStaged(true, for: keys)
        return decisions
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !ready() {
            if Date() >= deadline { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func resolve(_ run: CleanupRun, _ decisions: CleanupDecisions) async throws -> [String] {
        run.pendingReview.resolve(run: run, decisions: decisions)
        try await waitUntil { !run.pendingReview.isChecking }
        return CleanupReviewState.rows(.pending, run: run, decisions: decisions).map(\.id)
    }

    private func submit(_ run: CleanupRun, _ decisions: CleanupDecisions, _ ids: [String],
                        confirm: (CleanupDeletionPlan) throws -> Bool = { _ in XCTFail("Unexpected confirmation"); return true }) async -> Set<String> {
        await withCheckedContinuation { continuation in
            run.pendingReview.delete(ids: Set(ids), run: run, decisions: decisions, mutation: CleanupMutation(),
                whileCurrent: { true }, confirm: { plan in
                    do { return try confirm(plan) }
                    catch { XCTFail("Unexpected decision failure: \(error)"); return false }
                }) { ids, _ in continuation.resume(returning: ids) }
        }
    }

    func testPausedScanResolvesOnlyDraftsEvenAtEndOfLibraryAndRequiresLastCopyWarning() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 41_097, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let ids = Array(41_039..<41_097)
        let decisions = try await staged(run, ids)
        try decisions.setStaged(true, for: [CleanupKey(id: "photos:other:2", version: "1")])
        run.paused = true
        run.start()
        let rows = try await resolve(run, decisions)
        XCTAssertEqual(rows, ids.map { "photos:fixture:\($0)" })
        XCTAssertEqual(assets.reads, 58)
        XCTAssertTrue(run.order.isEmpty)
        XCTAssertEqual(run.completed, 0)
        XCTAssertEqual(run.photoForReview(rows.last ?? "")?.asset?.id, "41096")
        let cancelled = await submit(run, decisions, rows) { plan in
            XCTAssertTrue(plan.requiresConfirmation)
            XCTAssertThrowsError(try plan.validate(in: decisions))
            return false
        }
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertTrue(source.writes.isEmpty)
        let result = await submit(run, decisions, rows) { plan in plan.requiresConfirmation && plan.keys.count == 58 }
        XCTAssertEqual(result, Set(ids.map(String.init)))
        XCTAssertEqual(source.writes, [ids.map(String.init)])
    }

    func testMissingOrObsoleteDraftDoesNotAuthorizeTheVisibleSubset() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 2, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 2])
        let absent = try XCTUnwrap(decisions.staged.first { $0.id.hasSuffix(":2") })
        let obsolete = CleanupKey(id: "photos:fixture:1", version: "old")
        try decisions.setStaged(true, for: [obsolete])
        for key in [absent, obsolete] {
            let rows = try await resolve(run, decisions)
            XCTAssertEqual(rows, ["photos:fixture:0"])
            let result = await submit(run, decisions, rows)
            XCTAssertTrue(result.isEmpty)
            try decisions.setStaged(false, for: [key])
        }
        let rows = try await resolve(run, decisions)
        XCTAssertTrue(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testOneChangedVersionBlocksAllTwentyOnePendingPhotos() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 21, modificationDate: stamp, liveIDs: ["10"])
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, Array(0..<21))
        let drafts = decisions.staged
        let visible = try await resolve(run, decisions)
        XCTAssertEqual(visible.count, 20)
        XCTAssertEqual(run.pendingReview.unresolved, drafts.filter { $0.id == "photos:fixture:10" })
        let result = await submit(run, decisions, visible)
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(decisions.staged, drafts)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testPartialAccessAndNonLibraryScopesCannotDeleteDuringScan() async throws {
        for scenario in ["album", "search", "limited", "no history", "other library", "expired"] {
            let source = try Source()
            let assets = FakeAssets(count: 3, modificationDate: stamp)
            assets.cleanupHistory = scenario == "no history" ? nil : history(
                library: scenario == "other library" ? "other" : "fixture", current: scenario != "expired")
            source.hasLimitedAccess = scenario == "limited"
            let album = scenario == "album" ? LibraryAlbum(id: "a", title: "Album", membership: .remove) : nil
            let run = CleanupRun(.photos(source, assets, "All", album, scenario == "search"), full: false, index: CleanupIndex(root: nil))
            defer { run.cancel() }
            let decisions = try await staged(run, [2])
            let rows = try await resolve(run, decisions)
            if ["album", "search", "no history"].contains(scenario) { XCTAssertEqual(rows, ["photos:fixture:2"]) }
            let result = await submit(run, decisions, ["photos:fixture:2"])
            XCTAssertTrue(result.isEmpty, scenario)
            XCTAssertTrue(source.writes.isEmpty, scenario)
        }
    }

    func testUnavailableOriginalOrPreviewCannotAuthorizeDeletion() async throws {
        for original in [false, true] {
            let source = try Source()
            if original { source.unavailable = ["1"] } else { source.cloud = ["1"] }
            let assets = FakeAssets(count: 2, modificationDate: stamp)
            assets.cleanupHistory = history()
            let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
            defer { run.cancel() }
            let decisions = try await staged(run, [0, 1])
            let rows = try await resolve(run, decisions)
            XCTAssertEqual(rows.count, 2)
            let result = await submit(run, decisions, rows)
            XCTAssertTrue(result.isEmpty)
            XCTAssertTrue(source.writes.isEmpty)
        }
    }

    func testMixedFailuresAreCheckedTogetherAndRetryKeepsTheWholeQueue() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 5, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 1, 2, 3, 4])
        run.paused = true
        let drafts = decisions.staged
        var reads = [String]()
        source.onRead = { reads.append($0) }
        source.cloud = ["1"]
        source.unavailable = ["3"]
        let rows = try await resolve(run, decisions)
        XCTAssertEqual(reads, ["0", "1", "2", "3", "4"])
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(run.pendingReview.unavailable, drafts.filter { ["photos:fixture:1", "photos:fixture:3"].contains($0.id) })
        XCTAssertTrue(run.pendingReview.unresolved.isEmpty)
        XCTAssertFalse(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        source.cloud = []
        source.unavailable = []
        let retried = try await resolve(run, decisions)
        XCTAssertEqual(retried, rows)
        XCTAssertTrue(run.pendingReview.unavailable.isEmpty)
        XCTAssertTrue(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        XCTAssertEqual(decisions.staged, drafts)
        XCTAssertTrue(run.paused && source.writes.isEmpty)

        reads = []
        let result = await submit(run, decisions, rows) { _ in
            source.unavailable = ["0", "4"]
            return true
        }
        XCTAssertTrue(result.isEmpty && source.writes.isEmpty)
        // Concurrent reads may start out of order. The review list itself stays ordered.
        XCTAssertEqual(reads.sorted(), ["0", "1", "2", "3", "4"])
        XCTAssertEqual(run.pendingReview.order, rows)
        XCTAssertEqual(run.pendingReview.unavailable, drafts.filter { ["photos:fixture:0", "photos:fixture:4"].contains($0.id) })
        XCTAssertFalse(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        source.unavailable.remove("4")
        source.cloud = ["2"] // Previously readable, evicted before Retry.
        reads = []
        _ = try await resolve(run, decisions)
        XCTAssertEqual(reads, ["0", "1", "2", "3", "4"])
        XCTAssertEqual(run.pendingReview.unavailable, drafts.filter { ["photos:fixture:0", "photos:fixture:2"].contains($0.id) })
        run.pendingReview.cancel() // Closing and resuming must not reinstate a failed digest.
        source.cloud = []
        _ = try await resolve(run, decisions)
        XCTAssertEqual(run.pendingReview.unavailable.map(\.id), ["photos:fixture:0"])
        XCTAssertFalse(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        source.unavailable = []
        _ = try await resolve(run, decisions)
        XCTAssertTrue(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testRemovingEveryFailedDraftRechecksCachedSurvivors() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 4, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 1, 2, 3])
        let rows = try await resolve(run, decisions)
        let result = await submit(run, decisions, rows) { _ in
            source.unavailable = ["0", "3"]
            return true
        }
        XCTAssertTrue(result.isEmpty)
        let failed = run.pendingReview.unavailable
        XCTAssertEqual(Set(failed.map(\.id)), ["photos:fixture:0", "photos:fixture:3"])
        try decisions.setStaged(false, for: failed)
        source.unavailable = ["2"]
        var reads = [String]()
        source.onRead = { reads.append($0) }
        let remaining = try await resolve(run, decisions)
        XCTAssertEqual(reads, ["1", "2"])
        XCTAssertEqual(run.pendingReview.unavailable.map(\.id), ["photos:fixture:2"])
        XCTAssertFalse(run.pendingReview.ready(ids: Set(remaining), run: run, decisions: decisions))
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testUnmatchedDraftDoesNotHideOtherUnreadableOriginals() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 3, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 1, 2, 3])
        source.cloud = ["1"]
        source.unavailable = ["2"]
        let rows = try await resolve(run, decisions)
        XCTAssertEqual(run.pendingReview.unresolved.map(\.id), ["photos:fixture:3"])
        XCTAssertEqual(Set(run.pendingReview.unavailable.map(\.id)), ["photos:fixture:1", "photos:fixture:2"])
        XCTAssertFalse(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        XCTAssertEqual(decisions.staged.count, 4)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testChangedTargetOrPartialGridIsRejectedBeforeConfirmation() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 3, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 1])
        let rows = try await resolve(run, decisions)
        XCTAssertTrue(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
        _ = await submit(run, decisions, Array(rows.dropLast()))
        source.stale = ["1"]
        _ = await submit(run, decisions, rows)
        source.stale.removeAll()
        source.canRemove = false
        _ = await submit(run, decisions, rows)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testKnownDuplicatePeerMustStillBeCurrentEvenWithLastCopyWarning() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 3, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: true, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0])
        source.onRead = { [weak run] id in if id == "2" { run?.paused = true } }
        run.start()
        try await waitUntil { run.paused || run.finished }
        XCTAssertTrue(run.paused)
        XCTAssertEqual(run.session.duplicates.values.first, ["photos:fixture:0", "photos:fixture:1"])
        run.pendingReview.resolve(run: run, decisions: decisions)
        XCTAssertTrue(CleanupReviewState.rows(.pending, run: run, decisions: decisions).isEmpty,
                      "An ordered scan result alone cannot populate the independent queue")
        let rows = try await resolve(run, decisions)
        source.stale = ["1"]
        _ = await submit(run, decisions, rows)
        source.stale.removeAll()
        var confirmed = false
        let result = await submit(run, decisions, rows) { plan in
            confirmed = true
            XCTAssertTrue(plan.requiresConfirmation)
            source.stale = ["1"]
            return true
        }
        XCTAssertTrue(confirmed)
        XCTAssertTrue(result.isEmpty)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testRestoringKnownDigestCannotAuthorizeAnUnavailableOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .sevenDays,
                                 trash: { try FileManager.default.removeItem(at: $0) })
        let source = try Source()
        let original = FakeAssets(count: 2, modificationDate: stamp)
        original.cleanupHistory = history()
        let first = CleanupRun(.photos(source, original, "All", nil, false), full: false, index: index)
        first.start()
        try await waitUntil { first.finished }
        let decisions = try await staged(first, [0])
        let updated = FakeAssets(count: 3, modificationDate: stamp)
        updated.cleanupHistory = .init(scope: "all", libraryIdentifier: "fixture", token: Data([2]),
                                       changes: { _ in ["2"] }, isCurrent: { true })
        let run = CleanupRun(.photos(source, updated, "All", nil, false), full: false, index: index)
        defer { run.cancel() }
        run.update = { [weak run] _ in
            if let run, run.restoring, !run.paused { run.paused = true }
        }
        run.start()
        try await waitUntil { run.paused || run.finished }
        XCTAssertTrue(run.restoring)
        XCTAssertNotNil(run.photos["photos:fixture:0"]?.digest)
        source.unavailable.insert("0")
        let rows = try await resolve(run, decisions)
        XCTAssertEqual(rows, ["photos:fixture:0"])
        _ = await submit(run, decisions, rows)
        XCTAssertTrue(source.writes.isEmpty)
        source.unavailable.removeAll()
        let verified = try await resolve(run, decisions)
        let result = await submit(run, decisions, verified) { $0.requiresConfirmation }
        XCTAssertEqual(result, ["0"])
        XCTAssertEqual(source.writes, [["0"]])
    }

    func testQueueChangeDuringVerificationCannotPublishTheOldSelection() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 4, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0, 1])
        let first = try XCTUnwrap(decisions.staged.first { $0.id.hasSuffix(":0") })
        source.onRead = { [weak run, weak source] _ in
            guard let run else { return }
            source?.onRead = nil
            let shown = CleanupReviewState.rows(.pending, run: run, decisions: decisions).map(\.id)
            XCTAssertEqual(shown.count, 2)
            XCTAssertFalse(run.pendingReview.ready(ids: Set(shown), run: run, decisions: decisions))
            do { try decisions.setStaged(false, for: [first]) }
            catch { XCTFail("Cannot unstage fixture: \(error)") }
            run.pendingReview.resolve(run: run, decisions: decisions)
        }
        let rows = try await resolve(run, decisions)
        XCTAssertEqual(rows, ["photos:fixture:1"])
        XCTAssertNil(run.pendingReview.photos[first.id])
        _ = await submit(run, decisions, rows + [first.id])
        XCTAssertTrue(source.writes.isEmpty)
        XCTAssertTrue(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions))
    }

    func testChangesDuringConfirmationRejectEntireQueue() async throws {
        for scenario in ["keep", "replace", "stale", "permission", "limited", "library", "history", "bytes", "cloud", "unavailable", "cancel"] {
            let source = try Source()
            let assets = FakeAssets(count: 3, modificationDate: stamp)
            assets.cleanupHistory = history()
            let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
            defer { run.cancel() }
            let decisions = try await staged(run, [0, 1])
            let other = decisions.makeSession()
            let key = try XCTUnwrap(decisions.staged.first)
            let rows = try await resolve(run, decisions)
            var confirmed = false
            let result = await submit(run, decisions, rows) { plan in
                confirmed = true
                XCTAssertTrue(plan.requiresConfirmation)
                switch scenario {
                case "keep": try other.retain([key])
                case "replace":
                    try other.setStaged(false, for: [key])
                    try other.setStaged(true, for: [CleanupKey(id: "photos:fixture:2", version: key.version)])
                case "stale": source.stale.insert("0")
                case "permission": source.permission = .denied
                case "limited": source.hasLimitedAccess = true
                case "library": source.cleanupNamespace = "other"
                case "history": assets.cleanupHistory = history(current: false)
                case "bytes": source.bytes = "edited"
                case "cloud": source.cloud.insert("0")
                case "unavailable": source.unavailable.insert("0")
                default: run.cancel()
                }
                return true
            }
            XCTAssertTrue(confirmed, scenario)
            XCTAssertTrue(result.isEmpty, scenario)
            XCTAssertTrue(source.writes.isEmpty, scenario)
            if scenario == "bytes" {
                XCTAssertFalse(run.pendingReview.ready(ids: Set(rows), run: run, decisions: decisions),
                               "A different digest invalidates the previous verification")
                XCTAssertTrue(run.pendingReview.requiresRescan)
                XCTAssertTrue(run.pendingReview.unavailable.isEmpty, "A changed file is not a download failure")
            }
        }
    }

    func testCancelDuringRecheckPreservesDraftsAndAllowsRetry() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 6, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, Array(0..<6))
        let rows = try await resolve(run, decisions)
        let stagedKeys = decisions.staged
        var operation: Task<Void, Never>?
        var updates = [Int]()
        var completions = 0
        run.pendingReview.delete(ids: Set(rows), run: run, decisions: decisions, mutation: CleanupMutation(),
            whileCurrent: { true }, confirm: { _ in true }, started: { operation = $0 }, progress: { count in
                updates.append(count)
                if count == 2 { operation?.cancel() }
            }, submitting: { XCTFail("Cancelled verification submitted") }) { ids, message in
                completions += 1
                XCTAssertTrue(ids.isEmpty)
                XCTAssertNil(message)
            }
        await operation?.value
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(updates, [1, 2])
        XCTAssertTrue(source.writes.isEmpty)
        XCTAssertEqual(decisions.staged, stagedKeys)
        XCTAssertTrue(run.pendingReview.unavailable.isEmpty)
        let retried = await submit(run, decisions, rows) { _ in true }
        XCTAssertEqual(retried.count, 6)
        XCTAssertEqual(source.writes.count, 1)
    }

    func testLateCancelledRecheckDoesNotClearReplacementTask() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 2, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0])
        let rows = try await resolve(run, decisions)
        var firstEntered: CheckedContinuation<Void, Never>?
        var releaseFirst: CheckedContinuation<Void, Never>?
        var secondEntered: CheckedContinuation<Void, Never>?
        var releaseSecond: CheckedContinuation<Void, Never>?
        var pass = 0
        source.beforeIdentity = { _ in
            pass += 1
            if pass == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                    firstEntered?.resume()
                    firstEntered = nil
                }
            } else if pass == 2 {
                await withCheckedContinuation { continuation in
                    releaseSecond = continuation
                    secondEntered?.resume()
                    secondEntered = nil
                }
            }
        }
        var firstTask: Task<Void, Never>?
        run.pendingReview.delete(ids: Set(rows), run: run, decisions: decisions, mutation: CleanupMutation(),
            whileCurrent: { true }, confirm: { _ in true }, started: { firstTask = $0 },
            submitting: { XCTFail("Cancelled first recheck submitted") }) { _, _ in }
        await withCheckedContinuation { continuation in
            if releaseFirst != nil { continuation.resume() } else { firstEntered = continuation }
        }
        run.pendingReview.cancel()
        source.beforeIdentity = nil
        _ = try await resolve(run, decisions)
        source.beforeIdentity = { _ in
            pass += 1
            if pass == 2 {
                await withCheckedContinuation { continuation in
                    releaseSecond = continuation
                    secondEntered?.resume()
                    secondEntered = nil
                }
            }
        }
        var secondTask: Task<Void, Never>?
        var secondCompleted = false
        run.pendingReview.delete(ids: Set(rows), run: run, decisions: decisions, mutation: CleanupMutation(),
            whileCurrent: { true }, confirm: { _ in true }, started: { secondTask = $0 },
            submitting: { XCTFail("Cancelled replacement recheck submitted") }) { ids, message in
                secondCompleted = true
                XCTAssertTrue(ids.isEmpty)
                XCTAssertNil(message)
            }
        await withCheckedContinuation { continuation in
            if releaseSecond != nil { continuation.resume() } else { secondEntered = continuation }
        }
        releaseFirst?.resume()
        releaseFirst = nil
        await firstTask?.value
        var reentrantConfirmed = false
        var reentrantMessage: String?
        run.pendingReview.delete(ids: Set(rows), run: run, decisions: decisions, mutation: CleanupMutation(),
            whileCurrent: { true }, confirm: { _ in reentrantConfirmed = true; return true }) { _, message in
                reentrantMessage = message
            }
        XCTAssertFalse(reentrantConfirmed, "Late exit of a cancelled recheck must not clear the replacement task")
        XCTAssertEqual(reentrantMessage, cleanupText("changed"))
        run.pendingReview.cancel()
        XCTAssertEqual(secondTask?.isCancelled, true, "Cancellation must still reach the replacement recheck")
        releaseSecond?.resume()
        releaseSecond = nil
        await secondTask?.value
        XCTAssertTrue(secondCompleted)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testAreCurrentAndReviewVersionsRejectEmptyDuplicateAndDeniedInputs() throws {
        let source = try Source()
        let item = LibraryImageItem(id: "0", pixelSize: CGSize(width: 64, height: 64), modificationDate: stamp)
        let emptyID = LibraryImageItem(id: "", pixelSize: CGSize(width: 64, height: 64), modificationDate: stamp)
        XCTAssertFalse(source.areCurrent([]))
        XCTAssertFalse(source.areCurrent([emptyID]))
        XCTAssertFalse(source.areCurrent([item, item]))
        XCTAssertTrue(source.areCurrent([item]))
        XCTAssertFalse(LibraryReviewVersions(items: []).matches(source))
        XCTAssertFalse(LibraryReviewVersions(items: [item, item]).matches(source))
        XCTAssertTrue(LibraryReviewVersions(items: [item]).matches(source))
        source.permission = .denied
        XCTAssertFalse(source.areCurrent([item]))
        XCTAssertFalse(LibraryReviewVersions(items: [item]).matches(source))
    }

    func testBatchVerificationOverlapsReadsWithoutFetchingDisplayNames() async throws {
        try await measureBatch(libraryCount: 40_224, batch: 100)
        if ProcessInfo.processInfo.environment["EPICZ_MEASURE_DELETION"] == "1" {
            for size in [1_000, 40_224] {
                for batch in [1, 20, 100, 500] {
                    try await measureBatch(libraryCount: size, batch: batch)
                }
            }
        }
    }

    private func measureBatch(libraryCount: Int, batch: Int) async throws {
        let source = try Source()
        let assets = FakeAssets(count: libraryCount, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, Array((libraryCount - batch)..<libraryCount))
        run.paused = true
        run.start()
        let rows = try await resolve(run, decisions)
        let reads = Reads()
        source.reads = reads
        source.filenames = 0
        let start = ContinuousClock.now
        let deleted = await submit(run, decisions, rows) { _ in true }
        let peak = await reads.peak, count = await reads.count
        print("Synthetic \(batch)-photo verification: \(start.duration(to: .now)), peak \(peak), library \(libraryCount)")
        XCTAssertEqual(deleted.count, batch)
        XCTAssertEqual(source.writes.count, 1)
        XCTAssertEqual(count, batch)
        XCTAssertEqual(peak, min(batch, 2))
        XCTAssertEqual(source.filenames, 0)
    }

    func testCompletedResultRevalidatesLocalResourcesBeforeSubmission() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 2, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        run.start()
        try await waitUntil { run.finished }
        let targets = run.order.compactMap { run.photos[$0] }
        let decisions = try await staged(run, [0, 1])
        XCTAssertEqual(targets.count, 2)
        let current = await CleanupPendingReview.verifyLocal(targets, run: run, provider: source)
        XCTAssertTrue(current)
        source.cloud = ["1"]
        source.unavailable = ["0"]
        let superseded = await CleanupPendingReview.verifyLocal(targets, run: run, provider: source, whileCurrent: { false })
        XCTAssertFalse(superseded)
        XCTAssertTrue(run.pendingReview.unavailable.isEmpty, "A late result cannot block a replacement queue")
        let local = await CleanupPendingReview.verifyLocal(targets, run: run, provider: source)
        XCTAssertFalse(local)
        XCTAssertEqual(run.pendingReview.unavailable, decisions.staged)
        source.cloud = []
        _ = try await resolve(run, decisions)
        XCTAssertEqual(run.pendingReview.unavailable.map(\.id), ["photos:fixture:0"])
        source.unavailable = []
        _ = try await resolve(run, decisions)
        XCTAssertTrue(run.pendingReview.unavailable.isEmpty)
        source.bytes = "edited"
        let outdated = await CleanupPendingReview.verifyLocal(targets, run: run, provider: source, whileCurrent: { false })
        XCTAssertFalse(outdated)
        XCTAssertFalse(run.pendingReview.requiresRescan)
        let consistent = await CleanupPendingReview.verifyLocal(targets, run: run, provider: source)
        XCTAssertFalse(consistent)
        XCTAssertTrue(run.pendingReview.requiresRescan)
        XCTAssertTrue(source.writes.isEmpty)
    }

    func testScanFinishingDoesNotDiscardTheIndependentlyVerifiedDigest() async throws {
        let source = try Source()
        let assets = FakeAssets(count: 1, modificationDate: stamp)
        assets.cleanupHistory = history()
        let run = CleanupRun(.photos(source, assets, "All", nil, false), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        let decisions = try await staged(run, [0])
        let rows = try await resolve(run, decisions)
        let id = try XCTUnwrap(rows.first)
        XCTAssertNotNil(run.pendingReview.photos[id]?.digest)
        run.start()
        try await waitUntil { run.finished }
        let photo = try XCTUnwrap(run.photos[id])
        XCTAssertNil(photo.digest, "A single photo has no collision in the main scan")
        source.bytes = "changed without a metadata update"
        let valid = await CleanupPendingReview.verifyLocal([photo], run: run, provider: source)
        XCTAssertFalse(valid)
        XCTAssertTrue(source.writes.isEmpty)
    }
}
#endif
