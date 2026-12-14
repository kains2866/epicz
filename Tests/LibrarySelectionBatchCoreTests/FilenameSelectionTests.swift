import XCTest
import LibrarySelectionBatchCore

final class FilenameSelectionTests: XCTestCase {
    private func match(_ list: String, _ names: [String], paired: String? = nil) -> FilenameSelection {
        FilenameSelection(list, raw: ["arw", "nef"], jpeg: ["jpg", "jpeg"]) { add in
            for (index, name) in names.enumerated() {
                add(index, name)
                if index == 0, let paired { add(index, paired) }
            }
        }
    }

    func testPathsUnicodeOrderAndDuplicates() {
        let result = match(" /tmp/CAFE\u{301} one.jpg，C:\\shoot\\A.ARW； a\n、 A.jpg ", ["A.jpg", "café one.JPG"])
        XCTAssertEqual(result.indices, [0, 1])
        XCTAssertEqual(result.duplicates, ["a", "A.jpg"])
        XCTAssertTrue(result.missing.isEmpty)
    }

    func testExactBeforeStemAndMergedAliases() {
        let names = ["IMG_0021.JPG", "IMG_0021.ARW"]
        XCTAssertEqual(match("img_0021.arw", names).indices, [1])
        XCTAssertEqual(match("IMG_0021", names).ambiguous, ["IMG_0021"])
        let result = match("IMG_0021.ARW,IMG_0021,0021", [names[0]], paired: names[1])
        XCTAssertEqual(result.indices, [0])
        XCTAssertEqual(result.duplicates.count, 2)
        XCTAssertTrue(result.ambiguous.isEmpty)
    }

    func testOnlyCrossesJPEGAndRaw() {
        let result = match("p.jpg;q.nef;r.jpg;s.png;t.arw", ["p.ARW", "q.jpeg", "r.png", "s.jpg", "t.nef"])
        XCTAssertEqual(result.indices, [0, 1])
        XCTAssertEqual(result.missing, ["r.jpg", "s.png", "t.arw"])
    }

    func testAmbiguityAndCompleteDigitRuns() {
        let result = match("0021,21,9,Test.JPG,009,client 9", ["A_0021.jpg", "B_0021.jpg", "X009.jpg", "test.jpg", "TEST.jpg", "9.jpg", "x9.jpg"])
        XCTAssertEqual(result.ambiguous, ["0021", "Test.JPG"])
        XCTAssertEqual(result.missing, ["21", "client 9"])
        XCTAssertEqual(result.indices, [2, 5])
    }

    func testStemMayContainDots() {
        XCTAssertEqual(match("Day.01", ["Day.01.jpg"]).indices, [0])
        XCTAssertEqual(match("Day.jpg", ["Day.jpg.png", "Day.arw"]).indices, [1])
    }
}
