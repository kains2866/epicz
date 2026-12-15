import CryptoKit
import Foundation
@preconcurrency import Photos

struct LibraryEditRecipe: Codable, Equatable {
    private static let identifier = "io.github.kains2866.epicz.render"
    private let renderVersion: Int
    private let cropSpace: String
    private let width: Int
    private let height: Int
    var turns = 0
    var degrees = 0.0
    var crop: CGRect?
    var lut: EpiczLUTReference?
    var lutSHA256: String?

    init(image: CGImage) {
        renderVersion = 1
        cropSpace = "turned-top-left-normalized"
        width = image.width
        height = image.height
    }

    private var turned: CGSize {
        turns.isMultiple(of: 2) ? CGSize(width: width, height: height) : CGSize(width: height, height: width)
    }

    private var pixelCrop: CropGeometry.Crop? {
        guard let crop else { return nil }
        return CropGeometry.Crop(center: CGPoint(x: (crop.midX - 0.5) * turned.width,
                                                 y: (crop.midY - 0.5) * turned.height),
                                 size: CGSize(width: crop.width * turned.width, height: crop.height * turned.height))
    }

    func matches(_ image: CGImage) -> Bool { image.width == width && image.height == height }

    var outputSize: CGSize { Straighten.outputSize(turned: turned, degrees: degrees, crop: pixelCrop) }

    private func validate() throws {
        guard renderVersion == 1, cropSpace == "turned-top-left-normalized", width > 0, height > 0,
              (0...3).contains(turns), abs(degrees) <= Straighten.maxDegrees,
              (lut == nil) == (lutSHA256 == nil) else { throw LibraryEditingError.invalidInput }
        if let lut {
            guard (0...1).contains(lut.intensity), !lut.assetName.hasPrefix("/"),
                  !lut.assetName.hasPrefix("file:"), lutSHA256?.utf8.count == 64 else { throw LibraryEditingError.invalidInput }
        }
        if let crop, let pixelCrop {
            // Straightening can move a valid corner beyond the unrotated bounds.
            guard crop.size.width > 0, crop.size.height > 0,
                  CropGeometry.contains(pixelCrop, image: turned, degrees: degrees,
                                        tolerance: CropGeometry.pixelTolerance) else { throw LibraryEditingError.invalidInput }
        }
    }

    // Hash and parse the same bounded snapshot through the store's directory descriptors.
    private static func snapshot(_ ref: EpiczLUTReference, store: EpiczLUTStore?) throws -> Data {
        try (store ?? EpiczLUTStore.applicationSupport()).cubeData(.init(id: ref.assetID, name: ref.assetName))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ ref: EpiczLUTReference) throws -> String { try digest(ref, store: nil) }

    static func digest(_ ref: EpiczLUTReference, store: EpiczLUTStore?) throws -> String {
        try hex(SHA256.hash(data: snapshot(ref, store: store)))
    }

    private func resolvedLUT(store: EpiczLUTStore?) throws -> EpiczLUT? {
        try validate()
        guard let lut else { return nil }
        let bytes = try Self.snapshot(lut, store: store)
        guard Self.hex(SHA256.hash(data: bytes)) == lutSHA256 else { throw EpiczLUTError.missingLUT(lut.assetID) }
        return try EpiczLUT.parse(bytes)
    }

    func render(source: CGImage) throws -> CGImage { try render(source: source, store: nil) }

    func render(source: CGImage, store: EpiczLUTStore?, geometry: CGImage? = nil, resolved: EpiczLUT? = nil) throws -> CGImage {
        guard matches(source) else { throw LibraryEditingError.changed }
        try validate()
        let filter = try resolved ?? resolvedLUT(store: store)
        var image = source
        if let geometry {
            guard outputSize == CGSize(width: geometry.width, height: geometry.height) else { throw LibraryEditingError.encoding }
            image = geometry
        } else if turns != 0 || degrees != 0 || crop != nil {
            guard let result = Straighten.render(source, quarterTurns: turns, degrees: degrees, crop: pixelCrop)
            else { throw LibraryEditingError.encoding }
            image = result
        }
        if let filter, let lut {
            guard filter.sourceSHA256 == lutSHA256 else { throw EpiczLUTError.missingLUT(lut.assetID) }
            return try filter.render(image, intensity: lut.intensity)
        }
        return image
    }

    // A foreign adjustment can supply a flattened base with the same dimensions as the original.
    // Bind the recipe to the exact input, without persisting its local path.
    static func fingerprint(_ input: PHContentEditingInput) throws -> String {
        guard let url = input.fullSizeImageURL else { throw LibraryEditingError.invalidInput }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        hash.update(data: Data("\(input.fullSizeImageOrientation):".utf8))
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hex(hash.finalize())
    }

    struct Adjustment: Codable {
        let recipe: LibraryEditRecipe
        let fingerprint: String
    }

    func validateForSave(store: EpiczLUTStore? = nil) throws {
        try validate()
        if let lut, try Self.digest(lut, store: store) != lutSHA256 { throw EpiczLUTError.missingLUT(lut.assetID) }
    }

    func adjustment(fingerprint: String, store: EpiczLUTStore? = nil) throws -> PHAdjustmentData {
        try validateForSave(store: store)
        let bytes = try JSONEncoder().encode(Adjustment(recipe: self, fingerprint: fingerprint))
        return PHAdjustmentData(formatIdentifier: Self.identifier, formatVersion: "2", data: bytes)
    }

    static func parsed(_ data: PHAdjustmentData) -> Adjustment? {
        guard data.formatIdentifier == identifier, data.formatVersion == "2",
              let value = try? JSONDecoder().decode(Adjustment.self, from: data.data),
              value.fingerprint.utf8.count == 64, (try? value.recipe.validate()) != nil else { return nil }
        return value
    }

    static func relink(_ url: URL, digest: String, store: EpiczLUTStore, defaults: UserDefaults = .standard) throws {
        let imported = try store.importCube(from: url) { bytes in
            guard hex(SHA256.hash(data: bytes)) == digest else { throw LibraryEditingError.invalidInput }
        }
        defaults.set(imported.asset.id.uuidString, forKey: "photoLibrary.relinked." + digest)
    }

    static func verified(_ data: PHAdjustmentData, store: EpiczLUTStore? = nil, defaults: UserDefaults = .standard) -> Adjustment? {
        guard let value = parsed(data) else { return nil }
        do {
            _ = try value.recipe.resolvedLUT(store: store)
            return value
        } catch {
            var recipe = value.recipe
            guard let ref = recipe.lut, let digest = recipe.lutSHA256,
                  let alias = defaults.string(forKey: "photoLibrary.relinked." + digest), let id = UUID(uuidString: alias) else { return nil }
            recipe.lut = .init(assetID: id, assetName: ref.assetName, intensity: ref.intensity)
            guard (try? recipe.resolvedLUT(store: store)) != nil else { return nil }
            return Adjustment(recipe: recipe, fingerprint: value.fingerprint)
        }
    }

    static func decode(_ data: PHAdjustmentData) -> Self? { verified(data)?.recipe }
    static func decode(_ data: PHAdjustmentData, store: EpiczLUTStore) -> Self? { verified(data, store: store)?.recipe }
}
