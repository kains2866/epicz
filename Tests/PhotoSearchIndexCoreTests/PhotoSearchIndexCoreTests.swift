import Foundation
import PhotoSearchIndexCore
import XCTest

final class PhotoSearchIndexCoreTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testPersistenceSourceIsolationAndDisable() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("search-index", isDirectory: true)
        let trash = directory.appendingPathComponent("trashed-index", isDirectory: true)
        let clock = Clock()
        let day: TimeInterval = 24 * 60 * 60
        let source = PhotoSearchIndex.Source.photos("fixture")
        let otherSource = PhotoSearchIndex.Source.photos("another fixture")
        let index = PhotoSearchIndex(root: root, now: { clock.now })
        let first = index.open(source)
        let scan = try XCTUnwrap(first.beginScan())
        await scan.remember(.init(categories: ["airplane"]), asset: "a", version: "1")
        await scan.remember(.init(text: "boarding pass"), asset: "a", version: "1")
        await scan.remember(.init(categories: ["train"], text: "fast recognition", isTextLimited: true), asset: "a", version: "1")
        await scan.remember(.init(categories: nil, text: "fast recognition", isTextLimited: true), asset: "transient", version: "1")
        await scan.remember(.init(), asset: "failed", version: "1")
        await scan.remember(.init(categories: [], text: ""), asset: "empty", version: "1")
        first.close()

        let reopened = PhotoSearchIndex(root: root, now: { clock.now }, trash: { url in
            try FileManager.default.moveItem(at: url, to: trash)
        })
        let second = reopened.open(source)
        let repeated = try XCTUnwrap(second.beginScan())
        let restored = await repeated.analysis(asset: "a", version: "1")
        let transient = await repeated.analysis(asset: "transient", version: "1")
        XCTAssertTrue(restored?.categories == ["train"] && restored?.text == "boarding pass" && transient == nil,
              "persistent search can update categories while keeping fast OCR in memory and preserving native text")
        let stale = await repeated.analysis(asset: "a", version: "2")
        let failed = await repeated.analysis(asset: "failed", version: "1")
        let empty = await repeated.analysis(asset: "empty", version: "1")
        XCTAssertTrue(stale == nil && failed == nil && empty?.categories == [] && empty?.text == "",
              "versions invalidate recognition and empty success differs from failure")
        let unrelated = reopened.open(otherSource)
        let unrelatedScan = try XCTUnwrap(unrelated.beginScan())
        let isolated = await unrelatedScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(isolated == nil, "persistent search isolates sources with identical asset IDs")
        unrelated.close()

        let anotherWindow = reopened.open(source)
        second.close()
        clock.advance(8 * day)
        try await reopened.applyRetention(.sevenDays)
        let activeScan = try XCTUnwrap(anotherWindow.beginScan())
        let stillActive = await activeScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(stillActive != nil, "retention protects sources until their last window closes")
        anotherWindow.close()
        try await reopened.maintain()
        let afterExpiry = reopened.open(source)
        let expiredScan = try XCTUnwrap(afterExpiry.beginScan())
        let expired = await expiredScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(expired == nil, "retention expires a closed source based on last open")

        await expiredScan.remember(.init(text: "fixture contents"), asset: "a", version: "1")
        try await reopened.applyRetention(.disabled)
        let disabledScan = afterExpiry.beginScan()
        XCTAssertTrue(disabledScan == nil && !FileManager.default.fileExists(atPath: root.path)
              && FileManager.default.fileExists(atPath: trash.path),
              "disabling moves the dedicated root and prevents disk scans")
        try await reopened.applyRetention(.forever)
        await expiredScan.remember(.init(text: "stale scan"), asset: "a", version: "1")
        let cleanScan = try XCTUnwrap(afterExpiry.beginScan())
        let clean = await cleanScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(clean == nil, "re-enabling cannot resurrect a scan from before disabling")
        afterExpiry.close()
    }

    func testFailedTrashKeepsIndexDisabledAndAllowsRetry() async throws {
        let directory = try temporaryDirectory()
        let blockedRoot = directory.appendingPathComponent("blocked-index", isDirectory: true)
        let recoveredRoot = directory.appendingPathComponent("recovered-index", isDirectory: true)
        let source = PhotoSearchIndex.Source.photos("fixture")
        let allowTrash = Clock()
        let blocked = PhotoSearchIndex(root: blockedRoot, trash: { url in
            guard allowTrash.now.timeIntervalSince1970 > 0 else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: recoveredRoot)
        })
        let open = blocked.open(source)
        let beforeFailure = try XCTUnwrap(open.beginScan())
        await beforeFailure.remember(.init(text: "blocked"), asset: "a", version: "1")
        var reportedFailure = false
        do { try await blocked.applyRetention(.disabled) } catch { reportedFailure = true }
        let afterFailure = open.beginScan()
        let blockedRead = await beforeFailure.analysis(asset: "a", version: "1")
        XCTAssertTrue(reportedFailure && afterFailure == nil && blockedRead == nil
              && FileManager.default.fileExists(atPath: blockedRoot.path),
              "trash failure is reported and the index stays disabled")
        reportedFailure = false
        do { try await blocked.applyRetention(.forever) } catch { reportedFailure = true }
        XCTAssertTrue(reportedFailure && open.beginScan() == nil, "a failed trash also blocks re-enabling")
        allowTrash.advance(1)
        try await blocked.applyRetention(.disabled)
        XCTAssertTrue(!FileManager.default.fileExists(atPath: blockedRoot.path)
              && FileManager.default.fileExists(atPath: recoveredRoot.path), "disabled retention can retry trash")
        open.close()
    }

    func testPhotosDeletionCheckpointAndReset() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("photos-deletions", isDirectory: true)
        let source = PhotoSearchIndex.Source.photos("deletion fixture")
        let other = PhotoSearchIndex.Source.photos("another deletion fixture")
        let oldToken = Data([1])
        let newToken = Data([2])

        func seed() async throws {
            let index = PhotoSearchIndex(root: root)
            for key in [source, other] {
                let lease = index.open(key)
                let scan = try XCTUnwrap(lease.beginScan())
                try await lease.synchronizePhotos { _ in .init(token: oldToken, deleted: []) }
                await scan.remember(.init(text: "deleted text"), asset: "gone", version: "1")
                await scan.remember(.init(text: "unchanged text"), asset: "kept", version: "1")
                lease.close()
            }
        }
        try await seed()
        let index = PhotoSearchIndex(root: root)
        let lease = index.open(source)
        let scan = try XCTUnwrap(lease.beginScan())
        try await lease.synchronizePhotos { previous in
            guard previous == oldToken else { throw CocoaError(.fileReadCorruptFile) }
            return .init(token: newToken, deleted: ["gone"])
        }
        await scan.remember(.init(text: "late recognition"), asset: "gone", version: "1")
        let refreshed = try XCTUnwrap(lease.beginScan())
        let deleted = await refreshed.analysis(asset: "gone", version: "1")
        let kept = await refreshed.analysis(asset: "kept", version: "1")
        let otherLease = index.open(other)
        let unrelated = try XCTUnwrap(otherLease.beginScan())
        await unrelated.remember(.init(text: "still active"), asset: "new", version: "1")
        let otherResult = await unrelated.analysis(asset: "gone", version: "1")
        let independentWrite = await unrelated.analysis(asset: "new", version: "1")
        XCTAssertTrue(deleted == nil && kept?.text == "unchanged text" && otherResult?.text == "deleted text"
              && independentWrite?.text == "still active",
              "Photos deletions remove only the confirmed asset from its durable namespace after reopening")
        try await lease.synchronizePhotos { previous in
            guard previous == newToken else { throw CocoaError(.fileReadCorruptFile) }
            return .init(token: Data([3]), deleted: [], reset: true)
        }
        let resetScan = try XCTUnwrap(lease.beginScan())
        let afterReset = await resetScan.analysis(asset: "kept", version: "1")
        XCTAssertTrue(afterReset == nil, "an expired Photos change history clears unverifiable recognition")
        otherLease.close()
    }

    func testDiskLimitPreservesEarlierRecognition() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("bounded-index", isDirectory: true)
        let limit = 128 * 1024
        let index = PhotoSearchIndex(root: root, retention: .forever, databaseByteLimit: limit)
        let lease = index.open(.photos("bounded source"))
        let scan = try XCTUnwrap(lease.beginScan())
        let content = String(repeating: "a", count: 32 * 1024)
        for id in 0..<6 {
            await scan.remember(.init(text: content), asset: String(id), version: "1")
        }
        let first = await scan.analysis(asset: "0", version: "1")
        let last = await scan.analysis(asset: "5", version: "1")
        lease.close()
        XCTAssertTrue(first?.text == content && last == nil,
              "the disk limit preserves existing recognition when new writes no longer fit")
    }

    func testFullDiskAllowsExpiryAndReclamation() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("full-index", isDirectory: true)
        let file = root.appendingPathComponent("recognition.sqlite3")
        let clock = Clock()
        let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now }, databaseByteLimit: 64 * 1024)
        let expired = index.open(.photos("full expired source"))
        let expiredScan = try XCTUnwrap(expired.beginScan())
        await expiredScan.remember(.init(text: String(repeating: "a", count: 36 * 1024)), asset: "large", version: "1")
        expired.close()
        let survivor = index.open(.photos("full surviving source"))
        let survivorScan = try XCTUnwrap(survivor.beginScan())
        await survivorScan.remember(.init(text: "small"), asset: "small", version: "1")
        let oversized = index.open(.photos(String(repeating: "b", count: 256 * 1024)))
        let rejected = try XCTUnwrap(oversized.beginScan())
        let onDisk = await rejected.prepared()
        await rejected.remember(.init(text: "overflow"), asset: "oversized", version: "1")
        let liveRead = await survivorScan.analysis(asset: "small", version: "1")
        XCTAssertTrue(onDisk == nil && liveRead?.text == "small",
              "a source that cannot fit falls back to memory and leaves other cache reads available")
        clock.advance(8 * 24 * 60 * 60)
        var succeeded = true
        do { try await index.maintain() } catch { succeeded = false }
        let size = try XCTUnwrap(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertTrue(succeeded && size < 32 * 1024, "an unpersisted source cannot block expiry and reclamation (database: \(size) bytes)")
        oversized.close()
    }

    func testReclaimsExpiredBytes() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("reclaim-index", isDirectory: true)
        let file = root.appendingPathComponent("recognition.sqlite3")
        let clock = Clock()
        let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now })
        let expired = index.open(.photos("expiring source"))
        let scan = try XCTUnwrap(expired.beginScan())
        await scan.remember(.init(text: String(repeating: "a", count: 512 * 1024)), asset: "large", version: "1")
        expired.close()
        let active = index.open(.photos("active source"))
        let activeScan = try XCTUnwrap(active.beginScan())
        await activeScan.remember(.init(text: "keep"), asset: "small", version: "1")
        clock.advance(8 * 24 * 60 * 60)
        try await index.maintain()
        let survivor = await activeScan.analysis(asset: "small", version: "1")
        let size = try XCTUnwrap(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertTrue(survivor?.text == "keep" && size < 64 * 1024,
              "retention reclaims expired index bytes while preserving an open source (database: \(size) bytes)")
    }

    func testRetentionExpiryAndCalendarAnniversary() async throws {
        let directory = try temporaryDirectory()
        let root = directory.appendingPathComponent("expiry-index", isDirectory: true)
        let clock = Clock()
        let day: TimeInterval = 24 * 60 * 60
        let startup = PhotoSearchIndex.Source.photos("startup")
        let overdue = PhotoSearchIndex.Source.photos("overdue")
        let visited = PhotoSearchIndex.Source.photos("visited")
        let active = PhotoSearchIndex.Source.photos("active")

        func seed() async throws {
            let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now })
            for source in [startup, overdue, visited, active] {
                let lease = index.open(source)
                let scan = try XCTUnwrap(lease.beginScan())
                await scan.remember(.init(text: "recognition"), asset: "a", version: "1")
                lease.close()
                await scan.remember(.init(text: "late write"), asset: "a", version: "1")
            }
        }
        try await seed()

        let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now })
        let firstWindow = index.open(active)
        clock.advance(6 * day)
        let visitWithoutSearch = index.open(visited)
        visitWithoutSearch.close()
        clock.advance(2 * day)
        let secondWindow = index.open(active)
        firstWindow.close()
        let activeScan = try XCTUnwrap(secondWindow.beginScan())
        let saved = await activeScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(saved?.text == "recognition", "an already-open source renews without expiry or writes from closed scans")
        secondWindow.close()

        let overdueWindow = index.open(overdue)
        let overdueScan = try XCTUnwrap(overdueWindow.beginScan())
        let overdueData = await overdueScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(overdueData == nil, "reopening an overdue source purges it before renewing its last-open time")
        overdueWindow.close()

        try await index.maintain()
        try await index.applyRetention(.forever)
        let startupWindow = index.open(startup)
        let startupScan = try XCTUnwrap(startupWindow.beginScan())
        let startupData = await startupScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(startupData == nil, "startup maintenance purges expired sources before any new search opens them")
        startupWindow.close()
        let visitedWindow = index.open(visited)
        let visitedScan = try XCTUnwrap(visitedWindow.beginScan())
        let visitedData = await visitedScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(visitedData?.text == "recognition", "opening without a search renews retention")
        visitedWindow.close()

        let leapRoot = directory.appendingPathComponent("calendar-index", isDirectory: true)
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2023-03-01T12:00:00Z"))
        let leapClock = Clock(time: start.timeIntervalSince1970)
        let yearly = PhotoSearchIndex(root: leapRoot, retention: .oneYear, now: { leapClock.now })
        let yearStart = yearly.open(startup)
        let seedYear = try XCTUnwrap(yearStart.beginScan())
        await seedYear.remember(.init(text: "leap year"), asset: "a", version: "1")
        yearStart.close()
        leapClock.advance(366 * day)
        try await yearly.maintain()
        let anniversary = yearly.open(startup)
        let anniversaryScan = try XCTUnwrap(anniversary.beginScan())
        let yearData = await anniversaryScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(yearData?.text == "leap year", "one year uses the calendar anniversary across leap day")
        anniversary.close()
    }

    func testProcessOwnershipBlocksSecondaryIndex() async throws {
        let directory = try temporaryDirectory()
        let parent = directory.appendingPathComponent("ownership", isDirectory: true)
        let root = parent.appendingPathComponent("index", isDirectory: true)
        let trash = parent.appendingPathComponent("trashed", isDirectory: true)
        let clock = Clock()
        let moveToTrash: @Sendable (URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: trash) }
        let source = PhotoSearchIndex.Source.photos("ownership fixture")
        let owner = PhotoSearchIndex(root: root, now: { clock.now }, requireProcessLock: true, trash: moveToTrash)
        XCTAssertTrue(!FileManager.default.fileExists(atPath: parent.path), "the owner lock is established lazily")
        let ownerWindow = owner.open(source)
        let ownerRequest = try XCTUnwrap(ownerWindow.beginScan())
        let prepared = await ownerRequest.prepared()
        let ownerScan = try XCTUnwrap(prepared)
        await ownerScan.remember(.init(text: "owner result"), asset: "a", version: "1")
        let secondary = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now },
                                         requireProcessLock: true, trash: moveToTrash)
        // open() schedules recordOpen at utility priority. Keep the lock until that
        // task releases the secondary, before the earlier directory teardown runs.
        addTeardownBlock { [owner, weak secondary] in
            defer { withExtendedLifetime(owner) {} }
            let deadline = ContinuousClock.now + .seconds(5)
            while secondary != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNil(secondary, "secondary startup must finish before releasing the owner")
        }
        let secondaryWindow = secondary.open(source)
        let secondaryRequest = try XCTUnwrap(secondaryWindow.beginScan())
        let secondaryScan = await secondaryRequest.prepared()
        let secondaryResult = await secondaryRequest.analysis(asset: "a", version: "1")
        await secondaryRequest.remember(.init(text: "secondary result"), asset: "a", version: "1")
        let ownerResult = await ownerScan.analysis(asset: "a", version: "1")
        XCTAssertTrue(secondaryScan == nil && secondaryResult == nil && ownerResult?.text == "owner result",
              "a secondary owner cannot access recognition even with an outstanding scan ticket")
        ownerWindow.close()
        clock.advance(8 * 24 * 60 * 60)
        var maintenanceBlocked = false
        do { try await secondary.maintain() } catch { maintenanceBlocked = true }
        try await owner.applyRetention(.disabled)
        var settingsBlocked = false
        do { try await secondary.applyRetention(.forever) } catch { settingsBlocked = true }
        let afterDisable = await secondaryRequest.prepared()
        XCTAssertTrue(maintenanceBlocked && settingsBlocked && afterDisable == nil
              && FileManager.default.fileExists(atPath: trash.path)
              && !FileManager.default.fileExists(atPath: root.path),
              "the owner keeps its lock after trashing and blocks secondary maintenance and retention changes")
        secondaryWindow.close()
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval

        init(time: TimeInterval = 0) { self.time = time }

        var now: Date { lock.withLock { Date(timeIntervalSince1970: time) } }
        func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }
}
