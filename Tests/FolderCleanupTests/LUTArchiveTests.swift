import Foundation
import XCTest
@testable import Flipic

final class LUTArchiveTests: XCTestCase {
    func testArchiveAndPresetSavesCannotBothWin() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Look.cube")
        try Data(("LUT_3D_SIZE 17\n" + String(repeating: "0 1 0\n", count: 17 * 17 * 17)).utf8).write(to: source)
        let store = EpiczLUTStore(rootDirectory: directory.appendingPathComponent("LUTs"))
        let asset = try store.importCube(from: source).asset
        let exports = EpiczExportPresetStore(directory: directory)
        let preset = try EpiczExportPreset(name: "Client", format: .jpeg, quality: 85, options: ExportOptions(),
                                           lut: .init(assetID: asset.id, assetName: asset.name, intensity: 0.4))
        let started = DispatchSemaphore(value: 0), completed = DispatchSemaphore(value: 0)
        let saved = AtomicFlag()
        try exports.archiveLUT(asset) { references in
            XCTAssertTrue(references.isEmpty)
            DispatchQueue.global().async {
                let other = EpiczExportPresetStore(directory: directory)
                started.signal()
                if (try? other.save(preset)) != nil { saved.set() }
                completed.signal()
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(completed.wait(timeout: .now() + 0.1), .timedOut)
        }
        XCTAssertEqual(completed.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(saved.isSet)
        XCTAssertThrowsError(try exports.save(preset))
        XCTAssertThrowsError(try store.savePreset(named: "Stale", lut: asset, intensity: 1))
        XCTAssertTrue(try exports.list().isEmpty)
        XCTAssertTrue(try store.loadPresets().isEmpty)
        try store.setArchived(false, asset: asset)
        try exports.save(preset)
        XCTAssertThrowsError(try exports.archiveLUT(asset) { XCTAssertEqual($0, ["Client"]) })
        XCTAssertTrue(try store.archivedAssets().isEmpty)
        XCTAssertEqual(try exports.list(), [preset])
    }
}
