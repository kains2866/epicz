import CoreGraphics
import CryptoKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation

package struct EpiczLUTReference: Codable, Equatable {
    package let assetID: UUID
    package let assetName: String
    package let intensity: Double

    package init(assetID: UUID, assetName: String, intensity: Double) {
        self.assetID = assetID
        self.assetName = assetName
        self.intensity = intensity
    }
}

package enum EpiczLUTError: LocalizedError, Equatable {
    case fileTooLarge(limit: Int)
    case invalidEncoding
    case invalidLine(Int, String)
    case missingDimension
    case unsupportedDimension(Int)
    case invalidDomain
    case sampleCount(expected: Int, actual: Int)
    case invalidIntensity
    case unsupportedColorSpace
    case renderingFailed
    case invalidFile(URL)
    case fileAccess(URL, Int32)
    case applicationSupportUnavailable
    case missingLUT(UUID)
    case invalidPreset
    case invalidPresetStore

    package var errorDescription: String? {
        switch self {
        case .fileTooLarge(let limit): return "The file exceeds the \(limit)-byte size limit."
        case .invalidEncoding: return "The LUT is not valid UTF-8 text."
        case .invalidLine(let line, let reason): return "Invalid .cube data on line \(line). \(reason)"
        case .missingDimension: return "The .cube file must declare LUT_3D_SIZE."
        case .unsupportedDimension(let size): return "The \(size)-point LUT is unsupported. Use 17, 33, 64, or 65."
        case .invalidDomain: return "Each LUT input maximum must exceed its minimum within a usable range."
        case .sampleCount(let expected, let actual): return "Expected \(expected) LUT samples but found \(actual)."
        case .invalidIntensity: return "LUT intensity must be a finite number from 0 to 1."
        case .unsupportedColorSpace: return "The image color profile cannot be used for LUT rendering."
        case .renderingFailed: return "Core Image could not render the LUT."
        case .invalidFile(let url): return "The file \(url.lastPathComponent) must be a regular local file."
        case .fileAccess(let url, let code): return "Could not access \(url.lastPathComponent). \(String(cString: strerror(code)))"
        case .applicationSupportUnavailable: return "The Application Support directory is unavailable."
        case .missingLUT(let id): return "The imported LUT \(id.uuidString) is missing."
        case .invalidPreset: return "Enter a name for the LUT preset."
        case .invalidPresetStore: return "The LUT preset data is invalid or uses an unsupported version."
        }
    }
}

package struct EpiczLUT: Sendable {
    package static let maximumFileBytes = 32 * 1024 * 1024
    private static let supportedDimensions = [17, 33, 64, 65]
    private static let defaultMin = SIMD3<Float>(repeating: 0)
    private static let defaultMax = SIMD3<Float>(repeating: 1)
    package static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)!
    private static let context = makeContext()

    package static func makeContext() -> CIContext {
        CIContext(options: [
            .workingColorSpace: extendedSRGB,
            .workingFormat: CIFormat.RGBAf.rawValue,
            .cacheIntermediates: false
        ])
    }

    package static func outputProfile(for source: CGColorSpace) -> CGColorSpace {
        source.model == .rgb ? source : (CGColorSpaceUsesExtendedRange(source) ? extendedSRGB : sRGB)
    }

    package let title: String?
    package let dimension: Int
    package let domainMin: SIMD3<Float>
    package let domainMax: SIMD3<Float>
    private let cubeData: Data
    package let sourceSHA256: String

    package static func parse(_ data: Data) throws -> Self {
        guard data.count <= maximumFileBytes else { throw EpiczLUTError.fileTooLarge(limit: maximumFileBytes) }
        guard let text = String(data: data, encoding: .utf8) else { throw EpiczLUTError.invalidEncoding }
        var remaining = text[...]
        if remaining.first == "\u{FEFF}" { remaining = remaining.dropFirst() }
        var title: String?
        var dimension: Int?
        var domainMin: SIMD3<Float>?
        var domainMax: SIMD3<Float>?
        var entries: [Float] = []
        var expectedCount = 0
        var lineNumber = 0
        while !remaining.isEmpty {
            let end = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
            let line = remaining[..<end]
            remaining = end == remaining.endIndex ? remaining[end...] : remaining.suffix(from: remaining.index(after: end))
            lineNumber += 1
            let content = line.drop(while: \.isWhitespace)
            guard !content.isEmpty, content.first != "#" else { continue }
            let keyword = content.prefix(while: { !$0.isWhitespace && $0 != "#" })
            let arguments = content.dropFirst(keyword.count)
            let error = EpiczLUTError.invalidLine(lineNumber, "Unexpected or malformed directive or sample.")
            if keyword == "TITLE" {
                let quoted = arguments.drop(while: \.isWhitespace)
                guard title == nil, entries.isEmpty, quoted.first == "\"",
                      let endQuote = quoted.dropFirst().firstIndex(of: "\"") else { throw error }
                let trailing = quoted[quoted.index(after: endQuote)...].drop(while: \.isWhitespace)
                guard trailing.isEmpty || trailing.first == "#" else { throw error }
                title = String(quoted[quoted.index(after: quoted.startIndex)..<endQuote])
                continue
            }
            let fields = content.prefix(while: { $0 != "#" }).split(maxSplits: 4, whereSeparator: \.isWhitespace)
            switch keyword {
            case "LUT_3D_SIZE":
                guard dimension == nil, fields.count == 2, let size = Int(fields[1]) else { throw error }
                guard supportedDimensions.contains(size) else { throw EpiczLUTError.unsupportedDimension(size) }
                dimension = size
                expectedCount = size * size * size
                entries.reserveCapacity(expectedCount * 4)
            case "DOMAIN_MIN":
                guard entries.isEmpty, domainMin == nil, let vector = rgb(fields.dropFirst()) else { throw error }
                domainMin = vector
            case "DOMAIN_MAX":
                guard entries.isEmpty, domainMax == nil, let vector = rgb(fields.dropFirst()) else { throw error }
                domainMax = vector
            case "LUT_3D_INPUT_RANGE":
                guard entries.isEmpty, fields.count == 3, domainMin == nil, domainMax == nil,
                      let low = finite(fields[1]), let high = finite(fields[2]) else { throw error }
                domainMin = SIMD3(repeating: low)
                domainMax = SIMD3(repeating: high)
            default:
                guard dimension != nil, let vector = rgb(fields[...]) else { throw error }
                guard entries.count < expectedCount * 4 else {
                    throw EpiczLUTError.sampleCount(expected: expectedCount, actual: expectedCount + 1)
                }
                entries.append(vector.x)
                entries.append(vector.y)
                entries.append(vector.z)
                entries.append(1)
            }
        }
        guard let dimension else { throw EpiczLUTError.missingDimension }
        let low = domainMin ?? defaultMin
        let high = domainMax ?? defaultMax
        _ = try domainTransform(low: low, high: high)
        guard entries.count == expectedCount * 4 else {
            throw EpiczLUTError.sampleCount(expected: expectedCount, actual: entries.count / 4)
        }
        return Self(title: title, dimension: dimension, domainMin: low, domainMax: high,
                    cubeData: entries.withUnsafeBytes { Data($0) },
                    sourceSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private static func finite(_ value: Substring) -> Float? {
        guard let number = Float(value), number.isFinite else { return nil }
        return number
    }

    private static func rgb(_ fields: ArraySlice<Substring>) -> SIMD3<Float>? {
        guard fields.count == 3,
              let red = finite(fields[fields.startIndex]),
              let green = finite(fields[fields.startIndex + 1]),
              let blue = finite(fields[fields.startIndex + 2]) else { return nil }
        return SIMD3(red, green, blue)
    }

    private static func domainTransform(low: SIMD3<Float>, high: SIMD3<Float>) throws
        -> (scale: SIMD3<Float>, bias: SIMD3<Float>) {
        let width = SIMD3<Double>(high) - SIMD3<Double>(low)
        let scale = SIMD3<Float>(1 / width)
        let bias = SIMD3<Float>(-SIMD3<Double>(low) / width)
        for channel in 0..<3 {
            guard scale[channel] > 0, scale[channel].isFinite, bias[channel].isFinite else {
                throw EpiczLUTError.invalidDomain
            }
        }
        return (scale, bias)
    }

    fileprivate static func validateIntensity(_ intensity: Double) throws {
        guard (0...1).contains(intensity) else { throw EpiczLUTError.invalidIntensity }
    }

    package func render(_ image: CGImage, intensity: Double, context: CIContext? = nil) throws -> CGImage {
        try Self.validateIntensity(intensity)
        if intensity == 0 { return image }
        guard let profile = image.colorSpace else { throw EpiczLUTError.unsupportedColorSpace }
        let source: CGImage
        let sourceProfile: CGColorSpace
        if profile.model == .indexed {
            guard let base = profile.baseColorSpace, base.model == .rgb else {
                throw EpiczLUTError.unsupportedColorSpace
            }
            source = try Self.expandIndexed(image, in: base)
            sourceProfile = base
        } else {
            source = image
            sourceProfile = profile
        }
        guard sourceProfile.model == .rgb || sourceProfile.model == .monochrome else {
            throw EpiczLUTError.unsupportedColorSpace
        }
        let outputProfile = Self.outputProfile(for: sourceProfile)
        let format: CIFormat = source.bitmapInfo.contains(.floatComponents) ? .RGBAf
            : (source.bitsPerComponent > 8 ? .RGBA16 : .RGBA8)

        let input = CIImage(cgImage: source, options: [.colorSpace: sourceProfile])
        let result = try gradedImage(input, intensity: intensity)
        guard let output = (context ?? Self.context).createCGImage(result, from: input.extent, format: format,
                                                      colorSpace: outputProfile, deferred: false),
              output.colorSpace == outputProfile else {
            throw EpiczLUTError.renderingFailed
        }
        return output
    }

    package func gradedImage(_ input: CIImage, intensity: Double) throws -> CIImage {
        try Self.validateIntensity(intensity)
        if intensity == 0 { return input }
        var lookupInput = input
        if domainMin != Self.defaultMin || domainMax != Self.defaultMax {
            let (scale, bias) = try Self.domainTransform(low: domainMin, high: domainMax)
            let normalize = CIFilter.colorMatrix()
            normalize.inputImage = input
            normalize.rVector = CIVector(x: CGFloat(scale.x), y: 0, z: 0, w: 0)
            normalize.gVector = CIVector(x: 0, y: CGFloat(scale.y), z: 0, w: 0)
            normalize.bVector = CIVector(x: 0, y: 0, z: CGFloat(scale.z), w: 0)
            normalize.biasVector = CIVector(x: CGFloat(bias.x), y: CGFloat(bias.y), z: CGFloat(bias.z), w: 0)
            guard let normalized = normalize.outputImage else { throw EpiczLUTError.renderingFailed }
            lookupInput = normalized
        }
        let cube = CIFilter.colorCube()
        cube.inputImage = lookupInput
        cube.cubeDimension = Float(dimension)
        cube.cubeData = cubeData
        cube.extrapolate = false
        guard let graded = cube.outputImage else { throw EpiczLUTError.renderingFailed }

        var result = graded
        if intensity < 1 {
            let blend = CIFilter.dissolveTransition()
            blend.inputImage = input
            blend.targetImage = graded
            blend.time = Float(intensity)
            guard let blended = blend.outputImage else { throw EpiczLUTError.renderingFailed }
            result = blended
        }
        return result
    }

    private static func expandIndexed(_ image: CGImage, in base: CGColorSpace) throws -> CGImage {
        guard let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: base,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw EpiczLUTError.renderingFailed
        }
        bitmap.setBlendMode(.copy)
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let expanded = bitmap.makeImage() else { throw EpiczLUTError.renderingFailed }
        return expanded
    }
}

package struct EpiczLUTAsset: Codable, Equatable, Sendable {
    package let id: UUID
    package let name: String

    package init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

package struct EpiczLUTPreset: Codable, Equatable, Sendable {
    package let id: UUID
    package let name: String
    package let lut: EpiczLUTAsset
    package let intensity: Double
}

package struct EpiczLUTStore: Sendable {
    package let rootDirectory: URL
    private static let presetsFilename = "Presets.json"
    private static let maximumPresetBytes = 1024 * 1024

    package init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    private struct PresetFile: Codable {
        let version: Int
        let presets: [EpiczLUTPreset]
    }

    package static func applicationSupport(directoryName: String) throws -> Self {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw EpiczLUTError.applicationSupportUnavailable
        }
        let appDirectory = base.appendingPathComponent(directoryName,
                                                       isDirectory: true)
        return Self(applicationDirectory: appDirectory)
    }

    package init(applicationDirectory: URL) {
        self.init(rootDirectory: applicationDirectory.appendingPathComponent("LUTs", isDirectory: true))
    }

    package func importCube(from source: URL, reusing candidates: [EpiczLUTAsset] = [],
                            validate: (Data) throws -> Void = { _ in }) throws -> (asset: EpiczLUTAsset, lut: EpiczLUT) {
        guard source.isFileURL, source.pathExtension.lowercased() == "cube" else {
            throw EpiczLUTError.invalidFile(source)
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Self.read(source, limit: EpiczLUT.maximumFileBytes)
        try validate(data)
        let lut = try EpiczLUT.parse(data)
        for candidate in candidates.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard let bytes = try? cubeData(candidate), bytes.count == data.count,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == lut.sourceSHA256,
                  bytes == data else { continue }
            return (candidate, lut)
        }
        let title = lut.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let asset = EpiczLUTAsset(id: UUID(), name: title.flatMap { $0.isEmpty ? nil : $0 }
                                  ?? source.deletingPathExtension().lastPathComponent)
        try withCubes(create: true) { directory, url in
            try Self.write(data, named: Self.filename(for: asset), at: directory, in: url, replacing: false)
        }
        return (asset, lut)
    }

    private static func filename(for asset: EpiczLUTAsset) -> String { "\(asset.id.uuidString).cube" }

    package func load(_ asset: EpiczLUTAsset) throws -> EpiczLUT {
        try EpiczLUT.parse(cubeData(asset))
    }

    package func cubeData(_ asset: EpiczLUTAsset) throws -> Data {
        do {
            return try withCubes(create: false) { directory, url in
                try Self.read(url.appendingPathComponent(Self.filename(for: asset)), at: directory,
                              limit: EpiczLUT.maximumFileBytes)
            }
        } catch EpiczLUTError.fileAccess(_, ENOENT) {
            throw EpiczLUTError.missingLUT(asset.id)
        }
    }

    package func loadPresets() throws -> [EpiczLUTPreset] {
        do {
            return try withRoot(create: false, readPresets)
        } catch EpiczLUTError.fileAccess(_, ENOENT) {
            return []
        }
    }

    private func readPresets(at directory: Int32) throws -> [EpiczLUTPreset] {
        let url = rootDirectory.appendingPathComponent(Self.presetsFilename)
        let data: Data
        do {
            data = try Self.read(url, at: directory, limit: Self.maximumPresetBytes)
        } catch EpiczLUTError.fileAccess(_, ENOENT) {
            return []
        }
        guard let file = try? JSONDecoder().decode(PresetFile.self, from: data), file.version == 1,
              Set(file.presets.map(\.id)).count == file.presets.count,
              Set(file.presets.map(\.name)).count == file.presets.count,
              file.presets.allSatisfy({
                  !$0.name.isEmpty && $0.name == $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    && (0...1).contains($0.intensity)
              }) else {
            throw EpiczLUTError.invalidPresetStore
        }
        return file.presets
    }

    package func savePreset(named name: String, lut: EpiczLUTAsset, intensity: Double) throws -> EpiczLUTPreset {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw EpiczLUTError.invalidPreset }
        try EpiczLUT.validateIntensity(intensity)
        _ = try load(lut)
        return try withPresetLock { directory in
            guard try !archive(at: directory).contains(where: { $0.asset.id == lut.id }) else {
                throw EpiczLUTError.missingLUT(lut.id)
            }
            var presets = try readPresets(at: directory)
            let match = presets.firstIndex(where: { $0.name == name })
            let preset = EpiczLUTPreset(id: match.map { presets[$0].id } ?? UUID(), name: name,
                                        lut: lut, intensity: intensity)
            if let match {
                presets[match] = preset
            } else {
                presets.append(preset)
            }
            try writePresets(presets, at: directory)
            return preset
        }
    }

    package func removePreset(id: UUID) throws {
        do {
            try withPresetLock { directory in
                let presets = try readPresets(at: directory)
                let remaining = presets.filter { $0.id != id }
                if remaining.count != presets.count { try writePresets(remaining, at: directory) }
            }
        } catch EpiczLUTError.fileAccess(let url, ENOENT)
            where url == rootDirectory || url == rootDirectory.deletingLastPathComponent() {
            return
        }
    }

    package func renamePreset(id: UUID, to name: String) throws -> EpiczLUTPreset {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try withPresetLock { directory in
            var presets = try readPresets(at: directory)
            guard !name.isEmpty, let index = presets.firstIndex(where: { $0.id == id }),
                  !presets.contains(where: { $0.id != id && $0.name == name }) else { throw EpiczLUTError.invalidPreset }
            let old = presets[index]
            let updated = EpiczLUTPreset(id: id, name: name, lut: old.lut, intensity: old.intensity)
            presets[index] = updated
            try writePresets(presets, at: directory)
            return updated
        }
    }

    // Only visibility changes. Offline Photos recipes can still resolve the original UUID and bytes.
    private struct Archived: Codable {
        let asset: EpiczLUTAsset
        let digest: String
    }

    private static let archiveName = "Archived.json"

    private func archive(at directory: Int32) throws -> [Archived] {
        let url = rootDirectory.appendingPathComponent(Self.archiveName)
        do {
            let data = try Self.read(url, at: directory, limit: Self.maximumPresetBytes)
            let entries = try JSONDecoder().decode([Archived].self, from: data)
            guard Set(entries.map(\.asset.id)).count == entries.count,
                  entries.allSatisfy({ !$0.asset.name.isEmpty && $0.digest.count == 64 && $0.digest.allSatisfy(\.isHexDigit) })
            else { throw EpiczLUTError.invalidPresetStore }
            return entries
        } catch EpiczLUTError.fileAccess(_, ENOENT) { return [] }
    }

    package func archivedAssets() throws -> [EpiczLUTAsset] {
        do { return try withRoot(create: false) { try archive(at: $0).map(\.asset) } }
        catch EpiczLUTError.fileAccess(_, ENOENT) { return [] }
    }

    package func setArchived(_ archived: Bool, asset: EpiczLUTAsset) throws {
        try withPresetLock { directory in
            var entries = try archive(at: directory)
            let digest = try load(asset).sourceSHA256
            if archived {
                guard !entries.contains(where: { $0.asset.id == asset.id }),
                      try !readPresets(at: directory).contains(where: { $0.lut.id == asset.id })
                else { throw EpiczLUTError.invalidPreset }
                entries.append(Archived(asset: asset, digest: digest))
            } else {
                guard let index = entries.firstIndex(where: { $0.asset == asset && $0.digest == digest })
                else { throw EpiczLUTError.missingLUT(asset.id) }
                entries.remove(at: index)
            }
            let data = try JSONEncoder().encode(entries)
            guard data.count <= Self.maximumPresetBytes else { throw EpiczLUTError.fileTooLarge(limit: Self.maximumPresetBytes) }
            try Self.write(data, named: Self.archiveName, at: directory, in: rootDirectory, replacing: true)
        }
    }

    private func writePresets(_ presets: [EpiczLUTPreset], at directory: Int32) throws {
        let data = try JSONEncoder().encode(PresetFile(version: 1, presets: presets))
        guard data.count <= Self.maximumPresetBytes else {
            throw EpiczLUTError.fileTooLarge(limit: Self.maximumPresetBytes)
        }
        try Self.write(data, named: Self.presetsFilename, at: directory, in: rootDirectory, replacing: true)
    }

    private func withPresetLock<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        try withRoot(create: false) { directory in
            while flock(directory, LOCK_EX) != 0 {
                if errno != EINTR { throw EpiczLUTError.fileAccess(rootDirectory, errno) }
            }
            return try body(directory)
        }
    }

    private func withRoot<Result>(create: Bool, _ body: (Int32) throws -> Result) throws -> Result {
        guard rootDirectory.isFileURL, !rootDirectory.lastPathComponent.isEmpty else {
            throw EpiczLUTError.invalidFile(rootDirectory)
        }
        let parent = rootDirectory.deletingLastPathComponent()
        if create { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw EpiczLUTError.fileAccess(parent, errno) }
        defer { close(directory) }
        return try Self.withDirectory(rootDirectory, at: directory, create: create, body)
    }

    private func withCubes<Result>(create: Bool, _ body: (Int32, URL) throws -> Result) throws -> Result {
        let cubes = rootDirectory.appendingPathComponent("Cubes", isDirectory: true)
        return try withRoot(create: create) { root in
            try Self.withDirectory(cubes, at: root, create: create) { try body($0, cubes) }
        }
    }

    private static func withDirectory<Result>(
        _ url: URL, at parent: Int32, create: Bool, _ body: (Int32) throws -> Result
    ) throws -> Result {
        let name = url.lastPathComponent
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST {
            throw EpiczLUTError.fileAccess(url, errno)
        }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw EpiczLUTError.fileAccess(url, errno) }
        defer { close(directory) }
        return try body(directory)
    }

    private static func read(_ url: URL, at directory: Int32 = AT_FDCWD, limit: Int) throws -> Data {
        let path = directory == AT_FDCWD ? url.path : url.lastPathComponent
        let fd = openat(directory, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw EpiczLUTError.fileAccess(url, errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw EpiczLUTError.fileAccess(url, errno) }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw EpiczLUTError.invalidFile(url) }
        guard metadata.st_size <= limit else { throw EpiczLUTError.fileTooLarge(limit: limit) }
        var data = Data()
        data.reserveCapacity(Int(metadata.st_size))
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            if data.count > limit { throw EpiczLUTError.fileTooLarge(limit: limit) }
        }
        return data
    }

    private static func write(_ data: Data, named name: String, at directory: Int32, in parent: URL,
                              replacing: Bool) throws {
        let temporary = ".\(UUID().uuidString).tmp"
        let url = parent.appendingPathComponent(name)
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw EpiczLUTError.fileAccess(url, errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlinkat(directory, temporary, 0) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        let result = replacing ? renameat(directory, temporary, directory, name)
            : renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
        guard result == 0 else { throw EpiczLUTError.fileAccess(url, errno) }
    }
}
