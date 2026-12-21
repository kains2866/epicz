import XCTest
@testable import CleanupCore

final class BackgroundBudgetTests: XCTestCase {
    func testBudget() {
        XCTAssertEqual([8, 16, 32, 64].map { backgroundMiB(physicalMiB: $0 * 1024) }, [128, 256, 256, 256])
    }

    func testPressureEdgesAndIndependentUserPause() {
        var budget = BackgroundBudget()
        XCTAssertEqual(budget.delay(at: 0), .run)
        budget.interact(at: 1)
        XCTAssertEqual(budget.delay(at: 2), .slow(50))
        XCTAssertEqual(budget.delay(at: 3), .run)
        budget.receive(.warning, at: 4)
        XCTAssertEqual(budget.delay(at: 5), .slow(200))
        budget.receive(.critical, at: 6)
        XCTAssertEqual(budget.delay(at: 90), .hold)
        budget.receive(.normal, at: 91)
        budget.receive(.normal, at: 99)
        XCTAssertEqual(budget.delay(at: 100), .hold)
        XCTAssertEqual(budget.delay(at: 101), .slow(200))
        XCTAssertEqual(budget.delay(at: 111), .run)
        XCTAssertEqual(budget.delay(at: 111, paused: true), .hold)
    }

    func testReentryAndHandoff() {
        var budget = BackgroundBudget()
        budget.receive(.critical, at: 0)
        budget.receive(.normal, at: 5)
        budget.receive(.warning, at: 9)
        budget.receive(.normal, at: 10)
        XCTAssertEqual(budget.delay(at: 19), .hold)
        XCTAssertEqual(budget.delay(at: 19, background: false), .run)
        XCTAssertEqual(budget.delay(at: 19, background: false, paused: true), .hold)
        XCTAssertEqual(budget.delay(at: 20), .slow(200))
    }

    func testCriticalRecoveryHasAFiniteWakeInterval() {
        var budget = BackgroundBudget()
        budget.receive(.critical, at: 0)
        XCTAssertNil(budget.recoveryDeadline(at: 0))
        budget.receive(.normal, at: 1)
        XCTAssertEqual(budget.recoveryDeadline(at: 1), 11)
        XCTAssertNil(budget.recoveryDeadline(at: 11))
        XCTAssertEqual(budget.delay(at: 1), .hold)
        XCTAssertEqual(budget.delay(at: 10), .hold)
        XCTAssertEqual(budget.delay(at: 11), .slow(200))
        XCTAssertEqual(budget.delay(at: 21), .run)
    }
}
