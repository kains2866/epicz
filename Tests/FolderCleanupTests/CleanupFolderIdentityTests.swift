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
        XCTAssertTrue(try snapshot(a).hardLink)
        XCTAssertEqual(try snapshot(a).id, try snapshot(b).id)
        try Data("other".utf8).write(to: a, options: .atomic)
        XCTAssertNotEqual(try snapshot(a).id, initial.id)
        XCTAssertNil(initial.digest())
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
