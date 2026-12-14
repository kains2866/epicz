#if DEBUG
import Foundation

enum EpiczExportPresetsSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(in directory: URL) -> Int32 {
        let checks: [(String, (URL) throws -> Void)] = [
            ("complete export options round trip through the app store", roundTrip),
            ("stored watermark text and style are restored verbatim", storedWatermark),
            ("export preferences round-trip large preset byte limits", savedByteLimit),
            ("reloaded preset runs a real batch in the confirmed directory", batchExport),
        ]
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var failures = 0
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        } catch {
            print("EXPORTPRESETTEST FAIL could not create workspace: \(error)")
            return 1
        }
        defer { try? FileManager.default.removeItem(at: workspace) }
        for (index, check) in checks.enumerated() {
            let (name, runCheck) = check
            do {
                try runCheck(workspace.appendingPathComponent(String(index), isDirectory: true))
                print("EXPORTPRESETTEST ok \(name)")
            } catch {
                failures += 1
                print("EXPORTPRESETTEST FAIL \(name): \(error)")
            }
        }
        print("EXPORTPRESETTEST summary \(checks.count) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }

    private static func roundTrip(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        var style = WatermarkStyle()
        style.name = "Client logo"
        style.kind = .image
        style.imageFile = "managed-logo.png"
        style.layout = .single
        style.anchor = .topLeft
        style.opacity = 0.6
        let watermark = WatermarkJob(style: style, text: "Proof {index}")
        let border = BorderSpec(w: 20_000, h: 64, pixels: true, fill: .custom, rgb: 0x203040,
                                equalPercent: 8, fitPercent: 20, edge: 1600, customEdge: true)
        let options = ExportOptions(keepMetadata: false, stripGPS: true, maxLongEdge: 1920, maxBytes: 824_000,
                                    toSRGB: true, effect: "opaque-effect/v2", watermark: watermark, border: border,
                                    stripSerial: true)
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Portrait.cube", intensity: 0.625)
        let expected = try EpiczExportPreset(name: "  客户交付  ", format: .heic, quality: 83.5, options: options, lut: lut)
        try store.save(expected)
        let reopened = EpiczExportPresetStore(directory: directory)
        let actual = try reopened.preset(named: "客户交付")
        try expect(actual == expected && actual.name == "客户交付", "settings were changed during persistence")
        try expect(actual.options == options, "the app restored different export options")
        try expect(actual.options.border?.summary.hasSuffix("20%") == true, "valid border did not reach the summary")
        let resolved = try actual.resolvedOptions { selection in
            try expect(selection == lut, "the app lost the saved LUT selection")
            return EpiczExportLUTToken.encode(selection)
        }
        var expectedResolved = options
        expectedResolved.effect = EpiczExportLUTToken.encode(lut)
        try expect(resolved == expectedResolved, "LUT resolution changed other export options")

        let base = try EpiczExportPreset(name: "Default", format: .jpeg, quality: 100, options: ExportOptions())
        try reopened.save(base)
        let unchanged = try store.preset(named: "Default").resolvedOptions { _ in
            throw Failure(description: "a preset without a LUT invoked the resolver")
        }
        try expect(unchanged == ExportOptions(), "optional settings did not stay unset")
    }

    private static func storedWatermark(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        var job = WatermarkJob(style: WatermarkBuiltIn.proof.make())
        job.style.name = ""
        job.style.text = "Saved text"
        job.text = "  Saved text  "
        try store.save(EpiczExportPreset(name: "Legacy watermark", format: .png, quality: 80,
                                         options: ExportOptions(watermark: job)))
        let restored = try store.preset(named: "Legacy watermark").options.watermark
        try expect(restored == job, "loading the preset localized the style or discarded its stored text")
    }

    private static func savedByteLimit(in directory: URL) throws {
        let defaults = UserDefaults.standard
        let keys = ["export.keepMeta", "export.stripGPS", "export.stripSerial", "export.longEdgeOn", "export.longEdge",
                    "export.sizeOn", "export.sizeMB", "export.sizeBytes", "export.srgb"]
        let savedValues = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedValues { defaults.set(value, forKey: key) } }

        let store = EpiczExportPresetStore(directory: directory)
        let largeLimit = Int64(9_007_199_254_740_993)
        let preset = try EpiczExportPreset(name: "Large", format: .jpeg, quality: 85,
                                          options: ExportOptions(maxBytes: largeLimit))
        try store.save(preset)
        ExportOptions.saved = try store.preset(named: "Large").options
        try expect(ExportOptions.saved.maxBytes == largeLimit, "saving the preset's byte limit lost precision")

        ExportOptions.saved = ExportOptions(maxBytes: Int64.max)
        try expect(ExportOptions.saved.maxBytes == Int64.max, "maximum byte limit did not reopen")
        defaults.removeObject(forKey: "export.sizeBytes")
        try expect(ExportOptions.saved.maxBytes == Int64.max, "legacy MiB value overflowed")
        defaults.set(0.75, forKey: "export.sizeMB")
        try expect(ExportOptions.saved.maxBytes == 786_432, "ordinary legacy MiB value changed")
    }

    private static func batchExport(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory.appendingPathComponent("app-support"))
        let confirmed = directory.appendingPathComponent("confirmed-for-this-export")
        let sources = directory.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: confirmed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let first = sources.appendingPathComponent("one.jpg")
        let second = sources.appendingPathComponent("two.jpg")
        ExportSelfTest.makeSource(first)
        try FileManager.default.copyItem(at: first, to: second)
        let collision = confirmed.appendingPathComponent("one.png")
        let sentinel = Data("existing file".utf8)
        try sentinel.write(to: collision)
        let options = ExportOptions(keepMetadata: false, maxLongEdge: 256, toSRGB: true)
        try store.save(EpiczExportPreset(name: "Small", format: .png, quality: 76, options: options))
        let before = try Data(contentsOf: store.fileURL)
        let preset = try EpiczExportPresetStore(directory: store.fileURL.deletingLastPathComponent()).preset(named: "Small")
        let resolved = try preset.resolvedOptions { _ in throw Failure(description: "unexpected LUT") }
        let settings = BatchConvert.Settings(uti: preset.format.rawValue, ext: preset.format.filenameExtension,
                                             quality: preset.quality, options: resolved, outDir: confirmed,
                                             forceReencode: true)
        let summary = BatchConvert.run([first, second], settings: settings)
        try expect(summary.converted == 2 && summary.failed == 0, "batch converted \(summary.converted), failed \(summary.failed)")
        try expect(summary.outputs.map(\.lastPathComponent) == ["one 2.png", "two.png"], "batch ignored collision handling")
        try expect(Data(contentsOf: collision) == sentinel, "existing output was overwritten")
        try expect(summary.outputs.allSatisfy { output in
            let (width, height) = ExportSelfTest.size(output)
            return output.deletingLastPathComponent().path == confirmed.path && max(width, height) == 256
        }, "batch did not apply the format, dimension limit, or confirmed destination")
        try expect(Data(contentsOf: store.fileURL) == before, "batch persisted its destination")
    }
}
#endif
