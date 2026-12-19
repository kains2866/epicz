import AppKit
import CleanupCore
import XCTest
import CryptoKit
@testable import Flipic

final class CleanupFolderIdentityTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func file(_ name: String, _ text: String = "image") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func snapshot(_ image: URL, _ companions: [URL] = []) throws -> CleanupFolderResources {
        let unit = CleanupUnit(primary: image, companions: companions, fileSize: 0, modified: nil)
        return try XCTUnwrap(CleanupFolderResources(unit: unit, knownPhotoFiles: FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)))
    }

    func testEqualJPEGWithDifferentRAWOrMovieAndOneSidedXMP() throws {
        let a = try file("a.jpg"), b = try file("b.jpg")
        let ar = try file("a.nef", "aaa"), br = try file("b.nef", "bbb")
        let first = try snapshot(a, [ar]), second = try snapshot(b, [br])
        XCTAssertEqual(first.candidate, second.candidate)
        XCTAssertNotEqual(try XCTUnwrap(first.digest()), try XCTUnwrap(second.digest()))
        _ = try file("b.nef", "aaa")
        let movie = try file("a.MOV", "one")
        _ = try file("b.MOV", "two")
        XCTAssertNotEqual(try XCTUnwrap(snapshot(a, [ar]).digest()), try XCTUnwrap(snapshot(b, [br]).digest()))
        _ = try file("b.MOV", "one")
        let plain = try snapshot(a, [ar])
        XCTAssertEqual(try XCTUnwrap(plain.digest()), try snapshot(b, [br]).digest())
        let xmp = try file("a.XMP", "side")
        XCTAssertNil(plain.digest())
        let group = try snapshot(a, [ar])
        XCTAssertEqual(Set(group.urls), [a, ar, movie, xmp])
        XCTAssertEqual(group.bytes, 15)
        XCTAssertNotEqual(group.version, plain.version)
        XCTAssertNotEqual(try XCTUnwrap(group.digest()), try snapshot(b, [br]).digest())
        try FileManager.default.removeItem(at: xmp)
        XCTAssertNil(group.digest())
    }

    @MainActor func testKeptStandaloneRAWProtectsItsLaterBundle() throws {
        for withSidecar in [false, true] {
            let stem = withSidecar ? "with-sidecar" : "without-sidecar"
            let raw = try file(stem + ".nef")
            if withSidecar { _ = try file(stem + ".xmp", "metadata") }
            let standalone = try snapshot(raw)
            let rawKey = CleanupKey(id: "files:" + standalone.id, version: standalone.version)
            let bundle = try snapshot(file(stem + ".jpg"), [raw])
            let bundleKey = CleanupKey(id: "files:" + bundle.id, version: bundle.version)
            let item = CleanupDeletionItem(key: bundleKey, bytes: bundle.bytes, resources: bundle.companionResources)
            let decisions = try CleanupDecisions(directory: nil)
            try decisions.setStaged(true, for: [bundleKey])
            try decisions.retain([rawKey])
            let final = CleanupDeletionPlan(items: [item], groups: [], requested: [bundleKey], decisions: decisions, mode: .review)
            XCTAssertTrue(final.keys.isEmpty)
            try decisions.setStaged(false, for: [bundleKey])
            let manual = CleanupDeletionPlan(items: [item], groups: [], requested: [bundleKey], decisions: decisions, allowKeepOverride: true)
            XCTAssertTrue(manual.keys.isEmpty)
            XCTAssertTrue(decisions.isKept(rawKey))
        }
    }

    func testAmbiguousAndMissingResourcesFailClosed() throws {
        let image = try file("a.jpg"), raw = try file("a.nef"), xmp = try file("a.xmp")
        let unit = CleanupUnit(primary: image, companions: [raw], fileSize: 0, modified: nil)
        let other = try file("a.arw")
        XCTAssertNil(CleanupFolderResources(unit: unit, knownPhotoFiles: [image, raw, other, xmp]))
        try FileManager.default.removeItem(at: other)
        try FileManager.default.removeItem(at: raw)
        XCTAssertNil(CleanupFolderResources(unit: unit, knownPhotoFiles: [image, raw, xmp]))
    }

    func testSharedSidecarAndStaleListingCannotProducePartialIdentity() throws {
        let image = try file("still.jpg"), other = try file("still.png"), xmp = try file("still.xmp")
        let unit = CleanupUnit(primary: image, companions: [], fileSize: 0, modified: nil)
        XCTAssertNil(CleanupFolderResources(unit: unit, knownPhotoFiles: [image, other, xmp]))
        try FileManager.default.removeItem(at: other)
        try FileManager.default.removeItem(at: xmp)
        XCTAssertNil(CleanupFolderResources(unit: unit, knownPhotoFiles: [image, xmp]))
        try FileManager.default.createSymbolicLink(at: xmp, withDestinationURL: image)
        XCTAssertNil(CleanupFolderResources(unit: unit, knownPhotoFiles: [image, xmp]))
    }

    func testRenameHardLinkAndReplacement() throws {
        let a = try file("a.jpg"), b = root.appendingPathComponent("b.jpg")
        let initial = try snapshot(a), digest = try XCTUnwrap(initial.digest())
        try FileManager.default.moveItem(at: a, to: b)
        let renamed = try snapshot(b)
        XCTAssertEqual(initial.version, renamed.version)
        XCTAssertEqual(initial.id, renamed.id)
        XCTAssertEqual(digest, renamed.digest())
        try FileManager.default.linkItem(at: b, to: a)
        let first = try snapshot(a), second = try snapshot(b)
        XCTAssertTrue(first.hardLink && second.hardLink)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.candidate, second.candidate)
        XCTAssertEqual(first.digest(), digest)
        XCTAssertEqual(second.digest(), digest)
        try Data("other".utf8).write(to: a, options: .atomic)
        XCTAssertNotEqual(try snapshot(a).id, initial.id)
        XCTAssertNil(initial.digest())
        XCTAssertNil(first.digest())
        XCTAssertNil(second.digest())
    }

    @MainActor func testScanIncludesBothHardLinksAndAnIndependentCopy() async throws {
        let a = root.appendingPathComponent("a.jpg"), b = root.appendingPathComponent("b.jpg")
        let c = root.appendingPathComponent("copy.jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        try bytes.write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        try bytes.write(to: c)
        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        let scan = CleanupRun(.folder(folder), full: false, index: CleanupIndex(root: nil))
        defer { scan.cancel() }
        scan.start()
        for _ in 0..<500 where !scan.finished { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(scan.finished)
        XCTAssertEqual(scan.total, 3)
        XCTAssertEqual(scan.session.checked, 3)
        XCTAssertEqual(scan.verified, 3)
        XCTAssertEqual(scan.session.duplicates.count, 1)
        let group = try XCTUnwrap(scan.session.duplicates.values.first)
        XCTAssertEqual(Set(group.compactMap { scan.photos[$0]?.name }), ["a.jpg", "b.jpg", "copy.jpg"])
        XCTAssertEqual(Set(group.filter { scan.photos[$0]?.file?.hardLink == true }).count, 2)
        let decisions = try CleanupDecisions(directory: nil)
        let linked = try XCTUnwrap(scan.photos.values.first { $0.name == "a.jpg" })
        let copy = try XCTUnwrap(scan.photos.values.first { $0.name == "copy.jpg" })
        try decisions.setStaged(true, for: [copy.key])
        XCTAssertEqual(CleanupReviewState.pendingBytes(for: decisions.staged, run: scan, decisions: decisions), Int64(bytes.count))
        try decisions.setStaged(true, for: [linked.key])
        XCTAssertNil(CleanupReviewState.pendingBytes(for: decisions.staged, run: scan, decisions: decisions))
        try decisions.undo()
        try decisions.setStaged(true, for: [.init(id: copy.id, version: "obsolete")])
        XCTAssertNil(CleanupReviewState.pendingBytes(for: decisions.staged, run: scan, decisions: decisions))
    }

    @MainActor func testStagingCountsIncludeKeptPhotosAndExcludeLockedCompanions() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for index in 0..<5 {
            try bytes.write(to: root.appendingPathComponent("copy-\(index).png"))
            _ = try file("copy-\(index).xmp", "metadata")
        }
        let folder = FolderModel()
        XCTAssertTrue(folder.open(url: root))
        let run = CleanupRun(.folder(folder), full: false, index: CleanupIndex(root: nil))
        defer { run.cancel() }
        run.start()
        for _ in 0..<1000 where !run.finished { try await Task.sleep(for: .milliseconds(10)) }
        let keys = run.order.compactMap { run.photos[$0]?.key }
        guard run.finished, keys.count == 5 else { return XCTFail("Expected five verified bundles") }
        let sidecar = try XCTUnwrap(run.photos[keys[0].id]?.file?.companionIDs.first)
        let store = try CleanupDecisions(directory: nil)
        try store.setDecision(.keepBoth, between: keys[1], and: keys[2])
        try store.setLocked(true, for: keys[2])
        try store.setStaged(true, for: [keys[3]])
        try store.setLocked(true, for: keys[4])
        try store.setLocked(true, for: CleanupKey(id: sidecar, version: "prior"))
        let ids = Set(run.order).union(["missing"])
        let blocked = CleanupWindowController.stagingCounts(for: ids, run: run, decisions: store)
        XCTAssertEqual(blocked.eligible, 3)
        XCTAssertEqual(blocked.excluded, ["unverified": 1, "pending": 1, "protectedCompanion": 1])
        try store.undo()
        let available = CleanupWindowController.stagingCounts(for: ids, run: run, decisions: store)
        XCTAssertEqual(available.eligible, 4)
        XCTAssertEqual(available.excluded, ["unverified": 1, "pending": 1])
        XCTAssertEqual(store.staged, [keys[3]])
    }

    @MainActor func testPendingSizeRejectsSharedResourcesAndOverflow() throws {
        let store = try CleanupDecisions(directory: nil)
        let first = CleanupKey(id: "files:A", version: "1"), second = CleanupKey(id: "files:B", version: "1")
        let sidecar = CleanupResource(id: "files:XMP", bytes: 0)
        let a = CleanupDeletionItem(key: first, bytes: 300, resources: [sidecar])
        let b = CleanupDeletionItem(key: second, bytes: 200)
        func size(_ items: [CleanupDeletionItem], owners: [String: [String]] = [:], others: Set<String> = []) -> Int64? {
            CleanupReviewState.bundleBytes(items, companionOwners: owners, decisions: store, isPrimary: others.contains)
        }
        XCTAssertEqual(size([a, b]), 500)
        XCTAssertNil(size([a], owners: [sidecar.id: [first.id, second.id]]))
        XCTAssertNil(size([a], others: [sidecar.id]))
        XCTAssertNil(size([a, .init(key: second, bytes: 200, resources: [sidecar])]))
        XCTAssertNil(size([a, .init(key: second, bytes: Int64.max)]))
        XCTAssertNil(size([.init(key: second, bytes: nil)]))
        try store.setLocked(true, for: CleanupKey(id: sidecar.id, version: "1"))
        XCTAssertNil(size([a]))
    }

    func testPhotoKitDigestPreservesResourceCounts() throws {
        let hash = SHA256.hash(data: Data([42]))
        let a = LibraryResourceFingerprint(type: 1, format: "public.jpeg", digest: hash)
        let b = LibraryResourceFingerprint(type: 9, format: "public.movie", digest: hash)
        let digest = try XCTUnwrap(LibraryResourceIdentity([a, b])?.stableDigest)
        XCTAssertEqual(digest, LibraryResourceIdentity([b, a])?.stableDigest)
        XCTAssertNotEqual(digest, LibraryResourceIdentity([a, b, a])?.stableDigest)
    }
}
