#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
import os
import PhotoKitProtocolCore
import Photos
import SQLite3
import XCTest
@testable import Flipic

@MainActor final class CleanupBackgroundScannerTests: XCTestCase {
    private let sort = LibrarySortOrder(key: .captureDate, reversed: true)

    func testBudgetAdvancesDuringWarningAndForegroundTakeover() async throws {
        for takeover in [false, true] {
            let library = Library()
            library.analysisImage = try makeImage()
            let scanner = try makeScanner(library)
            scanner.start(after: .zero)
            try await supplyAssets(assets(for: library), to: library)
            let run = try XCTUnwrap(scanner.run)
            defer { run.cancel() }
            run.receiveMemoryPressure(takeover ? .critical : .warning)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(library.analysisRequests.isEmpty)
            if takeover { run.setBackground(false) }
            let start = ContinuousClock.now
            while library.analysisRequests.isEmpty && start.duration(to: .now) < .seconds(1) {
                try await Task.sleep(for: .milliseconds(2))
            }
            print("C1 takeover=\(takeover) elapsed=\(start.duration(to: .now)) reads=\(library.analysisRequests.count)")
            XCTAssertEqual(library.analysisRequests, ["0"])
        }
    }

    func testStartupNeverRequestsAuthorizationAndLimitedAccessDropsPendingLoad() async throws {
        let library = Library()
        library.permission = .unknown
        let scanner = try makeScanner(library)

        scanner.start(after: .zero)
        try await waitUntil("initial authorization check") { scanner.statusText == cleanupText("backgroundPermission") }
        XCTAssertEqual(library.authorizations, 0)
        XCTAssertTrue(library.loads.isEmpty)
        XCTAssertFalse(library.isObserving)
        XCTAssertNil(scanner.run)

        scanner.requestAuthorization()
        XCTAssertEqual(library.authorizations, 1)
        let authorize = try XCTUnwrap(library.authorization)
        library.permission = .allowed
        authorize(.allowed)
        try await waitUntil("authorized library load") { library.loads.count == 1 }

        library.hasLimitedAccess = true
        scanner.activated()
        XCTAssertEqual(scanner.statusText, cleanupText("backgroundLimited"))
        let load = try XCTUnwrap(library.loads.first)
        load.finish([], assets(for: library))
        XCTAssertNil(scanner.run)
        XCTAssertTrue(library.analysisRequests.isEmpty)
        XCTAssertEqual(library.authorizations, 1)
    }

    func testDisabledStartupDoesNotCreateOrObserveThePhotoLibraryProvider() async throws {
        let library = Library()
        var creations = 0
        let scanner = try makeScanner(library, enabled: { false }, providerFactory: {
            creations += 1
            return library
        })

        scanner.start(after: .zero)
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(creations, 0)
        XCTAssertNil(library.availabilityHandler)
        XCTAssertFalse(library.isObserving)
    }

    func testCompletedBackgroundScanReleasesRunAndWindowRestoresSnapshotWithoutAnalysis() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let assets = assets(for: library)
        scanner.start(after: .zero)
        try await supplyAssets(assets, to: library)
        XCTAssertNotNil(scanner.run)
        weak var completedRun = scanner.run
        try await waitUntil("persisted snapshot and released run") {
            scanner.statusText == cleanupText("backgroundReady") && scanner.run == nil && completedRun == nil
        }
        XCTAssertEqual(scanner.progress?.checked, 1)
        XCTAssertEqual(scanner.progress?.analyzed, 1)
        XCTAssertEqual(library.analysisRequests, ["0"])

        let ticket = await scanner.index.begin(namespace: "photos:\(library.identifier)")
        let saved = try await scanner.index.snapshot(ticket: ticket)
        await scanner.index.end(ticket)
        XCTAssertEqual(try XCTUnwrap(saved).token, try XCTUnwrap(assets.cleanupHistory).token)

        let reads = assets.reads
        let (parent, window) = makeWindow(.photos(library, assets, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        window.present()
        try await waitUntil("foreground snapshot restore") { window.run?.finished == true }
        let restored = try XCTUnwrap(window.run)
        XCTAssertEqual(restored.restored, 1)
        XCTAssertEqual(restored.analyzed, 0)
        XCTAssertEqual(restored.reused, 0)
        XCTAssertEqual(library.analysisRequests, ["0"])
        XCTAssertEqual(assets.reads, reads)
        XCTAssertTrue(window.debugProgressText.contains(cleanupText("backgroundSnapshot")))
    }

    func testDeletingLastPhotoOnlyAdvancesCheckpointAfterPublication() async throws {
        for fail in [true, false] {
            let library = Library()
            library.analysisImage = try makeImage()
            var root: URL?
            let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(150), onRoot: { root = $0 })
            let initial = assets(for: library)
            let seed = CleanupRun(.photos(library, initial, "All", nil, false), full: false, index: scanner.index)
            seed.start()
            try await waitUntil("seed snapshot") { seed.finished }
            XCTAssertTrue(seed.snapshotPersisted)
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            if fail {
                let file = try XCTUnwrap(root).appendingPathComponent("index/index.sqlite")
                XCTAssertEqual(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
                XCTAssertEqual(sqlite3_exec(db, """
                    CREATE TRIGGER reject_delta BEFORE INSERT ON snapshots
                    BEGIN SELECT RAISE(ABORT, 'synthetic publication failure'); END;
                    """, nil, nil, nil), SQLITE_OK)
            }
            let empty = FakeAssets(count: 0)
            empty.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
                libraryIdentifier: library.identifier, token: Data([2]), delta: { old in
                    old == Data([1]) ? CleanupDelta(deleted: ["0"]) : CleanupDelta()
                }, isCurrent: { true })
            scanner.start(after: .zero)
            try await supplyAssets(empty, to: library)
            try await waitUntil("background publication") { scanner.run == nil }
            XCTAssertEqual(scanner.statusText, cleanupText(fail ? "backgroundIndexUnavailable" : "backgroundReady"))
            let ticket = await scanner.index.begin(namespace: "photos:\(library.identifier)")
            let snapshot = try await scanner.index.snapshot(ticket: ticket)
            await scanner.index.end(ticket)
            XCTAssertEqual(snapshot?.token, Data([fail ? 1 : 2]))
            let saved = await CleanupSavedLibrary.decode(try XCTUnwrap(snapshot).contents, prefix: "photos:\(library.identifier):")
            XCTAssertEqual(saved?.ids.count, fail ? 1 : 0)
            XCTAssertEqual(library.analysisRequests, ["0"])
            if fail {
                XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_delta", nil, nil, nil), SQLITE_OK)
                try await waitUntil("retry after temporary publication failure", timeout: .seconds(2)) { library.loads.count == 2 }
                library.loads[1].finish([], empty)
                try await waitUntil("publish recovered checkpoint") { scanner.debugSnapshot && scanner.run == nil }
                let recovered = await scanner.index.begin(namespace: "photos:\(library.identifier)")
                let updated = try await scanner.index.snapshot(ticket: recovered)
                await scanner.index.end(recovered)
                XCTAssertEqual(updated?.token, Data([2]))
                XCTAssertEqual(scanner.statusText, cleanupText("backgroundReady"))
            }
        }
    }

    func testBackgroundRetriesMissingPreviewWithoutAnotherPhotosChange() async throws {
        let library = Library()
        let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(80))
        let initial = assets(for: library)
        scanner.start(after: .zero)
        try await supplyAssets(initial, to: library)
        try await waitUntil("saved partial analysis") { scanner.debugSnapshot && scanner.run == nil }
        XCTAssertEqual(scanner.progress?.analyzed, 0)
        XCTAssertNotEqual(scanner.statusText, cleanupText("backgroundReady"))
        XCTAssertEqual(library.analysisRequests, ["0"])
        library.analysisImage = try makeImage()
        try await waitUntil("locally available preview", timeout: .seconds(2)) { library.loads.count == 2 }
        library.loads[1].finish([], initial)
        try await waitUntil("retry saved") { scanner.progress?.analyzed == 1 && scanner.run == nil }
        XCTAssertEqual(library.analysisRequests, ["0", "0"])
        XCTAssertEqual(scanner.statusText, cleanupText("backgroundReady"))
        XCTAssertFalse(library.requestedNetwork)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(library.loads.count, 2, "A complete snapshot should stay idle")
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testHiddenReviewRechecksOriginalsWithoutRepeatingAnalysisOrInterruptingChecks() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(80))
        let pair = FakeAssets(count: 2, modificationDate: Date(timeIntervalSince1970: 42))
        pair.cleanupHistory = assets(for: library).cleanupHistory
        let (parent, window) = makeWindow(.photos(library, pair, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        window.window?.orderOut(nil)
        try await waitUntil("two unresolved originals") { window.run?.finished == true }
        XCTAssertEqual(window.run?.unavailable, 2)
        let initialRequests = library.featureRequests
        XCTAssertEqual(initialRequests, ["0", "1"])
        window.checking = true
        library.identity = LibraryResourceIdentity([.init(type: 1, format: "png", digest: SHA256.hash(data: Data([42])))])
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertFalse(window.stale)
        XCTAssertTrue(library.loads.isEmpty)
        window.checking = false
        try await waitUntil("deferred original check", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], pair)
        try await waitUntil("resolved originals") { window.run?.finished == true && !window.stale }
        XCTAssertEqual(window.run?.unavailable, 0)
        XCTAssertEqual(window.run?.session.duplicates.values.first?.count, 2)
        XCTAssertEqual(window.run?.analyzed, 0)
        XCTAssertEqual(library.featureRequests, initialRequests)
        XCTAssertFalse(library.requestedNetwork)
        XCTAssertNil(scanner.run)
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testDisablingBackgroundCancelsIncompleteSnapshotRetry() async throws {
        let library = Library()
        var enabled = true
        let scanner = try makeScanner(library, enabled: { enabled }, changeRecoveryDelay: .milliseconds(80))
        scanner.start(after: .zero)
        try await supplyAssets(assets(for: library), to: library)
        try await waitUntil("partial snapshot") { scanner.debugSnapshot && scanner.run == nil }
        enabled = false
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(library.loads.count, 1)
        XCTAssertNil(scanner.statusText)
        XCTAssertNil(scanner.run)
    }

    func testChangingDefaultSortLetsBackgroundUseNewOrderWithoutRetargetingReview() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        var order = sort
        let scanner = try makeScanner(library, defaultSort: { order })
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("review uses original sort") { window.run?.finished == true }
        let review = window.run
        order = LibrarySortOrder(key: .modificationDate, reversed: false)
        NotificationCenter.default.post(name: SettingsWindowController.didChange, object: nil,
                                        userInfo: ["what": ViewerSettingsChange.sort.rawValue])
        try await waitUntil("maintain new default sort", timeout: .seconds(2)) { library.loads.count == 1 }
        XCTAssertEqual(library.loads[0].sort, order)
        let fresh = assets(for: library)
        fresh.cleanupHistory = CleanupHistory(scope: "all:\(order.key.rawValue):forward", libraryIdentifier: library.identifier,
                                              token: Data([1]), changes: { _ in [] }, isCurrent: { true })
        library.loads[0].finish([], fresh)
        try await waitUntil("new order persisted") { scanner.debugSnapshot }
        XCTAssertTrue(window.run === review && !window.stale)
        XCTAssertEqual(window.librarySort, sort)
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
        library.permission = .denied
        scanner.activated()
        XCTAssertTrue(window.stale && window.run == nil && window.decisions == nil)
        XCTAssertFalse(window.canDelete)
    }

    func testClosingParentReturnsTheSamePausedRunToBackground() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        library.holdFilename = true
        let scanner = try makeScanner(library)
        defer { library.releaseFilename() }
        let assets = assets(for: library)
        scanner.start(after: .zero)
        try await supplyAssets(assets, to: library)
        try await waitUntil("background scan waiting for its asset") { library.pendingFilename != nil }
        let background = try XCTUnwrap(scanner.run)

        let (parent, window) = makeWindow(.photos(library, assets, "All Photos", nil, false), scanner: scanner)
        defer { window.window?.close() }
        window.present()
        try await waitUntil("foreground takes ownership") { window.run != nil }
        XCTAssertTrue(window.run === background)
        XCTAssertNil(scanner.run)
        background.paused = true

        parent.close()
        XCTAssertTrue(scanner.run === background)
        XCTAssertFalse(background.paused)
        XCTAssertFalse(background.stopped)
        library.releaseFilename()
        try await waitUntil("returned run completes in the background") { background.finished && scanner.run == nil }
        XCTAssertTrue(background.snapshotPersisted)
        XCTAssertEqual(library.loads.count, 1)
    }

    func testUnavailableLibraryStopsTheActiveScan() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        scanner.start(after: .zero)
        let assets = assets(for: library)
        try await supplyAssets(assets, to: library)
        try await waitUntil("background scan starts") { scanner.run != nil }

        library.isAvailable = false
        scanner.activated()

        XCTAssertNil(scanner.run)
        XCTAssertEqual(scanner.statusText, cleanupText("backgroundLibraryChanged"))
    }

    func testUnavailableLibraryAutomaticallyResumesAfterPhotoKitRecovers() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library, availabilityRetryDelay: .milliseconds(10))
        scanner.start(after: .zero)
        try await supplyAssets(assets(for: library), to: library)
        try await waitUntil("background scan starts") { scanner.run != nil }

        library.isAvailable = false
        library.availabilityHandler?()
        try await waitUntil("library becomes unavailable") {
            scanner.statusText == cleanupText("backgroundLibraryChanged") && scanner.run == nil
        }

        let loadsBeforeRecovery = library.loads.count
        library.identifier = "background-cleanup-recovered-\(UUID())"
        library.isAvailable = true
        try await waitUntil("background scan resumes after recovery") {
            library.loads.count > loadsBeforeRecovery
        }
    }

    func testRapidPermissionRecoveryBypassesActivationCooldown() async throws {
        let library = Library()
        let scanner = try makeScanner(library)
        scanner.start(after: .zero)
        scanner.activated()
        try await waitUntil("initial background read") { library.loads.count == 1 }
        library.permission = .denied
        scanner.activated()
        library.loads[0].finish([], assets(for: library))
        XCTAssertNil(scanner.run)
        library.permission = .allowed
        scanner.activated()
        try await waitUntil("permission restored", timeout: .seconds(1)) { library.loads.count == 2 }
        XCTAssertEqual(library.authorizations, 0)
        XCTAssertTrue(library.analysisRequests.isEmpty)
    }

    func testActivationRechecksCompletedBackgroundSnapshotInsideCooldown() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let initial = assets(for: library)
        let current = OSAllocatedUnfairLock(initialState: true)
        initial.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([1]), changes: { _ in nil }, isCurrent: { current.withLock { $0 } })
        scanner.start(after: .zero)
        scanner.activated()
        try await supplyAssets(initial, to: library)
        try await waitUntil("saved background snapshot") { scanner.debugSnapshot }
        current.withLock { $0 = false }
        scanner.activated()
        try await waitUntil("expired snapshot refreshed without notification", timeout: .seconds(1)) { library.loads.count == 2 }
    }

    func testWakeRechecksSnapshotEvenIfAppStaysInBackground() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let initial = assets(for: library)
        let current = OSAllocatedUnfairLock(initialState: true)
        initial.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([1]), changes: { _ in nil }, isCurrent: { current.withLock { $0 } })
        scanner.start(after: .zero)
        try await supplyAssets(initial, to: library)
        try await waitUntil("initial background snapshot") { scanner.debugSnapshot }
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(library.loads.count, 1)
        current.withLock { $0 = false }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil("expired snapshot after wake", timeout: .seconds(1)) { library.loads.count == 2 }
    }

    func testLibrarySwitchDuringLoadDiscardsOldCallbackAndStartsFreshRead() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        scanner.start(after: .zero)
        try await waitUntil("initial background read") { library.loads.count == 1 }
        let old = assets(for: library)
        library.identifier = "replacement-\(UUID())"
        library.loads[0].finish([], old)
        XCTAssertNil(scanner.run)
        try await waitUntil("read replacement library without another notification", timeout: .seconds(1)) { library.loads.count == 2 }
        library.loads[1].finish([], assets(for: library))
        XCTAssertEqual(scanner.run?.namespace, "photos:" + library.identifier)
        try await waitUntil("new snapshot published") { scanner.debugSnapshot }
        XCTAssertEqual(library.analysisRequests, ["0"])
    }

    func testMissingLibraryIdentityRetriesWithoutReadingUnidentifiedAssets() async throws {
        let library = Library()
        let scanner = try makeScanner(library, availabilityRetryDelay: .milliseconds(20), changeRecoveryDelay: .milliseconds(40))
        let identifier = library.identifier
        library.identifier = ""
        scanner.start(after: .zero)
        try await waitUntil("missing identity") { scanner.statusText == cleanupText("backgroundLibraryChanged") }
        XCTAssertTrue(library.loads.isEmpty)
        library.identifier = identifier
        try await waitUntil("identifier becomes available", timeout: .seconds(1)) { library.loads.count == 1 }
        XCTAssertNil(scanner.run)
    }

    func testContinuousNotificationsCannotPostponePendingRetryIndefinitely() async throws {
        let library = Library()
        let scanner = try makeScanner(library, debounce: .milliseconds(100))
        scanner.start(after: .zero)
        try await waitUntil("initial read") { library.loads.count == 1 }
        library.loads[0].finish([], FakeAssets(count: 0))
        let changed = try XCTUnwrap(library.changeHandler)
        for _ in 0..<12 {
            changed(nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(library.loads.count, 2, "Repeated notifications must share the scheduled retry")
    }

    func testIndependentForegroundWaitsForCancelledBackgroundScanToDrain() async throws {
        let library = Library()
        library.holdFilename = true
        let scanner = try makeScanner(library)
        defer { library.releaseFilename() }
        scanner.start(after: .zero)
        try await supplyAssets(assets(for: library), to: library)
        try await waitUntil("background scan waiting for its asset") { library.pendingFilename != nil }
        let background = try XCTUnwrap(scanner.run)

        let filtered = CleanupSource.photos(library, FakeAssets(count: 0), "Search results", nil, true)
        let (parent, window) = makeWindow(filtered, scanner: scanner)
        defer { parent.close() }
        window.present()
        try await waitUntil("foreground requests background cancellation") { background.stopped || window.run != nil }
        XCTAssertTrue(background.stopped)
        // The provider still owes a filename. Cancellation alone cannot release this ticket.
        XCTAssertTrue(background.isExecuting)
        XCTAssertNil(window.run)

        library.releaseFilename()
        try await waitUntil("independent foreground run begins") { window.run != nil }
        XCTAssertFalse(background.isExecuting)
        XCTAssertNil(scanner.run)
        XCTAssertFalse(window.run === background)
        try await waitUntil("independent foreground scan completes") { window.run?.finished == true }

        try await waitUntil("background resumes while search results stay open") { library.loads.count == 2 }
        let load = try XCTUnwrap(library.loads.last)
        XCTAssertNil(load.album)
        library.analysisImage = try makeImage()
        load.finish([], assets(for: library))
        try await waitUntil("independent review permits a background snapshot") {
            scanner.statusText == cleanupText("backgroundReady") && scanner.run == nil
        }
        XCTAssertEqual(scanner.progress?.checked, 1)
        XCTAssertEqual(scanner.progress?.analyzed, 1)
        XCTAssertEqual(window.run?.total, 0)
        XCTAssertNotNil(window.run?.update, "Pending review checks must still be able to refresh the window")
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testOpeningManagedWindowRecoversAfterBackgroundHistoryUnavailable() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        scanner.start(after: .zero)
        for attempt in 1...5 {
            try await waitUntil("stale load attempt \(attempt)") { library.loads.count == attempt }
            let stale = FakeAssets(count: 1, modificationDate: Date(timeIntervalSince1970: 42))
            stale.cleanupHistory = CleanupHistory(scope: "all:\(sort.key.rawValue):reverse",
                libraryIdentifier: library.identifier, token: Data([UInt8(attempt)]),
                changes: { _ in [] }, isCurrent: { false })
            library.loads.last?.finish([], stale)
        }
        try await waitUntil("background stops after consecutive history changes") {
            scanner.statusText == cleanupText("backgroundHistoryUnavailable") && scanner.run == nil
        }

        let current = assets(for: library)
        let (parent, window) = makeWindow(.photos(library, current, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        window.present()
        try await waitUntil("managed window starts and finishes fresh scan") {
            window.run?.finished == true
        }
        XCTAssertFalse(window.stale)
        XCTAssertEqual(window.run?.completed, 1)
        XCTAssertTrue(window.run?.snapshotPersisted == true)
    }

    func testBackgroundScannerAutomaticallyRecoversAfterChangeCooldown() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(30))
        scanner.start(after: .zero)
        for attempt in 1...5 {
            try await waitUntil("stale load attempt \(attempt)") { library.loads.count == attempt }
            let stale = FakeAssets(count: 1, modificationDate: Date(timeIntervalSince1970: 42))
            stale.cleanupHistory = CleanupHistory(scope: "all:\(sort.key.rawValue):reverse",
                libraryIdentifier: library.identifier, token: Data([UInt8(attempt)]),
                changes: { _ in [] }, isCurrent: { false })
            library.loads.last?.finish([], stale)
        }
        try await waitUntil("background enters cooldown") {
            scanner.statusText == cleanupText("backgroundHistoryUnavailable") && scanner.run == nil
        }

        try await waitUntil("background automatically retries after cooldown") { library.loads.count == 6 }
        let current = assets(for: library)
        library.loads.last?.finish([], current)
        try await waitUntil("recovered background scan completes") {
            scanner.statusText == cleanupText("backgroundReady") && scanner.run == nil
        }
        let ticket = await scanner.index.begin(namespace: "photos:\(library.identifier)")
        let saved = try await scanner.index.snapshot(ticket: ticket)
        await scanner.index.end(ticket)
        XCTAssertEqual(saved?.token, try XCTUnwrap(current.cleanupHistory).token)
    }

    func testClosingWindowBeforeBackgroundStartupKeepsObservingTheLibrary() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("window completes before deferred startup") { window.run?.finished == true }
        window.finish(nil)
        try await waitUntil("snapshot handoff") { scanner.statusText == cleanupText("backgroundReady") }
        XCTAssertTrue(library.isObserving)
        XCTAssertTrue(library.loads.isEmpty)
    }

    func testChangeWhileWindowIsOpeningDoesNotStrandTheScanner() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let lagging = assets(for: library)
        lagging.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(lagging.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([0]), changes: { _ in nil }, isCurrent: { false })
        let (parent, window) = makeWindow(.photos(library, lagging, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        window.libraryChanged()
        XCTAssertNotEqual(window.notice.stringValue, cleanupText("changed"))
        try await supplyAssets(assets(for: library), to: library)
        try await waitUntil("fresh window snapshot") { window.run?.finished == true && !window.stale }
        XCTAssertTrue(window.run?.snapshotPersisted == true)
        XCTAssertEqual(library.loads.count, 1)
        XCTAssertNil(scanner.run)
    }

    func testRetentionChangeResumesOpenReviewAfterIndexDrains() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        let original = window.run
        await scanner.stopForIndexChange()
        XCTAssertTrue(window.stale && !window.canDelete)
        XCTAssertTrue(library.loads.isEmpty)
        try await scanner.index.applyRetention(.forever)
        NotificationCenter.default.post(name: CleanupStorage.didChangeIndex, object: nil)
        try await waitUntil("window reopens index after retention change", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], assets(for: library))
        try await waitUntil("window restores its scope") { !window.stale && window.run?.finished == true }
        XCTAssertFalse(original === window.run)
        XCTAssertTrue(window.run?.snapshotPersisted == true)
        XCTAssertNil(scanner.run)
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testUnavailableLibraryRestoresOpenReviewWithoutReadingWhileOffline() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library, availabilityRetryDelay: .milliseconds(20))
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        library.isAvailable = false
        library.availabilityHandler?()
        try await waitUntil("availability event") { scanner.statusText == cleanupText("backgroundLibraryChanged") }
        XCTAssertTrue(window.stale && !window.canDelete)
        window.libraryChanged()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(library.loads.isEmpty)
        library.isAvailable = true
        try await waitUntil("same library becomes available", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], assets(for: library))
        try await waitUntil("same review recovers") { !window.stale && window.run?.finished == true }
        XCTAssertNil(scanner.run)
        XCTAssertEqual(library.loads.count, 1)
    }

    func testAvailabilityLossDetectedByActiveReadCanRecoverBeforeObserverFires() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        library.holdFilename = true
        let scanner = try makeScanner(library, availabilityRetryDelay: .milliseconds(20))
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { library.releaseFilename(); parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("pending read") { library.pendingFilename != nil }
        library.isAvailable = false
        library.releaseFilename()
        try await waitUntil("read interrupted", timeout: .seconds(2)) { window.stale }
        XCTAssertFalse(window.canDelete)
        library.isAvailable = true
        try await waitUntil("retry interrupted read", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], assets(for: library))
        try await waitUntil("recovered review") { !window.stale && window.run?.finished == true }
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testDisablingBackgroundDuringAvailabilityLossCancelsRecoveryNotice() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        var enabled = true
        let scanner = try makeScanner(library, enabled: { enabled }, availabilityRetryDelay: .milliseconds(20))
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        library.isAvailable = false
        library.availabilityHandler?()
        try await waitUntil("window interrupted") { window.stale }
        enabled = false
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        library.isAvailable = true
        window.libraryChanged()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(library.loads.isEmpty)
        XCTAssertNotEqual(window.notice.stringValue, cleanupText("retryingChanges"))
        enabled = true
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        try await waitUntil("background re-enabled", timeout: .seconds(2)) { library.loads.count == 1 }
    }

    func testActivationRechecksWindowHistoryEvenInsideCooldown() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let initial = assets(for: library)
        let (parent, window) = makeWindow(.photos(library, initial, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        scanner.activated()
        XCTAssertFalse(window.stale)
        initial.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([1]), changes: { _ in nil }, isCurrent: { false })
        scanner.activated()
        try await waitUntil("activation catches a missed notification", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], assets(for: library))
        try await waitUntil("window recovers after activation") { !window.stale && window.run?.finished == true }
        XCTAssertNil(scanner.run)
    }

    func testSwitchingLibrariesRevokesOpenReviewWithoutBlockingNewLibrary() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        library.identifier = "replacement-\(UUID())"
        scanner.activated()
        XCTAssertTrue(window.stale && !window.canDelete && window.run == nil && window.decisions == nil)
        try await waitUntil("new library can scan independently", timeout: .seconds(2)) { library.loads.count == 1 }
        library.loads[0].finish([], assets(for: library))
        try await waitUntil("new library snapshot saved") { scanner.debugSnapshot }
        XCTAssertNil(window.run, "Never retarget the previous review to another library")
        let (nextParent, nextWindow) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { nextParent.close() }
        nextWindow.present()
        try await waitUntil("open the replacement library") { nextWindow.run != nil || nextWindow.stale }
        XCTAssertEqual(nextWindow.run?.namespace, "photos:" + library.identifier)
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testAllPhotosWindowReceivesChangesOutsideTheParentAlbum() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library)
        let initial = assets(for: library)
        let (parent, window) = makeWindow(.photos(library, initial, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }

        // A viewer scoped to an album can suppress a notification for a photo
        // outside that album, even while Cleanup is reviewing All Photos.
        let changed = try XCTUnwrap(library.changeHandler)
        changed(nil)
        XCTAssertFalse(window.stale, "An unchanged history should not interrupt review")
        let next = FakeAssets(count: 2, modificationDate: Date(timeIntervalSince1970: 42))
        next.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([2]), delta: { _ in CleanupDelta(inserted: ["1"]) },
            isCurrent: { true })
        initial.cleanupHistory = next.cleanupHistory
        changed(nil)
        XCTAssertTrue(window.stale)
        try await supplyAssets(next, to: library)
        try await waitUntil("the window handles the background notification") {
            !window.stale && window.run?.finished == true
        }
        XCTAssertEqual(window.run?.completed, 2)
        XCTAssertTrue(window.run?.snapshotPersisted == true)
        XCTAssertEqual(library.loads.count, 1)
        XCTAssertNil(scanner.run)
    }

    func testOpenWindowRecoversAfterRepeatedChangesWithoutAnotherNotification() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        library.identity = LibraryResourceIdentity([.init(type: 1, format: "png", digest: SHA256.hash(data: Data([42])))])
        let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(80))
        let initial = assets(for: library)
        let (parent, window) = makeWindow(.photos(library, initial, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        window.window?.orderOut(nil)

        try await exhaustWindowRetries(window, library: library)
        window.libraryChanged()
        window.libraryChanged()
        XCTAssertTrue(window.stale)
        XCTAssertFalse(window.canDelete)
        XCTAssertEqual(window.notice.stringValue, cleanupText("retryingChanges"))
        XCTAssertFalse(window.debugProgressText.contains(cleanupText("stopped")))
        XCTAssertEqual(library.loads.count, 3)
        try await waitUntil("one automatic retry while the window remains hidden") { library.loads.count == 4 }
        XCTAssertNil(scanner.run)
        XCTAssertEqual(scanner.debugRunCount, 1)
        let next = FakeAssets(count: 2, modificationDate: Date(timeIntervalSince1970: 42))
        next.cleanupHistory = CleanupHistory(scope: try XCTUnwrap(initial.cleanupHistory).scope,
            libraryIdentifier: library.identifier, token: Data([2]), delta: { _ in CleanupDelta(inserted: ["1"]) },
            isCurrent: { true })
        library.loads.last?.finish([], next)
        try await waitUntil("new photo compared and saved") { !window.stale && window.run?.finished == true }
        XCTAssertEqual(window.run?.completed, 2)
        XCTAssertEqual(window.run?.refreshedCount, 1)
        XCTAssertEqual(window.run?.analyzed, 1)
        XCTAssertEqual(window.run?.session.duplicates.values.first?.count, 2)
        XCTAssertTrue(window.decisions?.staged.isEmpty == true)
        XCTAssertTrue(window.run?.snapshotPersisted == true)
        XCTAssertTrue(window.notice.stringValue.isEmpty)
        XCTAssertEqual(library.loads.count, 4)
        XCTAssertNil(scanner.run)
    }

    func testTurningOffBackgroundScanningCancelsOpenWindowRetry() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        var enabled = true
        let scanner = try makeScanner(library, enabled: { enabled }, changeRecoveryDelay: .milliseconds(50))
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        try await exhaustWindowRetries(window, library: library)
        XCTAssertEqual(window.notice.stringValue, cleanupText("retryingChanges"))
        enabled = false
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(library.loads.count, 3)
        XCTAssertTrue(window.stale)
        XCTAssertEqual(window.notice.stringValue, cleanupText("changing"))
        enabled = true
        NotificationCenter.default.post(name: CleanupStorage.backgroundScanDidChange, object: nil)
        try await waitUntil("re-enabling background scanning resumes the open window") { library.loads.count == 4 }
        library.loads.last?.finish([], assets(for: library))
        try await waitUntil("re-enabled window publishes current results") { window.run?.finished == true && !window.stale }
    }

    func testClosingDuringCooldownHandsOffOnceAndCancelsWindowRetry() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(100))
        let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        scanner.start(after: .seconds(30))
        window.present()
        try await waitUntil("initial window snapshot") { window.run?.finished == true }
        try await exhaustWindowRetries(window, library: library)
        window.finish(nil)
        try await waitUntil("background takes over after close") { library.loads.count == 4 }
        library.loads.last?.finish([], assets(for: library))
        try await waitUntil("background publishes after close") { scanner.debugSnapshot }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(library.loads.count, 4)
        XCTAssertEqual(scanner.debugRunCount, 0)
        XCTAssertEqual(scanner.index.debugDiagnostics().peakTickets, 1)
    }

    func testDelayedRetryRechecksPermissionAndLibraryBeforeLoading() async throws {
        for revokePermission in [true, false] {
            let library = Library()
            library.analysisImage = try makeImage()
            let scanner = try makeScanner(library, debounce: .milliseconds(200), changeRecoveryDelay: .milliseconds(80))
            let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
            defer { parent.close() }
            scanner.start(after: .seconds(30))
            window.present()
            try await waitUntil("initial window snapshot") { window.run?.finished == true }
            try await exhaustWindowRetries(window, library: library)
            if revokePermission { library.permission = .denied }
            else { library.identifier = "another-library" }
            try await waitUntil("discard previous library") { window.run == nil }
            XCTAssertTrue(window.stale && window.rows.isEmpty && !window.canDelete)
            XCTAssertNil(window.decisions)
            XCTAssertEqual(library.loads.count, 3)
            XCTAssertEqual(library.authorizations, 0)
            if !revokePermission {
                try await waitUntil("replacement library read belongs to the background scanner") { library.loads.count == 4 }
                library.loads[3].finish([], assets(for: library))
                XCTAssertEqual(scanner.run?.namespace, "photos:another-library")
                XCTAssertNil(window.run)
            }
        }
    }

    func testManualPauseAndStopSurviveNotificationsWithBackgroundEnabled() async throws {
        for pause in [true, false] {
            let library = Library()
            library.holdFilename = true
            let scanner = try makeScanner(library, changeRecoveryDelay: .milliseconds(10))
            let (parent, window) = makeWindow(.photos(library, assets(for: library), "All Photos", nil, false), scanner: scanner)
            defer { library.releaseFilename(); parent.close() }
            scanner.start(after: .seconds(30))
            window.present()
            try await waitUntil("active review") { library.pendingFilename != nil }
            if pause { window.run?.paused = true }
            else { window.performReviewAction("stop") }
            window.libraryChanged()
            library.releaseFilename()
            window.libraryChanged()
            await scanner.stopForIndexChange()
            NotificationCenter.default.post(name: CleanupStorage.didChangeIndex, object: nil)
            scanner.activated()
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertTrue(window.stale && !window.refreshingLibrary && !window.canDelete)
            XCTAssertTrue(library.loads.isEmpty)
            XCTAssertNil(scanner.run)
        }
    }

    private func exhaustWindowRetries(_ window: CleanupWindowController, library: Library) async throws {
        window.libraryChanged()
        for attempt in 1...3 {
            try await waitUntil("window reload \(attempt)") { library.loads.count == attempt }
            // PhotoKit drops the history when another sync arrives during the fetch.
            library.loads.last?.finish([], FakeAssets(count: 1))
        }
    }

    func testOpeningWindowWithLaggingAllPhotosStillTakesFreshBackgroundRun() async throws {
        let library = Library()
        library.analysisImage = try makeImage()
        library.holdFilename = true
        let scanner = try makeScanner(library)
        defer { library.releaseFilename() }
        scanner.start(after: .zero)
        try await supplyAssets(assets(for: library), to: library)
        try await waitUntil("background scan waiting for its asset") { library.pendingFilename != nil }
        let background = try XCTUnwrap(scanner.run)

        let lagging = FakeAssets(count: 1, modificationDate: Date(timeIntervalSince1970: 42))
        lagging.cleanupHistory = CleanupHistory(scope: "all:\(sort.key.rawValue):reverse",
            libraryIdentifier: library.identifier, token: Data([0]),
            changes: { _ in [] }, isCurrent: { false })
        let (parent, window) = makeWindow(.photos(library, lagging, "All Photos", nil, false), scanner: scanner)
        defer { parent.close() }
        window.present()
        try await waitUntil("window adopts the newer background run") { window.run != nil }
        XCTAssertTrue(window.run === background)
        XCTAssertNil(scanner.run)
        XCTAssertFalse(background.stopped)
        library.releaseFilename()
        try await waitUntil("adopted run finishes") { background.finished }
        XCTAssertTrue(background.snapshotPersisted)
    }

    private func makeScanner(_ library: Library,
                             enabled: @escaping @MainActor () -> Bool = { true },
                             providerFactory: (@MainActor () -> SystemLibraryProviding)? = nil,
                             defaultSort: (@MainActor () -> LibrarySortOrder)? = nil,
                             debounce: Duration = .milliseconds(1),
                             availabilityRetryDelay: Duration = .seconds(1),
                             changeRecoveryDelay: Duration = .seconds(60),
                             onRoot: (URL) -> Void = { _ in }) throws -> CleanupBackgroundScanner {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        onRoot(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let index = CleanupIndex(root: root.appendingPathComponent("index"), retention: .sevenDays,
                                 trash: { try FileManager.default.removeItem(at: $0) })
        let scanner = CleanupBackgroundScanner(provider: providerFactory == nil ? library : nil,
                                               providerFactory: providerFactory, index: index, enabled: enabled,
                                               retention: { .sevenDays }, sort: defaultSort ?? { [sort] in sort }, debounce: debounce,
                                               availabilityRetryDelay: availabilityRetryDelay,
                                               changeRecoveryDelay: changeRecoveryDelay)
        addTeardownBlock {
            await Self.stop(scanner)
            try FileManager.default.removeItem(at: root)
        }
        return scanner
    }

    private static func stop(_ scanner: CleanupBackgroundScanner) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !scanner.finishBeforeTermination(reply: { continuation.resume() }) { continuation.resume() }
        }
    }

    private func assets(for library: Library) -> FakeAssets {
        let assets = FakeAssets(count: 1, modificationDate: Date(timeIntervalSince1970: 42))
        let token = Data([1])
        assets.cleanupHistory = CleanupHistory(scope: "all:\(sort.key.rawValue):reverse", libraryIdentifier: library.identifier,
            token: token, changes: { $0 == token ? [] : nil }, isCurrent: { true })
        return assets
    }

    private func supplyAssets(_ assets: FakeAssets, to library: Library) async throws {
        try await waitUntil("all photos load") { !library.loads.isEmpty }
        let load = try XCTUnwrap(library.loads.first)
        XCTAssertNil(load.album)
        XCTAssertEqual(load.sort, sort)
        load.finish([], assets)
    }

    private func makeWindow(_ source: CleanupSource, scanner: CleanupBackgroundScanner) -> (NSWindow, CleanupWindowController) {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let review = CleanupLibraryReview(source: source, index: scanner.index)
        let window = CleanupWindowController(parent: parent, library: review) { _ in }
        window.backgroundScanner = scanner
        window.librarySort = sort
        return (parent, window)
    }

    private func waitUntil(_ description: String, timeout: Duration = .seconds(10), file: StaticString = #filePath, line: UInt = #line,
                           _ ready: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !ready() {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func makeImage() throws -> CGImage {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for i in 0..<bitmap.bytesPerPlane { bitmap.bitmapData?[i] = UInt8(truncatingIfNeeded: i * 17) }
        return try XCTUnwrap(bitmap.cgImage)
    }

    private final class Library: SystemLibraryProviding {
        var identifier = "background-cleanup-\(UUID())"
        var cleanupNamespace: String? { identifier }
        var permission = LibraryPermission.allowed
        var hasLimitedAccess = false
        var isAvailable = true
        var authorizations = 0
        var authorization: ((LibraryPermission) -> Void)?
        var availabilityHandler: (() -> Void)?
        var changeHandler: ((Set<String>?) -> Void)?
        var isObserving: Bool { changeHandler != nil }
        var loads: [(album: String?, sort: LibrarySortOrder, finish: ([LibraryAlbum], LibraryAssets) -> Void)] = []
        var analysisRequests = [String]()
        var featureRequests = [String]()
        var requestedNetwork = false
        var analysisImage: CGImage?
        var identity: LibraryResourceIdentity?
        var holdFilename = false
        var pendingFilename: ((String?) -> Void)?

        func authorize(_ completion: @escaping (LibraryPermission) -> Void) {
            authorizations += 1
            authorization = completion
        }
        func observeAvailability(_ changed: @escaping () -> Void) { availabilityHandler = changed }
        func stopAvailabilityObservation() { availabilityHandler = nil }
        func observe(_ changed: @escaping (Set<String>?) -> Void) { changeHandler = changed }
        func stop() { changeHandler = nil }
        func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed }
        func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
            load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
        }
        func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
            loads.append((albumID, sort, completion))
        }
        func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
            if holdFilename { pendingFilename = completion }
            else { completion("fixture.jpg") }
        }
        func releaseFilename() {
            holdFilename = false
            let completion = pendingFilename
            pendingFilename = nil
            completion?("fixture.jpg")
        }
        func reviewCandidate(for item: LibraryImageItem) async -> String? { "fixture" }
        func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity? { identity }
        func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                     resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
            analysisRequests.append(item.id)
            if size.width == CleanupScanner.analysisMaxPixel { featureRequests.append(item.id) }
            if network { requestedNetwork = true }
            completion(analysisImage.map { .image($0, final: true) } ?? .failure, nil)
            return Int32(analysisRequests.count)
        }
        func cancel(_ request: Int32) {}
    }
}
#endif
