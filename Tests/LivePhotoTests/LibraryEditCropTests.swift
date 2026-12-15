import XCTest
@testable import Flipic

final class LibraryEditCropTests: XCTestCase {
    func testResizedCropAtRotatedEdgeSurvivesPixelSnapping() throws {
        let source = try XCTUnwrap(CGContext(data: nil, width: 4032, height: 3024, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        let image = CGSize(width: source.width, height: source.height)
        let degrees = 33.8
        let start = CropGeometry.Crop(rect: CGRect(x: -70.99901, y: 1000, width: 500, height: 500))
        XCTAssertTrue(CropGeometry.contains(start, image: image, degrees: degrees, tolerance: 0))
        let resized = CropGeometry.resized(start, handle: .bottom, to: CGPoint(x: start.center.x, y: 1900),
                                           aspect: nil, image: image, degrees: degrees, minSide: 40)
        // Both edges snap outward at the bottom-left corner, to (-71, 1772) about the image center.
        let rect = CropGeometry.pixelRect(resized, image: image, degrees: degrees)
        XCTAssertEqual(rect, CGRect(x: 1945, y: 2512, width: 500, height: 772))
        var recipe = LibraryEditRecipe(image: source)
        recipe.degrees = degrees
        recipe.crop = CGRect(x: rect.minX / image.width, y: rect.minY / image.height,
                             width: rect.width / image.width, height: rect.height / image.height)
        XCTAssertEqual(try recipe.render(source: source).height, 772)
        XCTAssertNoThrow(try recipe.validateForSave())
        recipe.crop?.origin.y += 1 / image.height
        XCTAssertThrowsError(try recipe.render(source: source))
        XCTAssertThrowsError(try recipe.validateForSave())
    }

    func testRoundedSquaresSurvivePreviewSaveAndReopen() throws {
        for (width, height, degrees, side) in [(4032, 3024, 17.9, 2402), (1920, 1080, 15.9, 874)] {
            let source = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
            let size = CGSize(width: width, height: height)
            let square = CropGeometry.Crop(center: .zero, size: CGSize(width: height, height: height))
            let fitted = CropGeometry.fitted(square, image: size, degrees: degrees, grow: true)
            let rect = CropGeometry.pixelRect(fitted, image: size, degrees: degrees)
            XCTAssertEqual(rect.size, CGSize(width: side, height: side))
            var recipe = LibraryEditRecipe(image: source)
            recipe.degrees = degrees
            recipe.crop = CGRect(x: rect.minX / size.width, y: rect.minY / size.height,
                                 width: rect.width / size.width, height: rect.height / size.height)
            XCTAssertEqual(try recipe.render(source: source).width, side)
            XCTAssertNoThrow(try recipe.validateForSave())
            let data = try recipe.adjustment(fingerprint: String(repeating: "a", count: 64))
            XCTAssertEqual(LibraryEditRecipe.decode(data)?.outputSize, rect.size)
            recipe.crop?.origin.y += 1 / size.height
            XCTAssertThrowsError(try recipe.render(source: source))
            XCTAssertThrowsError(try recipe.validateForSave())
        }
    }
}
