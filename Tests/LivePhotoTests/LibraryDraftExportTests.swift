import XCTest
@testable import Flipic

final class LibraryDraftExportTests: XCTestCase {
    func testDraftUsesCameraStemAndInputBytes() throws {
        let image = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: source) }
        let jpeg = try EditRaster.flatPhoto(image)
        try jpeg.write(to: source)
        let draft = try LibraryPhotoExport.stageDraft(image, metadataURL: source, filename: "Camera.01.HEIC")
        XCTAssertEqual(draft.url.lastPathComponent, "Camera.01.tiff")
        XCTAssertEqual(draft.sourceBytes, Int64(jpeg.count))
        XCTAssertNotEqual(try Data(contentsOf: draft.url).count, jpeg.count)
        let fallback = try LibraryPhotoExport.stageDraft(image, metadataURL: nil, filename: "../outside.jpg")
        XCTAssertEqual(fallback.url.lastPathComponent, "Photo.tiff")
        XCTAssertNil(fallback.sourceBytes)
    }
}
