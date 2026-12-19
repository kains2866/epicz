import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
import EpiczLUTCore

final class EpiczLUTCoreTests: XCTestCase {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }

    private func rejects(
        _ matches: (EpiczLUTError) -> Bool = { _ in true },
        _ action: () throws -> Void
    ) throws {
        do {
            try action()
        } catch let error as EpiczLUTError {
            try expect(matches(error), "unexpected LUT error: \(error)")
            return
        }
        throw Failure(description: "expected a LUT error")
    }

    private func identity(_ size: Int) -> String {
        let levels = (0..<size).map { String(Double($0) / Double(size - 1)) }
        var text = "LUT_3D_SIZE \(size)\n"
        for blue in levels {
            for green in levels {
                for red in levels {
                    text += "\(red) \(green) \(blue)\n"
                }
            }
        }
        return text
    }

    private let constant = "LUT_3D_SIZE 17\n" + String(repeating: "1 0 0\n", count: 17 * 17 * 17)

    private func parse(_ text: String) throws -> EpiczLUT {
        try EpiczLUT.parse(Data(text.utf8))
    }

    private func makeImage(_ bytes: [UInt8], space: CGColorSpace? = nil) throws -> CGImage {
        let colorSpace = space ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: bytes.count * 8,
                                  bytesPerRow: bytes.count, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: bytes.count == 4
                                    ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure(description: "could not create the test pixel")
        }
        return image
    }

    private func pixels(_ image: CGImage, in space: CGColorSpace? = nil) throws -> [UInt8] {
        let colorSpace = space ?? image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw Failure(description: "could not read rendered pixel")
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }

    private func expectPixel(_ image: CGImage, _ expected: [UInt8], tolerance: Int = 2) throws {
        let actual = try pixels(image)
        try expect(zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance },
                   "expected pixel \(expected), got \(actual)")
    }

    func testSupportedSizesRenderIdentity() throws {
        let original = try makeImage([43, 115, 207, 255])
        for size in [17, 33, 64, 65] {
            let lut = try parse(identity(size))
            try expect(lut.dimension == size, "wrong dimension")
            try expect(lut.title == nil, "untitled LUT has a title")
            try expectPixel(lut.render(original, intensity: 1), [43, 115, 207, 255])
        }
    }

    func testStandardHeadersAndLineEndings() throws {
        let source = "\u{FEFF}# comment\r\nTITLE \"Look #2\" # trailing comment\r"
            + "DOMAIN_MIN -0.2 0.1 0.2\nDOMAIN_MAX 1.2 0.9 1.0\n"
            + identity(17)
        let lut = try parse(source)
        try expect(lut.title == "Look #2", "title or quoted hash was lost")
        try expect(lut.domainMin == SIMD3<Float>(-0.2, 0.1, 0.2), "wrong domain minimum")
        try expect(lut.domainMax == SIMD3<Float>(1.2, 0.9, 1), "wrong domain maximum")
        let resolve = try parse("LUT_3D_INPUT_RANGE 0.2 0.8\n" + constant)
        try expect(resolve.domainMin == SIMD3<Float>(repeating: 0.2), "wrong Resolve input range")
        try expect(resolve.domainMax == SIMD3<Float>(repeating: 0.8), "wrong Resolve input range")
    }

    func testRejectsInvalidHeaders() throws {
        try rejects({ $0 == .unsupportedDimension(16) }) { _ = try parse("LUT_3D_SIZE 16\n") }
        for source in [
            "LUT_1D_SIZE 17\n", "UNKNOWN 7\n", "TITLE \"unfinished\n", "TITLE \"valid\" junk\n",
            "LUT_3D_SIZE 17 33\n", "LUT_3D_SIZE 17\nLUT_3D_SIZE 17\n",
            "DOMAIN_MIN 0 0 0\nDOMAIN_MIN 0 0 0\n" + constant,
            "DOMAIN_MAX 1 1 1\nLUT_3D_INPUT_RANGE 0 1\n" + constant,
            "0 0 0\n" + constant, constant + "DOMAIN_MAX 1 1 1\n"
        ] {
            try rejects { _ = try parse(source) }
        }
        try rejects({ $0 == .missingDimension }) { _ = try parse("# empty\n") }
    }

    func testRejectsInvalidValues() throws {
        try rejects({ $0 == .invalidEncoding }) { _ = try EpiczLUT.parse(Data([0xff])) }
        try rejects({ $0 == .invalidDomain }) { _ = try parse("DOMAIN_MIN 0 1 0\n" + constant) }
        try rejects({ $0 == .invalidDomain }) { _ = try parse("LUT_3D_INPUT_RANGE 1 0\n" + constant) }
        for row in ["NaN 0 0", "0 +inf 0", "0 0 1e90", "0 0", "1 2 3 4"] {
            try rejects { _ = try parse("LUT_3D_SIZE 17\n\(row)\n") }
        }
        try rejects { _ = try parse("DOMAIN_MIN NaN 0 0\n" + constant) }
        _ = try parse("LUT_3D_SIZE 17\n" + String(repeating: "-0.5 1.5 0.4\n", count: 17 * 17 * 17))
    }

    func testRejectsInvalidSampleCounts() throws {
        try rejects({ $0 == .sampleCount(expected: 4913, actual: 1) }) {
            _ = try parse("LUT_3D_SIZE 17\n0 0 0\n")
        }
        try rejects({ $0 == .sampleCount(expected: 4913, actual: 4914) }) {
            _ = try parse(constant + "0 0 0\n")
        }
        let limit = EpiczLUT.maximumFileBytes
        try rejects({ $0 == .fileTooLarge(limit: limit) }) {
            _ = try EpiczLUT.parse(Data(repeating: 32, count: limit + 1))
        }
    }

    func testRenderingOrderDomainAndStrength() throws {
        let image = try makeImage([51, 153, 230, 255])
        let lut = try parse("DOMAIN_MIN 0.3 0.2 0.1\nDOMAIN_MAX 0.7 1.0 0.7\n" + identity(17))
        try expect(lut.render(image, intensity: 0) === image, "zero strength should return the source image")
        try expectPixel(lut.render(image, intensity: 1), [0, 128, 255, 255])
        try expectPixel(lut.render(image, intensity: 0.5), [26, 140, 243, 255])
        let levels = (0...16).map { String(Double($0) / 16) }
        var swap = "LUT_3D_SIZE 17\n"
        for blue in levels {
            for green in levels {
                for red in levels { swap += "\(blue) \(green) \(red)\n" }
            }
        }
        try expectPixel(parse(swap).render(image, intensity: 1), [230, 153, 51, 255])
        let partial = try makeImage([24, 44, 64, 128])
        try expectPixel(parse(constant).render(partial, intensity: 1), [128, 0, 0, 128])
        try expectPixel(parse(constant).render(partial, intensity: 0.5), [76, 22, 32, 128])
        try expectPixel(lut.render(partial, intensity: 1), [0, 23, 86, 128])
    }

    func testRenderingPreservesColorProfileAndDepth() throws {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let lut = try parse(identity(17))
        let image = try makeImage([35, 47, 57, 128], space: p3)
        let result = try lut.render(image, intensity: 1)
        try expect(result.colorSpace == p3, "Display P3 was lost")
        try expectPixel(result, [35, 47, 57, 128])
        let deepContext = try unwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 16, bytesPerRow: 8,
                                              space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                                | CGBitmapInfo.byteOrder16Little.rawValue))
        deepContext.setFillColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1)
        deepContext.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let deep = try lut.render(unwrap(deepContext.makeImage()), intensity: 1)
        try expect(deep.bitsPerComponent >= 16 && deep.colorSpace == p3, "deep pixels or profile were lost")
    }

    func testGrayscaleExpandsToRGB() throws {
        let gray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let samples: [UInt16] = [12452, 32768]
        let provider = try unwrap(CGDataProvider(data: samples.withUnsafeBytes { Data($0) } as CFData))
        let deep = try unwrap(CGImage(width: 1, height: 1, bitsPerComponent: 16, bitsPerPixel: 32,
                                       bytesPerRow: 4, space: gray,
                                       bitmapInfo: [CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                                    .byteOrder16Little],
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let red = try parse(constant).render(deep, intensity: 1)
        let redPixel = try pixels(red, in: srgb)
        try expect(zip(redPixel, [128, 0, 0, 128]).allSatisfy { abs(Int($0) - $1) <= 2 },
                   "the red LUT produced \(redPixel) from a translucent gray pixel")
        try expect(red.colorSpace == srgb && red.bitsPerComponent == 16, "grayscale output lost its RGB tag or depth")

        let image = try makeImage([98], space: gray)
        let result = try parse(identity(17)).render(image, intensity: 1)
        try expect(result.colorSpace == srgb && result.bitsPerComponent == 8, "grayscale output lost its RGB tag or depth")
        let before = try pixels(image, in: srgb)
        let after = try pixels(result, in: srgb)
        try expect(zip(before, after).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
                   "grayscale changed from \(before) to \(after)")
    }

    func testIndexedPNGExpandsToRGB() throws {
        let png = try unwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAMAAAAoyzS7AAAAAXNSR0IArs4c6QAAAAZQTFRFDCI4K3PPZ+qJiwAAAApJREFUeJxjYAQAAAMAAkv13eoAAAAASUVORK5CYII="))
        let source = try unwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try unwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try expect(image.colorSpace?.model == .indexed, "ImageIO did not return an indexed fixture")
        let base = try unwrap(image.colorSpace?.baseColorSpace)
        let identityLUT = try parse(identity(17))
        let result = try identityLUT.render(image, intensity: 1)
        try expect(result.colorSpace == base && result.bitsPerComponent == 8, "indexed output lost its base profile or depth")
        try expectPixel(result, [43, 115, 207, 255])
        try expectPixel(parse(constant).render(image, intensity: 1), [255, 0, 0, 255])

        let p3 = try unwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let palette: [UInt8] = [12, 34, 56, 70, 115, 175]
        let indexedP3 = try unwrap(palette.withUnsafeBufferPointer { buffer in
            CGColorSpace(indexedBaseSpace: p3, last: 1, colorTable: buffer.baseAddress!)
        })
        let provider = try unwrap(CGDataProvider(data: Data([1]) as CFData))
        let wideImage = try unwrap(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 8,
                                          bytesPerRow: 1, space: indexedP3, bitmapInfo: [],
                                          provider: provider, decode: nil, shouldInterpolate: false,
                                          intent: .defaultIntent))
        let wideResult = try identityLUT.render(wideImage, intensity: 1)
        try expect(wideResult.colorSpace == p3, "the indexed Display P3 base profile was lost")
        try expectPixel(wideResult, [70, 115, 175, 255])
    }

    func testRejectsInvalidStrength() throws {
        let lut = try parse(constant)
        let image = try makeImage([0, 0, 0, 255])
        for strength in [-0.1, 1.1, Double.nan, Double.infinity] {
            try rejects({ $0 == .invalidIntensity }) { _ = try lut.render(image, intensity: strength) }
        }
    }

    private func unwrap<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw Failure(description: "could not create test fixture") }
        return value
    }

    private func fixture(_ directory: URL, _ name: String) throws -> (store: EpiczLUTStore, source: URL) {
        let path = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let source = path.appendingPathComponent("Original.CUBE")
        try Data(("TITLE \"Fixture Look\"\n" + constant).utf8).write(to: source)
        return (EpiczLUTStore(rootDirectory: path.appendingPathComponent("Managed")), source)
    }

    func testManagedCopiesSurviveSourceRemoval() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "copy")
        let original = try Data(contentsOf: source)
        let first = try store.importCube(from: source)
        let second = try store.importCube(from: source)
        try expect(first.asset.id != second.asset.id, "duplicate names overwrite imports")
        try expect(first.asset.name == "Fixture Look" && first.lut.dimension == 17, "missing imported metadata")
        let managed = store.rootDirectory.appendingPathComponent("Cubes/\(first.asset.id.uuidString).cube")
        try expect(Data(contentsOf: managed) == original, "managed copy was altered")
        let reused = try store.importCube(from: source, reusing: [second.asset, first.asset])
        try expect([first.asset, second.asset].contains(reused.asset), "existing duplicates were not reused")
        try expect(store.importCube(from: source, reusing: [first.asset, second.asset]).asset == reused.asset,
                   "candidate iteration order changed the selected duplicate")
        try expect(FileManager.default.contentsOfDirectory(atPath: managed.deletingLastPathComponent().path).count == 2,
                   "reusing existing imports created a spare copy")
        try FileManager.default.removeItem(at: source)
        try expect(store.load(first.asset).title == "Fixture Look", "import still depends on source")
        try expect(store.load(second.asset).dimension == 17, "second import could not be loaded")
        try expect(EpiczLUTStore.applicationSupport(directoryName: "app.test").rootDirectory.path.hasSuffix("/app.test/LUTs"), "wrong App Support directory")
    }

    func testArchiveAndPresetFailuresPreserveOriginalIdentity() throws {
        let (store, source) = try fixture(temporaryDirectory(), "archive")
        let asset = try store.importCube(from: source).asset
        let original = try Data(contentsOf: source)
        let preset = try store.savePreset(named: "A", lut: asset, intensity: 0.25)
        _ = try store.savePreset(named: "B", lut: asset, intensity: 1)
        try rejects { _ = try store.renamePreset(id: preset.id, to: "B") }
        try rejects { try store.setArchived(true, asset: asset) }
        try expect(store.loadPresets().first == preset, "failed rename changed the original")
        for entry in try store.loadPresets() { try store.removePreset(id: entry.id) }
        let index = store.rootDirectory.appendingPathComponent("Archived.json")
        try Data("invalid".utf8).write(to: index)
        XCTAssertThrowsError(try store.setArchived(true, asset: asset))
        try expect(Data(contentsOf: index) == Data("invalid".utf8), "damaged archive was overwritten")
        try FileManager.default.removeItem(at: index)
        try store.setArchived(true, asset: asset)
        let reopened = EpiczLUTStore(rootDirectory: store.rootDirectory)
        try expect(reopened.archivedAssets() == [asset] && (try reopened.cubeData(asset)) == original, "offline recipe lost its LUT")
        let managed = store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube")
        try (original + Data("\n".utf8)).write(to: managed)
        try rejects { try reopened.setArchived(false, asset: asset) }
        try expect(reopened.archivedAssets() == [asset], "restore of changed bytes erased recovery information")
        try original.write(to: managed)
        try reopened.setArchived(false, asset: asset)
        try expect(reopened.archivedAssets().isEmpty && (try Data(contentsOf: source)) == original, "original was changed")
    }

    func testRejectsInvalidImports() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "invalid-import")
        let wrongExtension = source.deletingPathExtension().appendingPathExtension("txt")
        try Data(constant.utf8).write(to: wrongExtension)
        try rejects { _ = try store.importCube(from: wrongExtension) }
        let link = source.deletingLastPathComponent().appendingPathComponent("Link.cube")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try rejects { _ = try store.importCube(from: link) }
        let fifo = source.deletingLastPathComponent().appendingPathComponent("FIFO.cube")
        try expect(mkfifo(fifo.path, 0o600) == 0, "could not create FIFO fixture")
        try rejects { _ = try store.importCube(from: fifo) }
        try Data("LUT_3D_SIZE 17\n".utf8).write(to: source)
        try rejects { _ = try store.importCube(from: source) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(EpiczLUT.maximumFileBytes + 1))
        try handle.close()
        try rejects({ $0 == .fileTooLarge(limit: EpiczLUT.maximumFileBytes) }) { _ = try store.importCube(from: source) }
        try expect(!FileManager.default.fileExists(atPath: store.rootDirectory.path), "failed imports created managed data")
    }

    func testNamedPresetsPersistReplaceAndRemove() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "presets")
        let imported = try store.importCube(from: source)
        try expect(store.loadPresets().isEmpty, "new preset store is not empty")
        try rejects({ $0 == .invalidPreset }) { _ = try store.savePreset(named: " ", lut: imported.asset, intensity: 0.4) }
        try rejects({ $0 == .invalidIntensity }) {
            _ = try store.savePreset(named: "Look", lut: imported.asset, intensity: .nan)
        }
        let saved = try store.savePreset(named: "  Look  ", lut: imported.asset, intensity: 0.45)
        let reopened = EpiczLUTStore(rootDirectory: store.rootDirectory)
        try expect(reopened.loadPresets() == [saved] && saved.name == "Look", "saved preset did not round-trip")
        let updated = try reopened.savePreset(named: "Look", lut: imported.asset, intensity: 0.9)
        try expect(updated.id == saved.id && updated.intensity == 0.9, "named save failed to update stable preset")
        try expect(store.loadPresets() == [updated], "named save duplicated preset")
        try store.removePreset(id: saved.id)
        try store.removePreset(id: saved.id)
        try expect(reopened.loadPresets().isEmpty, "preset was not removed")
        try expect(reopened.load(imported.asset).dimension == 17, "preset removal deleted an imported cube")
    }

    func testPresetWritesAreSerialized() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "concurrent")
        let imported = try store.importCube(from: source)
        let names = ["Morning", "Evening", "Studio", "Portrait"]
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let other = EpiczLUTStore(rootDirectory: store.rootDirectory)
            _ = try? other.savePreset(named: names[index], lut: imported.asset, intensity: 1)
        }
        try expect(Set(store.loadPresets().map(\.name)) == Set(names), "concurrent saves lost presets")
    }

    func testRejectsMissingAndCorruptStoredFiles() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "broken")
        let imported = try store.importCube(from: source)
        let preset = try store.savePreset(named: "Look", lut: imported.asset, intensity: 0)
        let cube = store.rootDirectory.appendingPathComponent("Cubes/\(imported.asset.id.uuidString).cube")
        let presetFile = store.rootDirectory.appendingPathComponent("Presets.json")
        try FileManager.default.removeItem(at: cube)
        try rejects({ $0 == .missingLUT(preset.lut.id) }) { _ = try store.load(preset.lut) }
        try rejects({ $0 == .missingLUT(preset.lut.id) }) {
            _ = try store.savePreset(named: "Look", lut: preset.lut, intensity: 0)
        }
        try expect(store.loadPresets() == [preset], "failed save changed presets")
        try Data("broken cube".utf8).write(to: cube)
        try rejects { _ = try store.load(preset.lut) }
        let broken = Data("{".utf8)
        try broken.write(to: presetFile)
        try rejects({ $0 == .invalidPresetStore }) { _ = try store.loadPresets() }
        try rejects({ $0 == .invalidPresetStore }) { try store.removePreset(id: preset.id) }
        try expect(Data(contentsOf: presetFile) == broken, "invalid preset data was overwritten")
    }

    func testRejectsSymlinkedStorage() throws {
        let directory = try temporaryDirectory()
        let (store, source) = try fixture(directory, "linked")
        let outside = source.deletingLastPathComponent().appendingPathComponent("Outside")
        let fm = FileManager.default
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: store.rootDirectory, withDestinationURL: outside)
        try rejects { _ = try store.importCube(from: source) }
        try fm.removeItem(at: store.rootDirectory)
        try fm.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
        let cubes = store.rootDirectory.appendingPathComponent("Cubes")
        try fm.createSymbolicLink(at: cubes, withDestinationURL: outside)
        try rejects { _ = try store.importCube(from: source) }
        try expect(fm.contentsOfDirectory(atPath: outside.path).isEmpty, "managed write traversed a symlink")
        try fm.createSymbolicLink(at: store.rootDirectory.appendingPathComponent("Presets.json"), withDestinationURL: source)
        try rejects { _ = try store.loadPresets() }
    }
}
