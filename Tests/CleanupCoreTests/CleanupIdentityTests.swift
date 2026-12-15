import XCTest
import CleanupCore

final class CleanupIdentityTests: XCTestCase {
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
