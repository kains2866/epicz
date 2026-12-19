import AppKit
import XCTest
@testable import Flipic

@MainActor
final class WatermarkEditorTests: XCTestCase {
    private func fixture() throws -> URL {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testLatePhotoCannotReplaceNeutralPreview() throws {
        let directory = try fixture()
        let source = directory.appendingPathComponent("red.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(224, 128, rgb: [1, 0, 0]), source)
        let oldStore = WatermarkStore.shared
        WatermarkStore.shared = WatermarkStore(directory: directory)
        let editor = WatermarkEditor.shared
        defer {
            editor.close()
            WatermarkStore.shared = oldStore
        }
        editor.prepare(selecting: nil, source: .init(photo: .init(url: source)))
        editor.prepare(selecting: nil)
        editor.debugFlushPreview()
        XCTAssertTrue(editor.debugPreviewIsPlaceholder)
        XCTAssertFalse(editor.debugPreviewCaption.contains(source.lastPathComponent))
        XCTAssertEqual(editor.lastPreview?.width, WatermarkEditor.placeholderImage().width)
    }

    func testClosingInvalidatesPendingPreview() throws {
        let directory = try fixture()
        let source = directory.appendingPathComponent("blue.png")
        WatermarkSelfTest.writePNG(WatermarkSelfTest.solid(128, 224, rgb: [0, 0, 1]), source)
        let oldStore = WatermarkStore.shared
        WatermarkStore.shared = WatermarkStore(directory: directory)
        let editor = WatermarkEditor.shared
        defer { WatermarkStore.shared = oldStore }
        editor.prepare(selecting: nil, source: .init(photo: .init(url: source)))
        editor.close()
        WatermarkSelfTest.spin(0.25)
        XCTAssertNil(editor.lastPreview)
        XCTAssertFalse(editor.debugPreviewDecoded)
        XCTAssertFalse(editor.debugPreviewCaption.contains(source.lastPathComponent))
    }

    func testPreviewSnapshotUsesSelectedCropLUTAndOneWatermark() throws {
        let directory = try fixture()
        let oldStore = WatermarkStore.shared
        WatermarkStore.shared = WatermarkStore(directory: directory)
        defer { WatermarkStore.shared = oldStore }
        let source = directory.appendingPathComponent("scene.jpg")
        WatermarkSelfTest.makeScene(source, width: 600, height: 400, seed: 2)
        let cube = directory.appendingPathComponent("green.cube")
        let samples = Array(repeating: "0 1 0", count: 17 * 17 * 17)
        try (["LUT_3D_SIZE 17"] + samples).joined(separator: "\n").write(to: cube, atomically: true, encoding: .utf8)
        let luts = EpiczLUTStore(rootDirectory: directory.appendingPathComponent("luts"))
        let asset = try luts.importCube(from: cube).asset
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, lutStore: { luts }) {}
        defer { single.preview.cancel() }
        let crop = Straighten.CropSpec(crop: .init(center: .zero, size: .init(width: 300, height: 500)),
                                       space: .init(width: 400, height: 600))
        single.setPhoto(url: source, turns: 1, degrees: 2, crop: crop)
        let style = WatermarkBuiltIn.sign.make()
        single.options.apply(ExportOptions(maxLongEdge: 250, watermark: WatermarkJob(style: style)),
                             lut: .init(assetID: asset.id, assetName: asset.name, intensity: 0.7))
        let snapshot = try XCTUnwrap(single.options.watermarkRow.previewSource?())
        single.preview.debugFlush()
        let expected = try XCTUnwrap(single.preview.lastImage)
        single.options.apply(ExportOptions())
        let editor = WatermarkEditor.shared
        defer { editor.close() }
        editor.prepare(selecting: style.id, source: snapshot)
        editor.debugFlushPreview()
        let image = try XCTUnwrap(editor.lastPreview)
        XCTAssertEqual(image.width, 150)
        XCTAssertEqual(image.height, 250)
        XCTAssertTrue(WatermarkSelfTest.rgba(expected) == WatermarkSelfTest.rgba(image))
        XCTAssertTrue(editor.debugPreviewCaption.contains(source.lastPathComponent))
        try Data([1]).write(to: source, options: .atomic)
        editor.refreshPreview()
        editor.debugFlushPreview()
        XCTAssertTrue(editor.debugPreviewIsPlaceholder)
        XCTAssertFalse(editor.debugPreviewCaption.contains(source.lastPathComponent))
    }
}
