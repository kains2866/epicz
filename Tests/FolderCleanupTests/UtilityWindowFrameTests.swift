import AppKit
import XCTest
@testable import Flipic

@MainActor
final class UtilityWindowFrameTests: XCTestCase {
    func testRemovedDisplayAndMinimumSize() {
        let screen = NSRect(x: -1280, y: 36, width: 1280, height: 744)
        let minimum = NSSize(width: 640, height: 420)
        for old in [NSRect(x: 1600, y: 200, width: 200, height: 100),
                    NSRect(x: -2200, y: -700, width: 2600, height: 1600)] {
            let fitted = UtilityWindowFrame.fit(old, in: screen, minimum: minimum, occupied: [])
            XCTAssertTrue(screen.contains(fitted))
            XCTAssertGreaterThanOrEqual(fitted.width, minimum.width)
            XCTAssertGreaterThanOrEqual(fitted.height, minimum.height)
        }
    }

    func testConcurrentFramesRemainVisibleAtDifferentScales() {
        for scale: CGFloat in [1, 2] {
            let screen = NSRect(x: 0, y: 0, width: 2560 / scale, height: 1440 / scale)
            let original = NSRect(x: 10, y: 0, width: 1040, height: 720)
            let minimum = NSSize(width: 640, height: 420)
            let frame = UtilityWindowFrame.fit(original, in: screen, minimum: minimum, occupied: [original])
            XCTAssertTrue(screen.contains(frame))
            XCTAssertNotEqual(frame.origin, original.origin)
            XCTAssertEqual(frame.size, original.size)
        }
    }

    func testFullDisplayPrimaryLeavesRoomForTwoMoreWindows() {
        let screen = NSRect(x: 0, y: 24, width: 1280, height: 696)
        let minimum = NSSize(width: 640, height: 420)
        let second = UtilityWindowFrame.fit(screen, in: screen, minimum: minimum, occupied: [screen])
        let third = UtilityWindowFrame.fit(screen, in: screen, minimum: minimum, occupied: [screen, second])
        XCTAssertTrue(screen.contains(second) && screen.contains(third))
        XCTAssertNotEqual(second.origin, screen.origin)
        XCTAssertNotEqual(third.origin, second.origin)
        XCTAssertNotEqual(third.origin, screen.origin)
    }
}
