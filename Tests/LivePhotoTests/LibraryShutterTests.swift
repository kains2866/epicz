import XCTest
@testable import Flipic

final class LibraryShutterTests: XCTestCase {
    func testShutterTimeFormatting() {
        for (seconds, expected) in [(0.8, "0.8 s"), (0.6, "0.6 s"), (0.5, "1/2 s"), (1.0 / 125, "1/125 s"),
                                    (1.0, "1.0 s"), (1.3, "1.3 s"), (0.999, "0.999 s")] {
            XCTAssertEqual(ExifReader.shutterText(seconds, locale: Locale(identifier: "en_US")), expected)
        }
        for invalid in [0, -1, Double.infinity, -.infinity, .nan] { XCTAssertNil(ExifReader.shutterText(invalid)) }
        XCTAssertEqual(ExifReader.shutterText(0.8, locale: Locale(identifier: "fr_FR")), "0,8 s")
    }
}
