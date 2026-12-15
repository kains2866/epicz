import Photos
import UniformTypeIdentifiers
import XCTest
@testable import Flipic

private final class JPEGOutput: PHContentEditingOutput, @unchecked Sendable {
    var url: URL!
    override var renderedContentURL: URL { url }
    @available(macOS 14, *)
    override var defaultRenderedContentType: UTType? { .jpeg }
}

final class LibraryEditOutputTests: XCTestCase {
    func image(_ width: Int, _ height: Int) throws -> CGImage {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
    }

    func testBothJPEGOutputsCarryMetadataAndUpdateGeometry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Camera.01.jpg")
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let metadata = CGImageMetadataCreateMutable()
        for (path, value) in ["tiff:Make": "Fixture", "tiff:Orientation": "6", "exif:PixelXDimension": "96",
                              "exif:PixelYDimension": "48",
                              "photoshop:City": "Oslo", "xmp:Rating": "4"] {
            XCTAssertTrue(CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString), path)
        }
        XCTAssertTrue(CGImageMetadataSetValueMatchingImageProperty(metadata, kCGImagePropertyExifDictionary,
                          kCGImagePropertyExifDateTimeOriginal, "2024:03:02 11:12:13" as CFString))
        CGImageDestinationAddImageAndMetadata(writer, try image(96, 48), metadata, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let input = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any])
        let originalExif = try XCTUnwrap(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(originalExif[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:03:02 11:12:13")
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int, 6)
        let output = JPEGOutput()
        output.url = directory.appendingPathComponent("output.jpg")
        let rendered = try image(32, 24)
        try EditRaster.write(rendered, metadataURL: source, to: output)
        let copy = try EditRaster.flatPhoto(rendered, metadataURL: source)
        for bytes in [try Data(contentsOf: output.url), copy] {
            let reader = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(reader, 0, nil) as? [CFString: Any])
            let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
            let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
            let iptc = try XCTUnwrap(props[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 1)
            XCTAssertEqual(tiff[kCGImagePropertyTIFFOrientation] as? Int, 1)
            XCTAssertEqual(tiff[kCGImagePropertyTIFFMake] as? String, "Fixture")
            XCTAssertEqual(exif[kCGImagePropertyExifPixelXDimension] as? Int, 32)
            XCTAssertEqual(exif[kCGImagePropertyExifPixelYDimension] as? Int, 24)
            XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:03:02 11:12:13")
            XCTAssertEqual(iptc[kCGImagePropertyIPTCCity] as? String, "Oslo")
            let tags = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(reader, 0, nil))
            XCTAssertEqual(CGImageMetadataCopyStringValueWithPath(tags, nil, "xmp:Rating" as CFString) as String?, "4")
        }
        XCTAssertEqual(EditRaster.jpegFilename("Camera.01.HEIC"), "Camera.01.jpg")
        XCTAssertNil(EditRaster.jpegFilename(nil))
    }
}
