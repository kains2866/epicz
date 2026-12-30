import Foundation
import XCTest
@testable import EpiczIngestCore

final class IngestPlannerTests: XCTestCase {
    func testScanPairsRawJpegAndXmpIntoSingleUnit() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("epicz-ingest-scan-\(UUID().uuidString)")
        let dcim = root.appendingPathComponent("DCIM/100CANON")
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data("jpg".utf8).write(to: dcim.appendingPathComponent("IMG_0001.JPG"))
        try Data("cr3-raw-data".utf8).write(to: dcim.appendingPathComponent("IMG_0001.CR3"))
        try Data("<xmp/>".utf8).write(to: dcim.appendingPathComponent("IMG_0001.xmp"))
        try Data("solo".utf8).write(to: dcim.appendingPathComponent("IMG_0002.JPG"))
        try Data("ignored".utf8).write(to: dcim.appendingPathComponent("._IMG_0001.JPG"))

        let units = IngestPlanner.scan(sourceRoot: root)
        XCTAssertEqual(units.count, 2)
        XCTAssertEqual(units[0].files.count, 3)
        XCTAssertEqual(units[1].files.count, 1)
    }

    func testPlanRenamesAndPreservesPairedExtensions() throws {
        let date = Date(timeIntervalSince1970: 1_767_139_200) // 2025-12-31 00:00:00 UTC
        let u1 = IngestUnit(
            primaryURL: URL(fileURLWithPath: "/src/IMG_0010.CR3"),
            files: [
                URL(fileURLWithPath: "/src/IMG_0010.CR3"),
                URL(fileURLWithPath: "/src/IMG_0010.JPG"),
                URL(fileURLWithPath: "/src/IMG_0010.xmp"),
            ],
            captureDate: date,
            cameraModel: "Canon EOS R5",
            totalBytes: 100
        )

        let opts = IngestOptions(
            folderLayout: .dateAndCamera,
            renameMode: .customSequence,
            customPrefix: "Kyoto",
            startSequence: 7,
            sequenceDigits: 4,
            skipExisting: true
        )
        let plans = IngestPlanner.plan(units: [u1], options: opts, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(plans.count, 1)
        let rels = plans[0].mappings.map(\.relativeDestination)
        XCTAssertEqual(rels, [
            "2025-12-31/Canon EOS R5/Kyoto_0007.CR3",
            "2025-12-31/Canon EOS R5/Kyoto_0007.JPG",
            "2025-12-31/Canon EOS R5/Kyoto_0007.xmp",
        ])
    }

    func testExecuteDualDestinationAndSkipsDuplicates() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("epicz-ingest-exec-\(UUID().uuidString)")
        let src = root.appendingPathComponent("src")
        let primary = root.appendingPathComponent("primary")
        let backup = root.appendingPathComponent("backup")
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fileA = src.appendingPathComponent("A.JPG")
        let payload = Data("hello-photo".utf8)
        try payload.write(to: fileA)

        let units = IngestPlanner.scan(sourceRoot: src)
        let plans = IngestPlanner.plan(units: units, options: IngestOptions(folderLayout: .flat, renameMode: .keepOriginal))

        let first = IngestPlanner.execute(plans: plans, primaryDestination: primary, secondaryDestination: backup, skipExisting: true)
        XCTAssertEqual(first.copiedFiles, 1)
        XCTAssertEqual(first.backupCopiedFiles, 1)
        XCTAssertEqual(first.skippedFiles, 0)
        XCTAssertEqual(first.failedFiles, 0)
        XCTAssertEqual(try Data(contentsOf: primary.appendingPathComponent("A.JPG")), payload)
        XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("A.JPG")), payload)

        let second = IngestPlanner.execute(plans: plans, primaryDestination: primary, secondaryDestination: backup, skipExisting: true)
        XCTAssertEqual(second.copiedFiles, 0)
        XCTAssertEqual(second.skippedFiles, 1)
        XCTAssertEqual(second.failedFiles, 0)
    }
}
