#if DEBUG
import CoreGraphics
import ImageIO
@preconcurrency import Photos

enum LibraryEditRecipeTests {
    static func run() -> Bool {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = EpiczLUTStore(rootDirectory: root)
            let cube = root.appendingPathComponent("test.cube")
            let bytes = Data(("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17*17*17)).utf8)
            try bytes.write(to: cube)
            let asset = try store.importCube(from: cube).asset
            let context = CGContext(data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: EpiczLUT.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for i in 0..<4 {
                context.setFillColor(red: i == 0 || i == 3 ? 1 : 0, green: i == 1 || i == 3 ? 1 : 0,
                                     blue: i == 2 ? 1 : 0, alpha: 1)
                context.fill(CGRect(x: i % 2 * 60, y: i / 2 * 50, width: 60, height: 50))
            }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 58, y: 60, width: 4, height: 32))
            let image = context.makeImage()!
            var recipe = LibraryEditRecipe(image: image)
            recipe.turns = 1
            recipe.degrees = 2
            recipe.crop = CGRect(x: 0.1, y: 10.0/120, width: 0.8, height: 100.0/120)
            recipe.lut = EpiczLUTReference(assetID: asset.id, assetName: asset.name, intensity: 0.4)
            recipe.lutSHA256 = try LibraryEditRecipe.digest(recipe.lut!, store: store)
            let fingerprint = String(repeating: "a", count: 64)
            let data = try recipe.adjustment(fingerprint: fingerprint, store: store)
            guard var reopened = LibraryEditRecipe.decode(data, store: store), reopened == recipe,
                  try LibraryEditRecipe.decode(reopened.adjustment(fingerprint: fingerprint, store: store), store: store) == recipe,
                  LibraryEditRecipe.decode(PHAdjustmentData(formatIdentifier: data.formatIdentifier,
                      formatVersion: "2", data: Data("{}".utf8)), store: store) == nil,
                  LibraryEditRecipe.decode(PHAdjustmentData(formatIdentifier: data.formatIdentifier,
                      formatVersion: "1", data: Data("baked-render".utf8)), store: store) == nil,
                  LibraryEditRecipe.decode(PHAdjustmentData(formatIdentifier: "other", formatVersion: "2",
                      data: data.data), store: store) == nil else { return false }
            let first = try reopened.render(source: image, store: store)
            reopened.lut = EpiczLUTReference(assetID: asset.id, assetName: asset.name, intensity: 0.2)
            let second = try reopened.render(source: image, store: store)
            let geometry = Straighten.render(image, quarterTurns: 1, degrees: 2,
                crop: CropGeometry.Crop(center: .zero, size: CGSize(width: 80, height: 100)))!
            let expected = try store.load(asset).render(geometry, intensity: 0.2)
            func pixels(_ image: CGImage) -> Data {
                let buffer = CGContext(data: nil, width: 80, height: 100, bitsPerComponent: 8, bytesPerRow: 320,
                                       space: EpiczLUT.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                buffer.draw(image, in: CGRect(x: 0, y: 0, width: 80, height: 100))
                return Data(bytes: buffer.data!, count: 32000)
            }
            guard second.width == 80, second.height == 100, pixels(first) != pixels(second),
                  pixels(second) == pixels(expected), (try? reopened.render(source: first, store: store)) == nil else { return false }
            let flat = try EditRaster.flatPhoto(second)
            guard let source = CGImageSourceCreateWithData(flat as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  decoded.width == 80, decoded.height == 100, decoded.colorSpace?.model == .rgb else { return false }
            for rect in [CGRect.zero, CGRect(x: -0.1, y: 0, width: 1, height: 1), CGRect(x: 0, y: 0, width: 1, height: 1)] {
                var invalid = recipe
                invalid.crop = rect
                guard (try? invalid.validateForSave(store: store)) == nil else { return false }
            }
            var invalid = recipe
            var corner = recipe
            corner.degrees = 45
            corner.crop = CGRect(x: -0.08, y: 0.48, width: 0.05, height: 0.04)
            try corner.validateForSave(store: store)
            invalid.degrees = .infinity
            guard (try? invalid.validateForSave(store: store)) == nil else { return false }
            let stored = root.appendingPathComponent("Cubes/\(asset.id.uuidString).cube")
            try (bytes + Data("# changed\n".utf8)).write(to: stored)
            guard LibraryEditRecipe.decode(data, store: store) == nil else { return false }
            try FileManager.default.removeItem(at: stored)
            guard LibraryEditRecipe.decode(data, store: store) == nil, (try? recipe.render(source: image, store: store)) == nil else { return false }
            let suite = UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            guard (try? LibraryEditRecipe.relink(cube, digest: fingerprint, store: store, defaults: defaults)) == nil else { return false }
            try LibraryEditRecipe.relink(cube, digest: recipe.lutSHA256!, store: store, defaults: defaults)
            guard let linked = LibraryEditRecipe.verified(data, store: store, defaults: defaults) else { return false }
            return try pixels(linked.recipe.render(source: image, store: store)) == pixels(first)
        } catch {
            print("LibraryEditRecipeTests: \(error)")
            return false
        }
    }
}
#endif
