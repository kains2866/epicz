import XCTest
@testable import Flipic

final class CompanionRenameTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> (source: URL, destination: URL, sidecar: URL) {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let real = root.appendingPathComponent("photos")
        let alias = root.appendingPathComponent("alias")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        let source = alias.appendingPathComponent("photo.jpg")
        let sidecar = real.appendingPathComponent("photo.XMP")
        try Data([1]).write(to: source)
        try Data([2]).write(to: sidecar)
        return (source, alias.appendingPathComponent("photo.png"), sidecar)
    }

    func testExtensionChangeThroughDirectoryLinkKeepsSidecarInReceiptAndUndo() throws {
        let (source, destination, sidecar) = try fixture()
        let identity = try XCTUnwrap(RawFileSafety.FileIdentity(at: sidecar))
        let receipt = try ViewerViewController.renamePhoto(from: source, to: destination, known: [source], migrateMark: { _, _ in true })
        XCTAssertEqual(receipt.count, 2)
        let entry = try XCTUnwrap(receipt.first { RawFileSafety.isSidecar($0.source) })
        XCTAssertEqual(entry.source, entry.destination)
        XCTAssertTrue(identity.stillMatches(entry.destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data([1]))
        _ = try ViewerViewController.renamePhoto(from: destination, to: source, known: [destination],
                                                 reversing: receipt, migrateMark: { _, _ in true })
        XCTAssertTrue(identity.stillMatches(sidecar))
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertEqual(try Data(contentsOf: sidecar), Data([2]))
        XCTAssertFalse(RawFileSafety.pathExists(destination))
    }

    func testUndoRefusesAReplacedStationarySidecar() throws {
        let (source, destination, sidecar) = try fixture()
        let receipt = try ViewerViewController.renamePhoto(from: source, to: destination, known: [source], migrateMark: { _, _ in true })
        try Data([3]).write(to: sidecar, options: .atomic)
        XCTAssertThrowsError(try ViewerViewController.renamePhoto(from: destination, to: source, known: [destination],
                                                                 reversing: receipt, migrateMark: { _, _ in true }))
        XCTAssertFalse(RawFileSafety.pathExists(source))
        XCTAssertEqual(try Data(contentsOf: destination), Data([1]))
        XCTAssertEqual(try Data(contentsOf: sidecar), Data([3]))
    }

    func testDistinctHardLinkAndLeafSymlinkAreNeverStationarySidecars() throws {
        let (source, destination, sidecar) = try fixture()
        let other = sidecar.deletingLastPathComponent().appendingPathComponent("other.XMP")
        try fm.linkItem(at: sidecar, to: other)
        let renamed = source.deletingLastPathComponent().appendingPathComponent("other.png")
        XCTAssertThrowsError(try ViewerViewController.companionRenames(of: source, to: renamed, sidecar: sidecar, includingUnchanged: true))
        try fm.removeItem(at: sidecar)
        try fm.createSymbolicLink(at: sidecar, withDestinationURL: other)
        XCTAssertThrowsError(try ViewerViewController.renamePhoto(from: source, to: destination, known: [source], migrateMark: { _, _ in true }))
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertEqual(try Data(contentsOf: other), Data([2]))
        XCTAssertFalse(RawFileSafety.pathExists(destination))
    }
}
