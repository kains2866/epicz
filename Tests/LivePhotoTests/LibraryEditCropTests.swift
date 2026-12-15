import XCTest
@testable import Flipic

final class LibraryEditCropTests: XCTestCase {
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
