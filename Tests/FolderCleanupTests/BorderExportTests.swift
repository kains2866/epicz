import XCTest
import AppKit
@testable import Flipic

final class BorderExportTests: XCTestCase {
    @MainActor func testBorderCachesVerifiedMetadataAndEndsItsOwnSheetOnce() throws {
        _ = NSApplication.shared
        let domain = UUID().uuidString
        let saved = BorderSpec.defaults
        BorderSpec.defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { BorderSpec.defaults.removePersistentDomain(forName: domain); BorderSpec.defaults = saved }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        ExportSelfTest.makeSource(file)
        let native = CGSize(width: 1200, height: 1800)
        let snapshot = try XCTUnwrap(Straighten.SaveSource(file))
        let session = BorderSession(native: native, source: snapshot, lut: .init(assetID: UUID(), assetName: "Off", intensity: 0))
        XCTAssertNil(session.lutToken)
        session.debugSet(BorderSpec(showExif: true))
        session.updatePreview(nil, native: native) { XCTFail($0) }
        let metadata = session.metadata
        XCTAssertFalse(metadata.isEmpty)
        try Data().write(to: file, options: .atomic)
        session.updatePreview(nil, native: native) { XCTFail($0) }
        XCTAssertEqual(session.metadata, metadata)
        XCTAssertFalse(snapshot.stillMatches)
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        host.contentView = session.row
        host.animationBehavior = .none
        defer { host.orderOut(nil) }
        let popup = try XCTUnwrap(session.row.arrangedSubviews.compactMap { $0 as? NSStackView }
            .flatMap(\.arrangedSubviews).compactMap { $0 as? NSPopUpButton }.first { $0.action == NSSelectorFromString("ratioPicked") })
        popup.select(popup.lastItem)
        popup.sendAction(popup.action, to: popup.target)
        let sheet = try XCTUnwrap(session.customAlert?.window)
        XCTAssertTrue(host.attachedSheet === sheet)
        session.end()
        session.end()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(host.attachedSheet)
        XCTAssertNil(session.customAlert)
    }

    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return [bytes[0], bytes[1], bytes[2]]
    }

    func testOnlyPhotoPixelsReceiveTheLUT() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("assets"))
        let cube = folder.appendingPathComponent("curve.cube")
        let row = String(repeating: "1 0 0\n", count: 10) + String(repeating: "0 1 0\n", count: 7)
        try ("LUT_3D_SIZE 17\n" + String(repeating: row, count: 17 * 17)).write(to: cube, atomically: true, encoding: .utf8)
        let asset = try store.importCube(from: cube).asset
        let token = EpiczExportLUTToken.encode(.init(assetID: asset.id, assetName: asset.name, intensity: 0.75))
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for (index, color) in [NSColor.red, .green, .blue, .yellow].enumerated() {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: index % 2 * 60, y: index / 2 * 40, width: 60, height: 40))
        }
        let original = try XCTUnwrap(context.makeImage())
        let border = BorderSpec(fill: .white, equalPercent: 10)
        let options = ExportOptions(keepMetadata: false, effect: token, border: border)
        let preview = try ExportPreviewRender.render(base: original, options: options, fileName: nil, source: nil, lutStore: store)
        XCTAssertEqual(try rgb(preview, 1, 1), [255, 255, 255])
        let graded = try EpiczLUTRendering.renderExport(image: original, token: token, store: store)
        XCTAssertEqual(try rgb(preview, 28, 28), try rgb(graded, 20, 20))
        let source = folder.appendingPathComponent("original.png")
        _ = try XCTUnwrap(ImageExporter.write(original, to: source, uti: "public.png", quality: 85))
        let snapshot = try XCTUnwrap(Straighten.SaveSource(source))
        let bytes = try Data(contentsOf: source)
        let settings = BatchConvert.Settings(uti: "public.png", ext: "png", quality: 85, options: options,
                                             outDir: folder.appendingPathComponent("out"))
        XCTAssertTrue(BatchConvert.needsWork(source, settings: settings))
        let batch = BatchConvert.run([source], settings: settings, lutStore: store)
        let batchImage = try XCTUnwrap(ImageLoader.decodedFull(url: XCTUnwrap(batch.outputs.first)))
        XCTAssertEqual(try rgb(batchImage, 1, 1), [255, 255, 255])
        XCTAssertEqual(try rgb(batchImage, 28, 28), try rgb(graded, 20, 20))
        var unframed = settings
        unframed.options = ExportOptions(effect: token)
        XCTAssertTrue(BatchConvert.needsWork(source, settings: unframed))
        let movie = folder.appendingPathComponent("movie.mov")
        try Data("movie".utf8).write(to: movie)
        XCTAssertEqual(BatchConvert.run([movie], settings: unframed, lutStore: store).skippedMotion, 1)
        let metadataPhoto = folder.appendingPathComponent("metadata.jpg")
        ExportSelfTest.makeSource(metadataPhoto)
        let tagged = Straighten.save(url: metadataPhoto, quarterTurns: 0, degrees: 0, overwrite: false,
                                     border: BorderSpec(showExif: true), source: Straighten.SaveSource(metadataPhoto),
                                     borderLUT: token, lutStore: store)
        let props = ExportSelfTest.props(try XCTUnwrap(tagged.url))
        XCTAssertEqual(ExportSelfTest.sub(props, kCGImagePropertyExifDictionary)["DateTimeOriginal"] as? String, "2024:05:01 10:20:30")
        XCTAssertEqual(ExportSelfTest.sub(props, kCGImagePropertyTIFFDictionary)["Make"] as? String, "TESTCAM")
        let crop = Straighten.CropSpec(crop: .init(rect: .init(x: 10, y: 10, width: 60, height: 100)), space: .init(width: 80, height: 120))
        func save() -> Straighten.Outcome {
            Straighten.save(url: source, quarterTurns: 1, degrees: 0, crop: crop, overwrite: false, border: border,
                            source: snapshot, borderLUT: token, lutStore: store)
        }
        let copy = try XCTUnwrap(ImageLoader.decodedFull(url: XCTUnwrap(save().url)))
        let geometry = try XCTUnwrap(Straighten.applied(to: original, turns: 1, degrees: 0, crop: crop))
        let expected = try ExportPreviewRender.render(base: geometry, options: options, fileName: nil, source: nil, lutStore: store)
        XCTAssertEqual(copy.width, expected.width)
        XCTAssertEqual(copy.height, expected.height)
        for (x, y) in [(1, 1), (16, 16), (50, 16), (16, 85), (50, 85)] {
            XCTAssertEqual(try rgb(copy, x, y), try rgb(expected, x, y))
        }
        try FileManager.default.removeItem(at: store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube"))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertNil(save().url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), names)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        try bytes.write(to: source, options: .atomic)
        XCTAssertEqual(save().error, RawFileSafety.unverifiedMessage)
    }
}
