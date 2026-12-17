import XCTest
import CleanupCore

final class CleanupIdentityTests: XCTestCase {
    func testHardLinksUseCanonicalPathsWithoutChangingContentOrStoringFilenames() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder"), alias = root.appendingPathComponent("alias")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
        let a = folder.appendingPathComponent("portrait.jpg"), b = root.appendingPathComponent("portrait.jpg")
        try Data([1, 2, 3]).write(to: a)
        func read(_ url: URL) throws -> CleanupResourceIdentity {
            try XCTUnwrap(CleanupResourceIdentity(url: url, role: "still", format: "jpeg"))
        }
        let original = try read(a)
        try fm.linkItem(at: a, to: b)
        let linked = try read(a), other = try read(b)
        XCTAssertFalse(original.isCurrent)
        XCTAssertNotEqual(linked.id, other.id)
        XCTAssertEqual(linked.id, try read(alias.appendingPathComponent(a.lastPathComponent)).id)
        XCTAssertFalse(linked.id.contains(a.lastPathComponent))
        XCTAssertEqual(linked.version, original.version)
        XCTAssertEqual(linked.version, other.version)
        try fm.removeItem(at: b)
        XCTAssertFalse(linked.isCurrent)
        XCTAssertEqual(try read(a).id, original.id)
    }

    func testOrderMultiplicityRoleFormatAndBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 7, count: 1_048_577).write(to: url)
        func resource(_ role: String, _ format: String) throws -> CleanupResourceIdentity {
            try XCTUnwrap(CleanupResourceIdentity(url: url, role: role, format: format))
        }
        let image = try resource("still", "jpg"), raw = try resource("raw", "nef")
        let digest = CleanupResourceIdentity.digest
        let original = try XCTUnwrap(digest([image, raw]))
        XCTAssertEqual(original, digest([raw, image]))
        XCTAssertNotEqual(original, digest([image, raw, raw]))
        XCTAssertNotEqual(original, digest([image, try resource("linked", "nef")]))
        XCTAssertNotEqual(original, digest([image, try resource("raw", "dng")]))
        XCTAssertNil(digest([]))
        var changed = Data(repeating: 7, count: 1_048_577)
        changed[1_048_576] = 8
        try changed.write(to: url, options: .atomic)
        XCTAssertNil(digest([image, raw]))
        let updated = try XCTUnwrap(digest([try resource("still", "jpg"), try resource("raw", "nef")]))
        XCTAssertNotEqual(original, updated)
    }
}
