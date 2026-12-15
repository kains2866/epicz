import CryptoKit
import Darwin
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
            guard crop.size.width > 0, crop.size.height > 0, crop.minX >= 0, crop.minY >= 0,
                  crop.maxX <= 1 + CGFloat.ulpOfOne, crop.maxY <= 1 + CGFloat.ulpOfOne,
                  CropGeometry.contains(pixelCrop, image: turned, degrees: degrees) else { throw LibraryEditingError.invalidInput }
        }
    }

    // EpiczLUTStore exposes a parsed cube only. Hash and parse the same bounded snapshot.
    private static func snapshot(_ ref: EpiczLUTReference, store: EpiczLUTStore?) throws -> Data {
        let root = try (store ?? EpiczLUTStore.applicationSupport()).rootDirectory
        let url = root.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(root.lastPathComponent).appendingPathComponent("Cubes/\(ref.assetID.uuidString).cube")
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw EpiczLUTError.missingLUT(ref.assetID) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= EpiczLUT.maximumFileBytes,
              let bytes = try handle.read(upToCount: EpiczLUT.maximumFileBytes + 1), bytes.count == info.st_size
        else { throw EpiczLUTError.invalidFile(url) }
        return bytes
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

    func render(source: CGImage, store: EpiczLUTStore?) throws -> CGImage {
        guard matches(source) else { throw LibraryEditingError.changed }
        let filter = try resolvedLUT(store: store)
        var image = source
        if turns != 0 || degrees != 0 || crop != nil {
            guard let result = Straighten.render(source, quarterTurns: turns, degrees: degrees, crop: pixelCrop)
            else { throw LibraryEditingError.encoding }
            image = result
        }
        if let filter, let lut { return try filter.render(image, intensity: lut.intensity) }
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

    static func verified(_ data: PHAdjustmentData, store: EpiczLUTStore? = nil) -> Adjustment? {
        guard data.formatIdentifier == identifier, data.formatVersion == "2",
              let value = try? JSONDecoder().decode(Adjustment.self, from: data.data),
              value.fingerprint.utf8.count == 64 else { return nil }
        do {
            _ = try value.recipe.resolvedLUT(store: store)
            return value
        } catch { return nil }
    }

    static func decode(_ data: PHAdjustmentData) -> Self? { verified(data)?.recipe }
    static func decode(_ data: PHAdjustmentData, store: EpiczLUTStore) -> Self? { verified(data, store: store)?.recipe }
}
