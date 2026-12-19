#if DEBUG
import AppKit
import XCTest
@testable import Flipic

final class LibrarySearchBatchTests: XCTestCase {
    @MainActor func testSelectionWhileNextBatchLoads() async {
        _ = NSApplication.shared
        var checks = 0
        await SystemPhotoLibrarySearchSelfTest.testSearchBatches { result, description in
            checks += 1
            XCTAssertTrue(result, description)
        }
        XCTAssertGreaterThanOrEqual(checks, 10)
    }
}
#endif
