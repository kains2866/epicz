import AppKit
import XCTest
@testable import Flipic

final class ExportPreviewFailureTests: XCTestCase {
    @MainActor func testSourceFailuresTakePrecedenceOverLUTAndByteLimit() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("missing.jpg")
        let bad = folder.appendingPathComponent("corrupt.jpg")
        try Data("corrupt".utf8).write(to: bad)
        let lut = EpiczExportLUTToken.encode(.init(assetID: UUID(), assetName: "Missing", intensity: 1))
        for effect in [nil, lut] {
            for bytes: Int64? in [nil, 100_000] {
                let pane = ExportPreviewPane(width: 300, lutStore: EpiczLUTStore(rootDirectory: folder))
                pane.optionsProvider = { ExportOptions(maxBytes: bytes, effect: effect) }
                pane.encodingProvider = { .init(uti: "public.jpeg", quality: 85, batchIndex: nil) }
                pane.setSource(url: url)
                pane.debugFlush()
                let missing = pane.debugCaption
                XCTAssertNil(pane.lastImage)
                XCTAssertFalse(missing.contains(L10n.t("exp.preset.lutUnavailable", "LUT 无法使用")))
                pane.setSource(url: bad)
                pane.debugFlush()
                XCTAssertNil(pane.lastImage)
                XCTAssertNotEqual(pane.debugCaption, missing)
                XCTAssertNil(pane.debugOutputSize)
            }
        }
    }

    func testStagesKeepOriginalErrorAndIgnoreCancellation() throws {
        for stage in [ExportPreviewFailure.Stage.read, .decode, .geometry, .filter, .encode] {
            let cause = CocoaError(.fileReadUnknown)
            XCTAssertThrowsError(try ExportPreviewFailure.during(stage) { throw cause }) { error in
                let failure = error as? ExportPreviewFailure
                XCTAssertEqual(failure?.stage, stage)
                XCTAssertEqual((failure?.underlying as? CocoaError)?.code, cause.code)
            }
            XCTAssertThrowsError(try ExportPreviewFailure.during(stage) { throw CancellationError() }) { error in
                XCTAssertTrue(error is CancellationError)
            }
        }
        let color = EpiczLUTError.unsupportedColorSpace
        XCTAssertEqual(ExportPreviewFailure.viewer(color).stage, .color)
        XCTAssertEqual(ExportPreviewFailure(.filter, color).localizedDescription, ExportPreviewFailure.viewer(color).localizedDescription)
        XCTAssertEqual(ExportPreviewFailure.viewer(EpiczLUTError.missingLUT(UUID())).stage, .filter)
    }

    @MainActor func testNewSourceRecoversAndIgnoresStaleError() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("good.jpg")
        let bad = folder.appendingPathComponent("bad.jpg")
        ExportSelfTest.makeSource(source, metadata: false)
        let pane = ExportPreviewPane(width: 300)
        pane.optionsProvider = { ExportOptions(maxLongEdge: 300) }
        pane.setSource(url: bad)
        pane.debugFlush()
        XCTAssertNil(pane.lastImage)
        pane.setSource(url: bad)
        pane.setSource(url: source)
        pane.debugFlush()
        XCTAssertNotNil(pane.lastImage)
        XCTAssertEqual(pane.debugOutputSize?.w, 300)
        XCTAssertEqual(pane.debugOutputSize?.h, 200)
        pane.setSource(url: bad)
        XCTAssertNil(pane.lastImage)
        XCTAssertNil(pane.debugOutputSize)
        pane.cancel()
    }

    @MainActor func testCMYKPhotoReportsColorBeforeTryingMissingAsset() throws {
        _ = NSApplication.shared
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: source) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceCMYK(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        _ = try XCTUnwrap(ImageExporter.write(XCTUnwrap(context.makeImage()), to: source, uti: "public.jpeg", quality: 90))
        let token = EpiczExportLUTToken.encode(.init(assetID: UUID(), assetName: "Missing", intensity: 1))
        let pane = ExportPreviewPane(width: 300, lutStoreProvider: { XCTFail("Tried to load the LUT"); throw CancellationError() })
        pane.encodingProvider = { .init(uti: "public.jpeg", quality: 85, batchIndex: nil) }
        for bytes: Int64? in [nil, 1_000] {
            pane.optionsProvider = { ExportOptions(maxBytes: bytes, effect: token) }
            pane.setSource(url: source)
            pane.debugFlush()
            XCTAssertEqual(pane.debugCaption, ExportPreviewFailure.viewer(EpiczLUTError.unsupportedColorSpace).localizedDescription)
            XCTAssertNil(pane.lastImage)
        }
    }
}
