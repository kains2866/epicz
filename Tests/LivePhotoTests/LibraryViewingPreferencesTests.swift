#if DEBUG
import AppKit
import Photos
import XCTest
@testable import Flipic

final class LibraryViewingPreferencesTests: XCTestCase {
    func testHDRRequestUsesAvailablePhotoKitSupportWithoutEnablingNetwork() {
        for hdr in [false, true] {
            let options = SystemPhotoLibrarySource.imageRequestOptions(hdr: hdr)
            XCTAssertFalse(options.isNetworkAccessAllowed)
            if #available(macOS 14, *), options.responds(to: NSSelectorFromString("preferHDR")) {
                let hasSetter = options.responds(to: NSSelectorFromString("setPreferHDR:"))
                XCTAssertEqual(options.value(forKey: "preferHDR") as? Bool, hdr && hasSetter)
            }
        }
    }

    @MainActor func testFollowingAndOverriddenSort() async {
        _ = NSApplication.shared
        XCTAssertEqual(SystemPhotoLibrarySortProgressSelfTest.run(), 0)
    }
}
#endif
