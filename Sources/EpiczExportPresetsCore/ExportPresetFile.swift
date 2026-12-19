import Darwin
import Foundation

import EpiczLUTCore

package enum EpiczExportPresetError: Error, Equatable {
    case invalidName
    case invalidSettings
    case duplicateName(String)
    case missingName(String)
    case corruptStore
    case unsupportedVersion(Int)
}

package struct ExportPresetRecord: Equatable {
    package static let qualityRange = 40.0...100.0

    package enum Format: String, Codable, CaseIterable {
        case jpeg = "public.jpeg"
        case png = "public.png"
        case heic = "public.heic"

        package var filenameExtension: String {
            switch self {
            case .jpeg: return "jpg"
            case .png: return "png"
            case .heic: return "heic"
            }
        }
    }

    package typealias LUT = EpiczLUTReference

    package struct Watermark: Equatable {
        package let style: WatermarkStyle
        package let text: String?

        package init(style: WatermarkStyle, text: String? = nil) {
            self.style = style
            self.text = text
        }
    }

    package struct Options: Equatable {
        package let keepMetadata: Bool
        package let stripGPS: Bool
        package let stripSerial: Bool
        package let maxLongEdge: Int?
        package let maxBytes: Int64?
        package let toSRGB: Bool
        package var effect: String?
        package let watermark: Watermark?
        package let border: BorderSpec?

        package init(keepMetadata: Bool = true, stripGPS: Bool = false, stripSerial: Bool = false,
                     maxLongEdge: Int? = nil, maxBytes: Int64? = nil, toSRGB: Bool = false,
                     effect: String? = nil, watermark: Watermark? = nil, border: BorderSpec? = nil) {
            self.keepMetadata = keepMetadata
            self.stripGPS = stripGPS
            self.stripSerial = stripSerial
            self.maxLongEdge = maxLongEdge
            self.maxBytes = maxBytes
            self.toSRGB = toSRGB
            self.effect = effect
            self.watermark = watermark
            self.border = border
        }
    }

    package let name: String
    package let format: Format
    package let quality: Double
    package let options: Options
    package let lut: LUT?

    package init(name: String, format: Format, quality: Double, options: Options, lut: LUT? = nil) throws {
        self.name = try exportPresetName(name)
        guard Self.qualityRange.contains(quality), (options.maxLongEdge ?? 1) > 0, (options.maxBytes ?? 1) > 0,
              lut.map({ (0...1).contains($0.intensity) }) ?? true,
              Self.effectMatchesLUT(options.effect, lut: lut),
              options.border?.isValidForPreset ?? true,
              options.watermark?.style.isValidForPreset ?? true else {
            throw EpiczExportPresetError.invalidSettings
        }
        self.format = format
        self.quality = quality
        self.options = options
        self.lut = lut
    }

    private static func effectMatchesLUT(_ effect: String?, lut: LUT?) -> Bool {
        guard let effect, EpiczExportLUTToken.isLUTEffect(effect) else { return true }
        guard let lut, let decoded = EpiczExportLUTToken.decode(effect) else { return false }
        return decoded.id == lut.assetID && decoded.intensity == lut.intensity
    }

    package func resolvedOptions(_ resolveLUT: (LUT) throws -> String) rethrows -> Options {
        guard let lut else { return options }
        var resolved = options
        resolved.effect = try resolveLUT(lut)
        return resolved
    }
}

package struct ExportPresetFile {
    package let directory: URL
    private let lutStore: EpiczLUTStore
    package var fileURL: URL { directory.appendingPathComponent("ExportPresets.json") }

    package init(directory: URL, lutStore: EpiczLUTStore? = nil) {
        self.directory = directory
        self.lutStore = lutStore ?? EpiczLUTStore(applicationDirectory: directory)
    }

    package func list() throws -> [ExportPresetRecord] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }

        do {
            let document = try JSONDecoder().decode(Document.self, from: data)
            let presets = try document.presets.map { try $0.preset() }
            guard Set(presets.map { exportPresetNameKey($0.name) }).count == presets.count else {
                throw EpiczExportPresetError.corruptStore
            }
            return presets
        } catch EpiczExportPresetError.unsupportedVersion(let version) {
            throw EpiczExportPresetError.unsupportedVersion(version)
        } catch {
            throw EpiczExportPresetError.corruptStore
        }
    }

    package func preset(named name: String) throws -> ExportPresetRecord {
        let name = try exportPresetName(name)
        let presets = try list()
        let index = try Self.requiredIndex(of: name, in: presets)
        return presets[index]
    }

    package func save(_ preset: ExportPresetRecord, replacingExisting: Bool = false) throws {
        try write { presets in
            if let id = preset.lut?.assetID, try lutStore.archivedAssets().contains(where: { $0.id == id }) {
                throw EpiczLUTError.missingLUT(id)
            }
            if replacingExisting {
                let index = try Self.requiredIndex(of: preset.name, in: presets)
                var updated = presets
                updated[index] = preset
                return updated
            }
            guard Self.index(of: preset.name, in: presets) == nil else {
                throw EpiczExportPresetError.duplicateName(preset.name)
            }
            return presets + [preset]
        }
    }

    package func rename(named name: String, to newName: String) throws {
        let name = try exportPresetName(name)
        let newName = try exportPresetName(newName)
        try write { presets in
            let index = try Self.requiredIndex(of: name, in: presets)
            if let existing = Self.index(of: newName, in: presets), existing != index {
                throw EpiczExportPresetError.duplicateName(newName)
            }
            let preset = presets[index]
            var updated = presets
            updated[index] = try ExportPresetRecord(name: newName, format: preset.format, quality: preset.quality,
                                                    options: preset.options, lut: preset.lut)
            return updated
        }
    }

    package func delete(named name: String) throws {
        let name = try exportPresetName(name)
        try write { presets in
            let index = try Self.requiredIndex(of: name, in: presets)
            var updated = presets
            updated.remove(at: index)
            return updated
        }
    }

    private static func index(of name: String, in presets: [ExportPresetRecord]) -> Int? {
        let key = exportPresetNameKey(name)
        return presets.firstIndex { exportPresetNameKey($0.name) == key }
    }

    private static func requiredIndex(of name: String, in presets: [ExportPresetRecord]) throws -> Int {
        guard let index = index(of: name, in: presets) else {
            throw EpiczExportPresetError.missingName(name)
        }
        return index
    }

    // Lock the directory because atomic replacement changes the JSON file's inode.
    // Always take this lock before the LUT preset lock, including across app instances.
    private func withLockedPresets(_ body: ([ExportPresetRecord]) throws -> Void) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw EpiczLUTError.fileAccess(directory, errno) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw EpiczLUTError.fileAccess(directory, errno) }
        }
        try body(list())
    }

    package func archiveLUT(_ asset: EpiczLUTAsset, validate: ([String]) throws -> Void) throws {
        try withLockedPresets { presets in
            let names = presets.filter { $0.lut?.assetID == asset.id }.map(\.name)
            try validate(names)
            guard names.isEmpty else { throw EpiczLUTError.invalidPreset }
            try lutStore.setArchived(true, asset: asset)
        }
    }

    private func write(_ update: ([ExportPresetRecord]) throws -> [ExportPresetRecord]) throws {
        try withLockedPresets { current in
            let presets = try update(current)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Document(presets: presets.map(StoredPreset.init)))
            try data.write(to: fileURL, options: .atomic)
        }
    }

    private struct Document: Codable {
        private static let currentVersion = 1
        let version: Int
        let presets: [StoredPreset]

        init(presets: [StoredPreset]) {
            version = Self.currentVersion
            self.presets = presets
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            guard version == Self.currentVersion else { throw EpiczExportPresetError.unsupportedVersion(version) }
            presets = try container.decode([StoredPreset].self, forKey: .presets)
        }
    }

    private struct StoredPreset: Codable {
        let name: String
        let format: ExportPresetRecord.Format
        let quality: Double
        let options: StoredOptions
        let lut: ExportPresetRecord.LUT?

        init(_ preset: ExportPresetRecord) {
            name = preset.name
            format = preset.format
            quality = preset.quality
            options = StoredOptions(preset.options)
            lut = preset.lut
        }

        func preset() throws -> ExportPresetRecord {
            try ExportPresetRecord(name: name, format: format, quality: quality, options: options.recordOptions, lut: lut)
        }
    }

    private struct StoredOptions: Codable {
        let keepMetadata: Bool
        let stripGPS: Bool
        let stripSerial: Bool
        let maxLongEdge: Int?
        let maxBytes: Int64?
        let toSRGB: Bool
        let effect: String?
        let watermark: StoredWatermark?
        let border: StoredBorder?

        init(_ options: ExportPresetRecord.Options) {
            keepMetadata = options.keepMetadata
            stripGPS = options.stripGPS
            stripSerial = options.stripSerial
            maxLongEdge = options.maxLongEdge
            maxBytes = options.maxBytes
            toSRGB = options.toSRGB
            effect = options.effect
            watermark = options.watermark.map(StoredWatermark.init)
            border = options.border.map(StoredBorder.init)
        }

        var recordOptions: ExportPresetRecord.Options {
            ExportPresetRecord.Options(keepMetadata: keepMetadata, stripGPS: stripGPS, stripSerial: stripSerial,
                                       maxLongEdge: maxLongEdge, maxBytes: maxBytes, toSRGB: toSRGB, effect: effect,
                                       watermark: watermark?.value, border: border?.value)
        }
    }

    // Border and watermark preferences have tolerant decoders. A preset requires the saved fields as written.
    private struct StoredBorder: Codable {
        let value: BorderSpec

        private enum CodingKeys: String, CodingKey {
            case w, h, pixels, fill, rgb, equalPercent, fitPercent, edge, customEdge, showExif
        }

        init(_ value: BorderSpec) {
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            value = try BorderSpec(w: fields.decode(Int.self, forKey: .w),
                                   h: fields.decode(Int.self, forKey: .h),
                                   pixels: fields.decode(Bool.self, forKey: .pixels),
                                   fill: fields.decode(BorderSpec.Fill.self, forKey: .fill),
                                   rgb: fields.decode(Int.self, forKey: .rgb),
                                   equalPercent: fields.decode(Double.self, forKey: .equalPercent),
                                   fitPercent: fields.decode(Double.self, forKey: .fitPercent),
                                   edge: fields.decode(Int.self, forKey: .edge),
                                   customEdge: fields.decode(Bool.self, forKey: .customEdge),
                                   showExif: fields.decode(Bool.self, forKey: .showExif))
        }

        func encode(to encoder: Encoder) throws {
            try value.encode(to: encoder)
        }
    }

    private struct StoredWatermark: Codable {
        let value: ExportPresetRecord.Watermark

        private enum CodingKeys: String, CodingKey {
            case style, text
        }

        private enum StyleKeys: String, CodingKey {
            case id, name, builtIn, kind, text, imageFile, layout, angle, spacing, anchor
            case margin, size, opacity, tint, customColor, edge, bold
        }

        init(_ value: ExportPresetRecord.Watermark) {
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let job = try decoder.container(keyedBy: CodingKeys.self)
            let fields = try job.nestedContainer(keyedBy: StyleKeys.self, forKey: .style)
            var style = WatermarkStyle()
            style.id = try fields.decode(UUID.self, forKey: .id)
            style.name = try fields.decode(String.self, forKey: .name)
            style.builtIn = try fields.decodeIfPresent(String.self, forKey: .builtIn)
            style.kind = try fields.decode(WatermarkStyle.Kind.self, forKey: .kind)
            style.text = try fields.decode(String.self, forKey: .text)
            style.imageFile = try fields.decodeIfPresent(String.self, forKey: .imageFile)
            style.layout = try fields.decode(WatermarkStyle.Layout.self, forKey: .layout)
            style.angle = try fields.decode(Double.self, forKey: .angle)
            style.spacing = try fields.decode(Double.self, forKey: .spacing)
            style.anchor = try fields.decode(WatermarkStyle.Anchor.self, forKey: .anchor)
            style.margin = try fields.decode(Double.self, forKey: .margin)
            style.size = try fields.decode(Double.self, forKey: .size)
            style.opacity = try fields.decode(Double.self, forKey: .opacity)
            style.tint = try fields.decode(WatermarkStyle.Tint.self, forKey: .tint)
            style.customColor = try fields.decode([Double].self, forKey: .customColor)
            style.edge = try fields.decode(WatermarkStyle.Edge.self, forKey: .edge)
            style.bold = try fields.decode(Bool.self, forKey: .bold)
            value = try ExportPresetRecord.Watermark(style: style, text: job.decodeIfPresent(String.self, forKey: .text))
        }

        func encode(to encoder: Encoder) throws {
            var job = encoder.container(keyedBy: CodingKeys.self)
            try job.encode(value.style, forKey: .style)
            try job.encodeIfPresent(value.text, forKey: .text)
        }
    }
}

private extension BorderSpec {
    var isValidForPreset: Bool {
        guard (0...20).contains(equalPercent), (0...20).contains(fitPercent),
              (0...0xFFFFFF).contains(rgb), edge == 0 || edge >= ExportSizeLimits.minimumLongEdge else { return false }
        if w == 0 && h == 0 { return !pixels }
        return BorderSpec.parseCustom(String(w), String(h)) != nil && pixels == (max(w, h) > 100)
    }
}

private extension WatermarkStyle {
    var isValidForPreset: Bool {
        (-180...180).contains(angle) && Self.spacingRange.contains(spacing)
            && Self.marginRange.contains(margin) && Self.sizeRange.contains(size) && (0...1).contains(opacity)
            && customColor.count == 3 && customColor.allSatisfy { (0...1).contains($0) }
    }
}

private func exportPresetName(_ name: String) throws -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
        throw EpiczExportPresetError.invalidName
    }
    return trimmed
}

private func exportPresetNameKey(_ name: String) -> String {
    name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
}
