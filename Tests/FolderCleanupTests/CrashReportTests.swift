import XCTest
@testable import Flipic

final class CrashReportTests: XCTestCase {
    func testCrashFilenameUsesExactExecutableName() {
        let report = "New-Viewer-2026-11-17-101231.ips"
        XCTAssertNotNil(CrashReporter.date(fromName: report, executable: "New-Viewer"))
        XCTAssertNil(CrashReporter.date(fromName: report, executable: "Viewer"))
        XCTAssertNil(CrashReporter.date(fromName: "New-Viewer-2026-11-17.ips", executable: "New-Viewer"))
        XCTAssertNil(CrashReporter.date(fromName: report + ".bak", executable: "New-Viewer"))
    }

    func testOptOutAndTestLaunches() {
        XCTAssertTrue(CrashReporter.disabledByEnvironment(env: ["FLIPIC_QUIET_TEST": "1"], args: ["Flipic"]))
        XCTAssertTrue(CrashReporter.disabledByEnvironment(env: [:], args: ["Flipic", "--cardmarktest", "x"]))
        XCTAssertFalse(CrashReporter.disabledByEnvironment(env: [:], args: ["Flipic", "a.jpg"]))
    }

    func testEndpointRequiresConfiguration() {
        XCTAssertNil(CrashReporter.endpoint(env: [:]))
        let url = "http://127.0.0.1:9/crash"
        XCTAssertEqual(CrashReporter.endpoint(env: ["FLIPIC_CRASH_URL": url]), url)
    }
}
