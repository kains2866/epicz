import XCTest
import ImageIO
@testable import Flipic

final class CropMetadataTests: XCTestCase {
    private let header = Data("http://ns.adobe.com/xap/1.0/\0".utf8)

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("source.jpg")
    }

    // Read the packet itself. ImageIO's combined metadata also returns native EXIF as XMP.
    private func packet(_ url: URL) throws -> CGImageMetadata {
        let data = try Data(contentsOf: url)
        let range = try XCTUnwrap(data.range(of: header))
        let length = Int(data[range.lowerBound - 2]) * 256 + Int(data[range.lowerBound - 1])
        let end = range.lowerBound - 2 + length
        XCTAssertEqual(data.range(of: header, options: .backwards), range)
        let xml = data.subdata(in: range.upperBound..<end)
        return try XCTUnwrap(CGImageMetadataCreateFromXMPData(xml as CFData))
    }

    private func value(_ meta: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(meta, nil, path as CFString) as String?
    }

    func testCropOverwritePreservesEmbeddedCameraAndLocationAlongsideNativeExif() throws {
        let file = try fixture()
        ExportSelfTest.makeSource(file)
        let before = try packet(file)
        let crop = Straighten.CropSpec(crop: .init(center: .zero, size: CGSize(width: 800, height: 1000)),
                                       space: CGSize(width: 1200, height: 1800))
        let source = try XCTUnwrap(Straighten.SaveSource(file))
        let previous = Straighten.profile
        defer { Straighten.profile = previous }
        var encoded: Data?
        Straighten.profile = { name, _ in
            if name == "4b.encode", let tmp = self.stagingFile(for: file) { encoded = try? Data(contentsOf: tmp) }
        }
        let saved = Straighten.save(url: file, quarterTurns: 0, degrees: 0, crop: crop, overwrite: true, source: source)
        XCTAssertEqual(saved.url, file)
        func scan(_ data: Data) throws -> Data {
            let start = try XCTUnwrap(data.range(of: Data([0xff, 0xda])))
            return data.suffix(from: start.lowerBound)
        }
        XCTAssertEqual(try scan(XCTUnwrap(encoded)), try scan(Data(contentsOf: file)))
        let after = try packet(file)
        for path in ["tiff:Make", "tiff:Model", "exif:ExposureTime", "exif:FNumber", "exif:ISOSpeedRatings[0]",
                     "exifEX:PhotographicSensitivity", "exif:GPSLatitude", "exif:GPSLongitude", "dc:creator[0]", "ftest:Custom"] {
            XCTAssertNotNil(value(before, path), path)
            XCTAssertEqual(value(after, path), value(before, path), path)
        }
        XCTAssertEqual(value(after, "exif:PixelXDimension"), "800")
        XCTAssertEqual(value(after, "exif:PixelYDimension"), "1000")
        XCTAssertEqual(value(after, "tiff:Orientation"), "1")
        let props = ExportSelfTest.props(file)
        XCTAssertEqual(props[kCGImagePropertyProfileName as String] as? String, "Display P3")
        XCTAssertEqual(props[kCGImagePropertyOrientation as String] as? Int, 1)
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary as String] as? [String: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifPixelXDimension as String] as? Int, 800)
        XCTAssertEqual(exif[kCGImagePropertyExifPixelYDimension as String] as? Int, 1000)
        XCTAssertEqual(exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], [400])
    }

    func testCropCopyKeepsCameraFieldsSuppliedOnlyInXMP() throws {
        let file = try fixture()
        ExportSelfTest.makeSource(file, metadata: false)
        var jpeg = try Data(contentsOf: file)
        XCTAssertNil(jpeg.range(of: header))
        let xml = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/"
          tiff:Model="XMP Camera" exif:ExposureTime="1/125" exif:GPSLatitude="31,13.824N" exif:GPSLongitude="121,28.422E"/>
        </rdf:RDF></x:xmpmeta>
        """
        let payload = header + Data(xml.utf8)
        let count = payload.count + 2
        jpeg.insert(contentsOf: [0xff, 0xe1, UInt8(count >> 8), UInt8(count & 255)] + payload, at: 2)
        try jpeg.write(to: file)
        XCTAssertEqual(value(try packet(file), "tiff:Model"), "XMP Camera")
        let crop = Straighten.CropSpec(crop: .init(center: .zero, size: CGSize(width: 900, height: 600)),
                                       space: CGSize(width: 1800, height: 1200))
        let saved = Straighten.save(url: file, quarterTurns: 0, degrees: 0, crop: crop, overwrite: false, maxLongEdge: 450)
        XCTAssertEqual(try Data(contentsOf: file), jpeg)
        let copy = try packet(XCTUnwrap(saved.url))
        XCTAssertEqual(value(copy, "tiff:Model"), "XMP Camera")
        XCTAssertEqual(value(copy, "exif:ExposureTime"), "1/125")
        XCTAssertEqual(value(copy, "exif:GPSLatitude"), "31,13.824N")
        XCTAssertEqual(value(copy, "exif:GPSLongitude"), "121,28.422E")
        XCTAssertEqual(value(copy, "exif:PixelXDimension"), "450")
        XCTAssertEqual(value(copy, "exif:PixelYDimension"), "300")
    }

    private func stagingFile(for file: URL) -> URL? {
        let files = try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        return files?.first { $0.lastPathComponent.hasPrefix(FolderWatcher.tempPrefix) }
    }

    func testMissingEncodedFileAbortsBeforeReplacingOriginal() throws {
        let file = try fixture()
        ExportSelfTest.makeSource(file)
        let original = try Data(contentsOf: file)
        let previous = Straighten.profile
        defer { Straighten.profile = previous }
        var removed = false
        Straighten.profile = { name, _ in
            if name == "4b.encode", let tmp = self.stagingFile(for: file) {
                removed = (try? FileManager.default.removeItem(at: tmp)) != nil
            }
        }
        let saved = Straighten.save(url: file, quarterTurns: 0, degrees: 1, overwrite: true, source: Straighten.SaveSource(file))
        XCTAssertTrue(removed)
        XCTAssertEqual(saved.result, .failed)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertNil(stagingFile(for: file))
    }

    func testPlainJPEGDoesNotGainAnEmbeddedPacket() throws {
        let file = try fixture()
        ExportSelfTest.makeSource(file, metadata: false)
        let saved = Straighten.save(url: file, quarterTurns: 0, degrees: 1, overwrite: false)
        let output = try Data(contentsOf: XCTUnwrap(saved.url))
        XCTAssertNil(output.range(of: header))
    }

    func testSourceReplacedBeforeCropPublicationKeepsReplacementAndRemovesStagingFiles() throws {
        let file = try fixture()
        ExportSelfTest.makeSource(file)
        let replacement = Data("replacement".utf8)
        let source = try XCTUnwrap(Straighten.SaveSource(file))
        let previous = Straighten.profile
        defer { Straighten.profile = previous }
        Straighten.profile = { name, _ in
            if name == "rotation.willPublish" { try? replacement.write(to: file, options: .atomic) }
        }
        let saved = Straighten.save(url: file, quarterTurns: 0, degrees: 1, overwrite: true, source: source)
        XCTAssertEqual(saved.result, .failed)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), [file.lastPathComponent])
    }
}
