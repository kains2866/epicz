import Foundation

import EpiczExportPresetsCore

typealias BorderSpec = EpiczExportPresetsCore.BorderSpec
typealias WatermarkStyle = EpiczExportPresetsCore.WatermarkStyle
typealias EpiczExportLUTToken = EpiczExportPresetsCore.EpiczExportLUTToken
typealias EpiczExportPresetError = EpiczExportPresetsCore.EpiczExportPresetError

struct EpiczExportPreset: Equatable {
    typealias Format = ExportPresetRecord.Format
    typealias LUT = ExportPresetRecord.LUT

    static let qualityRange = ExportPresetRecord.qualityRange

    fileprivate let record: ExportPresetRecord

    var name: String { record.name }
    var format: Format { record.format }
    var quality: Double { record.quality }
    var options: ExportOptions { ExportOptions(record.options) }
    var lut: LUT? { record.lut }

    init(name: String, format: Format, quality: Double, options: ExportOptions, lut: LUT? = nil) throws {
        let watermark = options.watermark.map { ExportPresetRecord.Watermark(style: $0.style, text: $0.text) }
        let storedOptions = ExportPresetRecord.Options(keepMetadata: options.keepMetadata, stripGPS: options.stripGPS,
                                                       stripSerial: options.stripSerial, maxLongEdge: options.maxLongEdge,
                                                       maxBytes: options.maxBytes, toSRGB: options.toSRGB, effect: options.effect,
                                                       watermark: watermark, border: options.border)
        record = try ExportPresetRecord(name: name, format: format, quality: quality, options: storedOptions, lut: lut)
    }

    fileprivate init(record: ExportPresetRecord) {
        self.record = record
    }

    func resolvedOptions(_ resolveLUT: (LUT) throws -> String) rethrows -> ExportOptions {
        ExportOptions(try record.resolvedOptions(resolveLUT))
    }
}

struct EpiczExportPresetStore {
    static let shared = Self(directory: defaultDirectory)

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(AppInfo.dataFolderName, isDirectory: true)
    }

    private let file: ExportPresetFile
    var directory: URL { file.directory }
    var fileURL: URL { file.fileURL }

    init(directory: URL, lutStore: EpiczLUTStore? = nil) {
        file = ExportPresetFile(directory: directory, lutStore: lutStore)
    }

    func archiveLUT(_ asset: EpiczLUTAsset, validate: ([String]) throws -> Void) throws {
        try file.archiveLUT(asset, validate: validate)
    }

    func list() throws -> [EpiczExportPreset] {
        try file.list().map(EpiczExportPreset.init(record:))
    }

    func preset(named name: String) throws -> EpiczExportPreset {
        EpiczExportPreset(record: try file.preset(named: name))
    }

    func save(_ preset: EpiczExportPreset, replacingExisting: Bool = false) throws {
        try file.save(preset.record, replacingExisting: replacingExisting)
    }

    func rename(named name: String, to newName: String) throws {
        try file.rename(named: name, to: newName)
    }

    func delete(named name: String) throws {
        try file.delete(named: name)
    }
}

private extension ExportOptions {
    init(_ options: ExportPresetRecord.Options) {
        // Stored jobs already contain their export text and style. Keep them as saved.
        let job = options.watermark.map { WatermarkJob(storedStyle: $0.style, storedText: $0.text) }
        self.init(keepMetadata: options.keepMetadata, stripGPS: options.stripGPS, maxLongEdge: options.maxLongEdge,
                  maxBytes: options.maxBytes, toSRGB: options.toSRGB, effect: options.effect, watermark: job,
                  border: options.border, stripSerial: options.stripSerial)
    }
}

private extension WatermarkJob {
    init(storedStyle: WatermarkStyle, storedText: String?) {
        style = storedStyle
        text = storedText
    }
}
