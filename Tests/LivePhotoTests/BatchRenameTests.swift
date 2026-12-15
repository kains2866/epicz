import XCTest
@testable import Flipic

final class BatchRenameTests: XCTestCase {
    func testSequenceContinuesPastInt32Max() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let urls = ["a.jpg", "b.jpg"].map { folder.appendingPathComponent($0) }
        for url in urls { try Data("fixture".utf8).write(to: url) }
        let result = BatchRenameEngine.execute(items: urls.map { ImageItem(url: $0) },
                                               template: "frame_{seq}_{seq4}", startSeq: Int(Int32.max))
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.newNameMap[urls[0]], "frame_2147483647_2147483647.jpg")
        XCTAssertEqual(result.newNameMap[urls[1]], "frame_2147483648_2147483648.jpg")
        let empty = BatchRenameEngine.Meta(date: "", time: "", camera: "", focal: "")
        XCTAssertEqual(BatchRenameEngine.expand(template: "{camera}", url: urls[1], seq: Int(Int32.max) + 1,
                                                meta: empty), "2147483648")
        XCTAssertEqual(BatchRenameEngine.expand(template: "{seq}-{seq4}", url: urls[0], seq: 7), "007-0007")
    }
}
