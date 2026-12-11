import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum PhotoSearchIndexSelfTest {
    static func run(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("search-index", isDirectory: true)
        let trash = directory.appendingPathComponent("trashed-index", isDirectory: true)
        let clock = Clock()
        let day: TimeInterval = 24 * 60 * 60
        let source = PhotoSearchIndex.Source.photos("fixture")
        let otherSource = PhotoSearchIndex.Source.photos("another fixture")
        let index = PhotoSearchIndex(root: root, now: { clock.now })
        let first = index.open(source)
        let scan = try require(first.beginScan())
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
        let repeated = try require(second.beginScan())
        let restored = await repeated.analysis(asset: "a", version: "1")
        let transient = await repeated.analysis(asset: "transient", version: "1")
        check(restored?.categories == ["train"] && restored?.text == "boarding pass" && transient == nil,
              "persistent search can update categories while keeping fast OCR in memory and preserving native text")
        let stale = await repeated.analysis(asset: "a", version: "2")
        let failed = await repeated.analysis(asset: "failed", version: "1")
        let empty = await repeated.analysis(asset: "empty", version: "1")
        check(stale == nil && failed == nil && empty?.categories == [] && empty?.text == "",
              "versions invalidate recognition and empty success differs from failure")
        let unrelated = reopened.open(otherSource)
        let unrelatedScan = try require(unrelated.beginScan())
        let isolated = await unrelatedScan.analysis(asset: "a", version: "1")
        check(isolated == nil, "persistent search isolates sources with identical asset IDs")
        unrelated.close()

        let anotherWindow = reopened.open(source)
        second.close()
        clock.advance(8 * day)
        try await reopened.applyRetention(.sevenDays)
        let activeScan = try require(anotherWindow.beginScan())
        let stillActive = await activeScan.analysis(asset: "a", version: "1")
        check(stillActive != nil, "retention protects sources until their last window closes")
        anotherWindow.close()
        try await reopened.maintain()
        let afterExpiry = reopened.open(source)
        let expiredScan = try require(afterExpiry.beginScan())
        let expired = await expiredScan.analysis(asset: "a", version: "1")
        check(expired == nil, "retention expires a closed source based on last open")

        await expiredScan.remember(.init(text: "fixture contents"), asset: "a", version: "1")
        try await reopened.applyRetention(.disabled)
        let disabledScan = afterExpiry.beginScan()
        check(disabledScan == nil && !FileManager.default.fileExists(atPath: root.path)
              && FileManager.default.fileExists(atPath: trash.path),
              "disabling moves the dedicated root and prevents disk scans")
        try await reopened.applyRetention(.forever)
        await expiredScan.remember(.init(text: "stale scan"), asset: "a", version: "1")
        let cleanScan = try require(afterExpiry.beginScan())
        let clean = await cleanScan.analysis(asset: "a", version: "1")
        check(clean == nil, "re-enabling cannot resurrect a scan from before disabling")
        afterExpiry.close()

        let blockedRoot = directory.appendingPathComponent("blocked-index", isDirectory: true)
        let recoveredRoot = directory.appendingPathComponent("recovered-index", isDirectory: true)
        let allowTrash = Clock()
        let blocked = PhotoSearchIndex(root: blockedRoot, now: { clock.now }, trash: { url in
            guard allowTrash.now.timeIntervalSince1970 > 0 else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: recoveredRoot)
        })
        let open = blocked.open(source)
        let beforeFailure = try require(open.beginScan())
        await beforeFailure.remember(.init(text: "blocked"), asset: "a", version: "1")
        var reportedFailure = false
        do { try await blocked.applyRetention(.disabled) } catch { reportedFailure = true }
        let afterFailure = open.beginScan()
        let blockedRead = await beforeFailure.analysis(asset: "a", version: "1")
        check(reportedFailure && afterFailure == nil && blockedRead == nil
              && FileManager.default.fileExists(atPath: blockedRoot.path),
              "trash failure is reported and the index stays disabled")
        reportedFailure = false
        do { try await blocked.applyRetention(.forever) } catch { reportedFailure = true }
        check(reportedFailure && open.beginScan() == nil, "a failed trash also blocks re-enabling")
        allowTrash.advance(1)
        try await blocked.applyRetention(.disabled)
        check(!FileManager.default.fileExists(atPath: blockedRoot.path)
              && FileManager.default.fileExists(atPath: recoveredRoot.path), "disabled retention can retry trash")
        open.close()

        try await exerciseExpiry(in: directory, check: check)
        try await exerciseDiskReclamation(in: directory, check: check)
        try await exerciseDiskLimit(in: directory, check: check)
        try await exerciseFullDiskCleanup(in: directory, check: check)
        try await exercisePhotosDeletions(in: directory, check: check)
        try await exerciseOwnership(in: directory, check: check)
        try await exerciseFolderSearch(in: directory, check: check)
        try await exercisePinnedSource(in: directory, check: check)
        try await exerciseLibrarySearch(in: directory, check: check)
    }

    private static func exercisePhotosDeletions(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("photos-deletions", isDirectory: true)
        let source = PhotoSearchIndex.Source.photos("deletion fixture")
        let other = PhotoSearchIndex.Source.photos("another deletion fixture")
        let oldToken = Data([1])
        let newToken = Data([2])

        func seed() async throws {
            let index = PhotoSearchIndex(root: root)
            for key in [source, other] {
                let lease = index.open(key)
                let scan = try require(lease.beginScan())
                try await lease.synchronizePhotos { _ in .init(token: oldToken, deleted: []) }
                await scan.remember(.init(text: "deleted text"), asset: "gone", version: "1")
                await scan.remember(.init(text: "unchanged text"), asset: "kept", version: "1")
                lease.close()
            }
        }
        try await seed()
        let index = PhotoSearchIndex(root: root)
        let lease = index.open(source)
        let scan = try require(lease.beginScan())
        try await lease.synchronizePhotos { previous in
            guard previous == oldToken else { throw CocoaError(.fileReadCorruptFile) }
            return .init(token: newToken, deleted: ["gone"])
        }
        await scan.remember(.init(text: "late recognition"), asset: "gone", version: "1")
        let refreshed = try require(lease.beginScan())
        let deleted = await refreshed.analysis(asset: "gone", version: "1")
        let kept = await refreshed.analysis(asset: "kept", version: "1")
        let otherLease = index.open(other)
        let unrelated = try require(otherLease.beginScan())
        await unrelated.remember(.init(text: "still active"), asset: "new", version: "1")
        let otherResult = await unrelated.analysis(asset: "gone", version: "1")
        let independentWrite = await unrelated.analysis(asset: "new", version: "1")
        check(deleted == nil && kept?.text == "unchanged text" && otherResult?.text == "deleted text"
              && independentWrite?.text == "still active",
              "Photos deletions remove only the confirmed asset from its durable namespace after reopening")
        try await lease.synchronizePhotos { previous in
            guard previous == newToken else { throw CocoaError(.fileReadCorruptFile) }
            return .init(token: Data([3]), deleted: [], reset: true)
        }
        let resetScan = try require(lease.beginScan())
        let afterReset = await resetScan.analysis(asset: "kept", version: "1")
        check(afterReset == nil, "an expired Photos change history clears unverifiable recognition")
        otherLease.close()
    }

    private static func exerciseDiskLimit(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("bounded-index", isDirectory: true)
        let limit = 128 * 1024
        let index = PhotoSearchIndex(root: root, retention: .forever, databaseByteLimit: limit)
        let lease = index.open(.photos("bounded source"))
        let scan = try require(lease.beginScan())
        let content = String(repeating: "a", count: 32 * 1024)
        for id in 0..<6 {
            await scan.remember(.init(text: content), asset: String(id), version: "1")
        }
        let first = await scan.analysis(asset: "0", version: "1")
        let last = await scan.analysis(asset: "5", version: "1")
        lease.close()
        check(first?.text == content && last == nil,
              "the disk limit preserves existing recognition when new writes no longer fit")
    }

    private static func exerciseFullDiskCleanup(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("full-index", isDirectory: true)
        let file = root.appendingPathComponent("recognition.sqlite3")
        let clock = Clock()
        let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now }, databaseByteLimit: 64 * 1024)
        let expired = index.open(.photos("full expired source"))
        let expiredScan = try require(expired.beginScan())
        await expiredScan.remember(.init(text: String(repeating: "a", count: 36 * 1024)), asset: "large", version: "1")
        expired.close()
        let survivor = index.open(.photos("full surviving source"))
        let survivorScan = try require(survivor.beginScan())
        await survivorScan.remember(.init(text: "small"), asset: "small", version: "1")
        let oversized = index.open(.photos(String(repeating: "b", count: 256 * 1024)))
        let rejected = try require(oversized.beginScan())
        let onDisk = await rejected.prepared()
        await rejected.remember(.init(text: "overflow"), asset: "oversized", version: "1")
        let liveRead = await survivorScan.analysis(asset: "small", version: "1")
        check(onDisk == nil && liveRead?.text == "small",
              "a source that cannot fit falls back to memory and leaves other cache reads available")
        clock.advance(8 * 24 * 60 * 60)
        var succeeded = true
        do { try await index.maintain() } catch { succeeded = false }
        let size = try require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        check(succeeded && size < 32 * 1024, "an unpersisted source cannot block expiry and reclamation (database: \(size) bytes)")
        oversized.close()
    }

    private static func exerciseDiskReclamation(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("reclaim-index", isDirectory: true)
        let file = root.appendingPathComponent("recognition.sqlite3")
        let clock = Clock()
        let index = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now })
        let expired = index.open(.photos("expiring source"))
        let scan = try require(expired.beginScan())
        await scan.remember(.init(text: String(repeating: "a", count: 512 * 1024)), asset: "large", version: "1")
        expired.close()
        let active = index.open(.photos("active source"))
        let activeScan = try require(active.beginScan())
        await activeScan.remember(.init(text: "keep"), asset: "small", version: "1")
        clock.advance(8 * 24 * 60 * 60)
        try await index.maintain()
        let survivor = await activeScan.analysis(asset: "small", version: "1")
        let size = try require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        check(survivor?.text == "keep" && size < 64 * 1024,
              "retention reclaims expired index bytes while preserving an open source (database: \(size) bytes)")
    }

    private static func exerciseExpiry(in directory: URL, check: (Bool, String) -> Void) async throws {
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
                let scan = try require(lease.beginScan())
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
        let activeScan = try require(secondWindow.beginScan())
        let saved = await activeScan.analysis(asset: "a", version: "1")
        check(saved?.text == "recognition", "an already-open source renews without expiry or writes from closed scans")
        secondWindow.close()

        let overdueWindow = index.open(overdue)
        let overdueScan = try require(overdueWindow.beginScan())
        let overdueData = await overdueScan.analysis(asset: "a", version: "1")
        check(overdueData == nil, "reopening an overdue source purges it before renewing its last-open time")
        overdueWindow.close()

        try await index.maintain()
        try await index.applyRetention(.forever)
        let startupWindow = index.open(startup)
        let startupScan = try require(startupWindow.beginScan())
        let startupData = await startupScan.analysis(asset: "a", version: "1")
        check(startupData == nil, "startup maintenance purges expired sources before any new search opens them")
        startupWindow.close()
        let visitedWindow = index.open(visited)
        let visitedScan = try require(visitedWindow.beginScan())
        let visitedData = await visitedScan.analysis(asset: "a", version: "1")
        check(visitedData?.text == "recognition", "opening without a search renews retention")
        visitedWindow.close()

        let leapRoot = directory.appendingPathComponent("calendar-index", isDirectory: true)
        let start = try require(ISO8601DateFormatter().date(from: "2023-03-01T12:00:00Z"))
        let leapClock = Clock(time: start.timeIntervalSince1970)
        let yearly = PhotoSearchIndex(root: leapRoot, retention: .oneYear, now: { leapClock.now })
        let yearStart = yearly.open(startup)
        let seedYear = try require(yearStart.beginScan())
        await seedYear.remember(.init(text: "leap year"), asset: "a", version: "1")
        yearStart.close()
        leapClock.advance(366 * day)
        try await yearly.maintain()
        let anniversary = yearly.open(startup)
        let anniversaryScan = try require(anniversary.beginScan())
        let yearData = await anniversaryScan.analysis(asset: "a", version: "1")
        check(yearData?.text == "leap year", "one year uses the calendar anniversary across leap day")
        anniversary.close()
    }

    private static func exerciseOwnership(in directory: URL, check: (Bool, String) -> Void) async throws {
        let parent = directory.appendingPathComponent("ownership", isDirectory: true)
        let root = parent.appendingPathComponent("index", isDirectory: true)
        let trash = parent.appendingPathComponent("trashed", isDirectory: true)
        let clock = Clock()
        let moveToTrash: @Sendable (URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: trash) }
        let source = PhotoSearchIndex.Source.photos("ownership fixture")
        let owner = PhotoSearchIndex(root: root, now: { clock.now }, requireProcessLock: true, trash: moveToTrash)
        check(!FileManager.default.fileExists(atPath: parent.path), "the owner lock is established lazily")
        let ownerWindow = owner.open(source)
        let ownerRequest = try require(ownerWindow.beginScan())
        let ownerScan = try require(await ownerRequest.prepared())
        await ownerScan.remember(.init(text: "owner result"), asset: "a", version: "1")
        let secondary = PhotoSearchIndex(root: root, retention: .sevenDays, now: { clock.now },
                                         requireProcessLock: true, trash: moveToTrash)
        let secondaryWindow = secondary.open(source)
        let secondaryRequest = try require(secondaryWindow.beginScan())
        let secondaryScan = await secondaryRequest.prepared()
        let secondaryResult = await secondaryRequest.analysis(asset: "a", version: "1")
        await secondaryRequest.remember(.init(text: "secondary result"), asset: "a", version: "1")
        let ownerResult = await ownerScan.analysis(asset: "a", version: "1")
        check(secondaryScan == nil && secondaryResult == nil && ownerResult?.text == "owner result",
              "a secondary owner cannot access recognition even with an outstanding scan ticket")
        ownerWindow.close()
        clock.advance(8 * 24 * 60 * 60)
        var maintenanceBlocked = false
        do { try await secondary.maintain() } catch { maintenanceBlocked = true }
        try await owner.applyRetention(.disabled)
        var settingsBlocked = false
        do { try await secondary.applyRetention(.forever) } catch { settingsBlocked = true }
        let afterDisable = await secondaryRequest.prepared()
        check(maintenanceBlocked && settingsBlocked && afterDisable == nil
              && FileManager.default.fileExists(atPath: trash.path)
              && !FileManager.default.fileExists(atPath: root.path),
              "the owner keeps its lock after trashing and blocks secondary maintenance and retention changes")
        secondaryWindow.close()
    }

    private static func exercisePinnedSource(in directory: URL, check: (Bool, String) -> Void) async throws {
        func image(_ value: UInt8, at url: URL) throws {
            let pixel = Data([value, value, value, 255])
            let provider = try require(CGDataProvider(data: pixel as CFData))
            let cgImage = try require(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                                              bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                              provider: provider, decode: nil, shouldInterpolate: false,
                                              intent: .defaultIntent))
            let output = try require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, cgImage, nil)
            guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        }
        func firstComponent(_ image: CGImage?) -> UInt8? {
            guard let image, let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                     bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return context.data?.load(as: UInt8.self)
        }

        let dark = directory.appendingPathComponent("dark.png")
        let light = directory.appendingPathComponent("light.png")
        let link = directory.appendingPathComponent("linked.png")
        try image(0, at: dark)
        try image(255, at: light)
        let fileManager = FileManager.default
        try fileManager.createSymbolicLink(at: link, withDestinationURL: dark)
        let pinned = try require(FileImageSource(link))
        try fileManager.removeItem(at: link)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: light)
        let decoded = PhotoSearchVision.thumbnail(from: pinned)
        let unrelated = PhotoSearchVision.thumbnail(from: try require(FileImageSource(link)))
        try fileManager.removeItem(at: link)
        try fileManager.createSymbolicLink(at: link, withDestinationURL: dark)
        check(firstComponent(decoded) == 0 && firstComponent(unrelated) == 255,
              "production thumbnail decoding remains bound to the target opened before a symlink ABA")
    }

    private static func exerciseFolderSearch(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("folder-index", isDirectory: true)
        let input = directory.appendingPathComponent("inputs", isDirectory: true)
        let other = directory.appendingPathComponent("other-inputs", isDirectory: true)
        for folder in [input, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let photo = input.appendingPathComponent("photo.jpg")
        let limitedPhoto = input.appendingPathComponent("limited.jpg").standardizedFileURL
        let otherPhoto = other.appendingPathComponent(photo.lastPathComponent)
        try Data([1]).write(to: photo)
        try Data([1]).write(to: limitedPhoto)
        try FileManager.default.linkItem(at: photo, to: otherPhoto)

        func seed() async {
            let model = FolderModel(photoSearchIndex: PhotoSearchIndex(root: root))
            model.open(url: photo)
            let engine = EpiczPhotoSearch(labelsURL: nil) { url, _ in
                url == limitedPhoto ? .init(categories: nil, text: "Temporary text", isTextLimited: true)
                    : .init(text: "Synthetic OCR Text")
            }
            let results = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                                urls: model.photoSearchCandidates,
                                                                indexSource: model.photoSearchIndexSource)
            check(results == [photo.standardizedFileURL], "folder search writes successful local recognition")
            let limited = await EpiczPhotoSearchSelfTest.collect(engine, query: "temporary", mode: .text,
                                                                urls: model.photoSearchCandidates,
                                                                indexSource: model.photoSearchIndexSource)
            check(limited == [limitedPhoto], "folder search finds limited OCR in memory")
            model.clear()
        }
        await seed()

        let model = FolderModel(photoSearchIndex: PhotoSearchIndex(root: root))
        model.open(url: input)
        let engine = EpiczPhotoSearch(labelsURL: nil) { _, _ in .init() }
        let results = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                            urls: model.photoSearchCandidates,
                                                            indexSource: model.photoSearchIndexSource)
        check(results == [photo.standardizedFileURL], "folder search restores OCR with a new engine and store")
        let limited = await EpiczPhotoSearchSelfTest.collect(engine, query: "temporary", mode: .text,
                                                            urls: model.photoSearchCandidates,
                                                            indexSource: model.photoSearchIndexSource)
        check(limited.isEmpty, "folder search does not store limited OCR")
        model.open(url: other)
        let isolated = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                             urls: model.photoSearchCandidates,
                                                             indexSource: model.photoSearchIndexSource)
        check(isolated.isEmpty, "folder search isolates hard links with the same asset name and stamp")
        try Data([2]).write(to: photo, options: .atomic)
        model.open(url: input)
        let invalidated = await EpiczPhotoSearchSelfTest.collect(engine, query: "synthetic", mode: .text,
                                                                 urls: model.photoSearchCandidates,
                                                                 indexSource: model.photoSearchIndexSource)
        check(invalidated.isEmpty, "folder search rejects persisted data after an atomic file replacement")
        model.clear()
    }

    private static func exerciseLibrarySearch(in directory: URL, check: (Bool, String) -> Void) async throws {
        let root = directory.appendingPathComponent("library-index", isDirectory: true)
        let source = PhotoSearchIndex.Source.photos("system fixture")
        let date = Date(timeIntervalSince1970: 1)
        let dimensions = CGSize(width: 100, height: 100)
        let asset = LibraryImageItem(id: "asset", pixelSize: dimensions, modificationDate: date)
        let cloud = LibraryImageItem(id: "cloud", pixelSize: dimensions, modificationDate: date)
        let undated = LibraryImageItem(id: "undated", pixelSize: dimensions, modificationDate: nil)
        let limited = LibraryImageItem(id: "limited", pixelSize: dimensions, modificationDate: date)

        func seed() async {
            let lease = PhotoSearchIndex(root: root).open(source)
            let engine = LibrarySearchEngine(indexSource: { lease }, analyzer: { item, _ in
                if item == cloud { return .init(filename: "cloud-only.jpg") }
                if item == limited { return .init(text: "Temporary text", isTextLimited: true) }
                return .init(text: "Recovered OCR", filename: "old filename.jpg")
            })
            let matches = await libraryMatches(engine, items: [asset, cloud, undated], query: "recovered")
            check(matches == [asset.id, undated.id], "Photos searches fresh local recognition")
            let limitedMatches = await libraryMatches(engine, items: [asset, limited], query: "temporary")
            check(limitedMatches == [limited.id], "Photos search finds limited OCR in memory")
            lease.close()
        }
        await seed()

        let lease = PhotoSearchIndex(root: root).open(source)
        let reopened = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in .init(filename: "new filename.jpg") })
        let matches = await libraryMatches(reopened, items: [asset, cloud, undated], query: "recovered")
        check(matches == [asset.id], "Photos reopens recognition for local versioned assets only")
        let limitedMatches = await libraryMatches(reopened, items: [asset, limited], query: "temporary")
        check(limitedMatches.isEmpty, "Photos search does not store limited OCR")
        let oldName = await libraryMatches(reopened, items: [asset, cloud], query: "old filename")
        let newName = await libraryMatches(reopened, items: [asset, cloud], query: "new filename")
        check(oldName.isEmpty && newName == [asset.id], "Photos reads the current filename separately from persisted recognition")
        let changed = LibraryImageItem(id: asset.id, pixelSize: dimensions, modificationDate: date.addingTimeInterval(1))
        let changedMatches = await libraryMatches(reopened, items: [changed], query: "recovered")
        check(changedMatches.isEmpty, "Photos invalidates recognition after an asset version changes")
        let revoked = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in nil })
        let inaccessible = await libraryMatches(revoked, items: [asset], query: "recovered")
        check(inaccessible.isEmpty, "Photos rejects a persisted hit when current access cannot be verified")
        var currentLibrary = lease
        let differentAlbum = LibrarySearchEngine(indexSource: { currentLibrary }, readIndexMetadata: { _ in .init(filename: nil) })
        let albumMatches = await libraryMatches(differentAlbum, items: [asset], query: "recovered")
        let outOfScope = await libraryMatches(differentAlbum, items: [cloud], query: "recovered")
        check(albumMatches == [asset.id] && outOfScope.isEmpty, "Photos shares valid local recognition across album scopes")
        currentLibrary = PhotoSearchIndex(root: root).open(.photos("a different All Photos collection"))
        let otherMatches = await libraryMatches(differentAlbum, items: [asset], query: "recovered")
        check(otherMatches.isEmpty, "switching Photos libraries isolates memory and disk even with identical local asset IDs and versions")
        let added = LibraryImageItem(id: "added", pixelSize: dimensions, modificationDate: date)
        let updated = LibrarySearchEngine(indexSource: { lease }, analyzer: { _, _ in .init(text: "latest") })
        let updates = await libraryMatches(updated, items: [changed, added], query: "latest")
        let afterUpdates = LibrarySearchEngine(indexSource: { lease }, readIndexMetadata: { _ in .init(filename: nil) })
        let updatedMatches = await libraryMatches(afterUpdates, items: [changed, added], query: "latest")
        let obsoleteMatches = await libraryMatches(afterUpdates, items: [asset], query: "recovered")
        check(updates == [changed.id, added.id] && updatedMatches == updates && obsoleteMatches.isEmpty,
              "edited and newly added assets persist their own recognition without serving the obsolete revision")
        currentLibrary.close()
        lease.close()
    }

    private static func libraryMatches(_ engine: LibrarySearchEngine, items: [LibraryImageItem], query: String) async -> Set<String> {
        await withCheckedContinuation { continuation in
            var matches: Set<String> = []
            engine.search(query: query, mode: .text, items: items) { _, event in
                switch event {
                case .progress(let item, let isMatch, _, _, _):
                    if isMatch { matches.insert(item.id) }
                case .finished:
                    continuation.resume(returning: matches)
                }
            }
        }
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: TimeInterval

        init(time: TimeInterval = 0) { self.time = time }

        var now: Date { lock.withLock { Date(timeIntervalSince1970: time) } }
        func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }
}
