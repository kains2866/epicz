#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
import PhotoKitProtocolCore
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
}
#endif
