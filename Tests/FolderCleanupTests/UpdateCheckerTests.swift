import XCTest
@testable import Flipic

final class UpdateCheckerTests: XCTestCase {
    private let releases = "https://github.com/kains2866/epicz/releases"

    private func result(tag: String = "epicz-v1.0.100", current: String = "1.0.99", extras: [[String: Any]] = [],
                        fields: [String: Any] = [:], asset: [String: Any] = [:]) throws -> UpdateChecker.Result {
        let version = String(tag.dropFirst("epicz-v".count))
        let name = "epicz-\(version).dmg"
        let diskImage: [String: Any] = ["name": name, "state": "uploaded", "size": 1024,
                                        "browser_download_url": "\(releases)/download/\(tag)/\(name)"]
        let release: [String: Any] = ["tag_name": tag, "draft": false, "prerelease": false,
                                      "html_url": "\(releases)/tag/\(tag)",
                                      "assets": [diskImage.merging(["name": "checksums.txt"]) { _, new in new },
                                                  diskImage.merging(asset) { _, new in new }] + extras]
        let data = try JSONSerialization.data(withJSONObject: release.merging(fields) { _, new in new })
        return UpdateChecker.result(for: data, currentVersion: current)
    }

    func testInAppUpdateRequiresExactPublishedAssetsAndANewerBuild() throws {
        let directory = "\(releases)/download/epicz-v1.0.100/"
        func asset(_ name: String) -> [String: Any] {
            ["name": name, "state": "uploaded", "size": 4096, "browser_download_url": directory + name]
        }
        let zip = asset("epicz-1.0.100.zip"), feed = asset("appcast.xml")
        for extras in [[], [zip], [feed], [zip, zip, feed], [zip, feed, feed],
                       [zip, feed.merging(["state": "starter"]) { _, new in new }],
                       [zip.merging(["size": 0]) { _, new in new }, feed],
                       [zip.merging(["browser_download_url": directory + "other.zip"]) { _, new in new }, feed],
                       [zip, feed.merging(["browser_download_url": "https://example.org/appcast.xml"]) { _, new in new }]] {
            guard case .newer(let release) = try result(extras: extras) else { return XCTFail("Keep manual DMG") }
            XCTAssertNil(release.installation)
        }
        guard case .newer(let release) = try result(extras: [feed, zip]) else { return XCTFail("Missing release") }
        let update = try XCTUnwrap(release.installation)
        XCTAssertEqual(update.feed.absoluteString, directory + "appcast.xml")
        XCTAssertEqual(update.archive.absoluteString, directory + "epicz-1.0.100.zip")
        func accepts(_ version: String = "1.0.100", _ build: String = "120", size: UInt64 = 4096, url: URL? = nil) -> Bool {
            update.accepts(version: version, build: build, currentBuild: "119", url: url ?? update.archive, size: size)
        }
        XCTAssertTrue(accepts())
        XCTAssertFalse(accepts("1.0.101"))
        for build in ["119", "118", "0120", "120b", ""] { XCTAssertFalse(accepts("1.0.100", build)) }
        XCTAssertFalse(accepts(size: 4097))
        XCTAssertFalse(accepts(url: release.download))
    }

    func testSelectsVersionedDMGAndReleaseNotesByNumericVersion() throws {
        guard case .newer(let release) = try result() else { return XCTFail("Expected a newer release") }
        XCTAssertEqual(release.version, "1.0.100")
        XCTAssertEqual(release.download.absoluteString, "\(releases)/download/epicz-v1.0.100/epicz-1.0.100.dmg")
        XCTAssertEqual(release.notes.absoluteString, "\(releases)/tag/epicz-v1.0.100")
        for current in ["1.0.100", "1.1.0", "2.0"] {
            guard case .upToDate(let version) = try result(current: current) else { return XCTFail(current) }
            XCTAssertEqual(version, current)
        }
    }

    func testRequiresPublishedStableEpiczRelease() throws {
        for tag in ["v1.0.100", "epicz-v2", "epicz-v2.0.0-beta", "epicz-v2.0.0.1", "epicz-v2..0",
                    "epicz-v2.0.0/other", "epicz-v2.-1.0", "epicz-v2.0.00", "epicz-v2.0.999999999999999999999"] {
            guard case .failed = try result(tag: tag) else { return XCTFail(tag) }
        }
        let invalid: [[String: Any]] = [["draft": true], ["prerelease": true], ["assets": []],
                                        ["html_url": "https://github.com/other/epicz/releases/tag/epicz-v1.0.100"]]
        for fields in invalid {
            guard case .failed = try result(fields: fields) else { return XCTFail("Accepted \(fields)") }
        }
        for payload in ["{}", "not JSON", #"{"version":"9.0.0","download":"file:///untrusted"}"#] {
            guard case .failed = UpdateChecker.result(for: Data(payload.utf8), currentVersion: "1.0.99") else {
                return XCTFail(payload)
            }
        }
    }

    func testRejectsIncompleteOrMisdirectedAssets() throws {
        let path = "/download/epicz-v1.0.100/epicz-1.0.100.dmg"
        let invalid: [[String: Any]] = [
            ["name": "epicz-1.0.99.dmg"], ["state": "starter"], ["size": 0],
            ["browser_download_url": "https://github.com/other/epicz/releases\(path)"],
            ["browser_download_url": "\(releases)\(path)?redirect=1"],
            ["browser_download_url": "\(releases)/download/other/epicz-1.0.100.dmg"],
            ["browser_download_url": "file:///epicz-1.0.100.dmg"],
            ["browser_download_url": "https://github.com.example.org\(path)"]
        ]
        for asset in invalid {
            guard case .failed = try result(asset: asset) else { return XCTFail("Accepted \(asset)") }
        }
    }

    func testAutomaticCheckHonorsPreferenceAndDailyInterval() throws {
        let suite = "epicz.update-tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        XCTAssertTrue(UpdateChecker.isDue(in: defaults, now: now))
        defaults.set(false, forKey: "autoCheckUpdates")
        XCTAssertFalse(UpdateChecker.isDue(in: defaults, now: now))
        defaults.set(true, forKey: "autoCheckUpdates")
        defaults.set(now, forKey: "lastUpdateCheck")
        XCTAssertFalse(UpdateChecker.isDue(in: defaults, now: now.addingTimeInterval(86_399)))
        XCTAssertTrue(UpdateChecker.isDue(in: defaults, now: now.addingTimeInterval(86_400)))
    }
}
