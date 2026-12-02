import Foundation

enum EpiczExportPresetsSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(in directory: URL) -> Int32 {
        let checks: [(String, (URL) throws -> Void)] = [
            ("complete settings round trip without destination", roundTrip),
            ("create, look up, update, rename and delete across store instances", names),
            ("invalid names and settings leave existing presets intact", validation),
            ("quality matches the single and batch export sliders", qualityRange),
            ("raw LUT tokens require a matching asset and intensity", lutTokenValidation),
            ("corrupt and future-version files are preserved", corruptStorage),
            ("invalid border fields are rejected before export", borderValidation),
            ("invalid watermark fields are rejected before repair", watermarkValidation),
            ("rejected settings preserve the last usable document", failedWrite),
            ("concurrent store instances keep all writes", concurrentWrites),
            ("missing LUT blocks resolution and can be replaced", missingLUT),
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

    private static func rejects(_ expected: EpiczExportPresetError, _ action: () throws -> Void) throws {
        do {
            try action()
        } catch let error as EpiczExportPresetError {
            try expect(error == expected, "expected \(expected), got \(error)")
            return
        }
        throw Failure(description: "expected \(expected)")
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
        let border = BorderSpec(w: 1200, h: 800, pixels: true, fill: .custom, rgb: 0x203040,
                                equalPercent: 8, fitPercent: 12, edge: 1600, customEdge: true, showExif: true)
        let options = ExportOptions(keepMetadata: false, stripGPS: true, maxLongEdge: 1920, maxBytes: 824_000,
                                    toSRGB: true, effect: "opaque-effect/v2", watermark: watermark, border: border,
                                    stripSerial: true)
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Portrait.cube", intensity: 0.625)
        let expected = try EpiczExportPreset(name: "  客户交付  ", format: .heic, quality: 83.5, options: options, lut: lut)
        try store.save(expected)
        let reopened = EpiczExportPresetStore(directory: directory)
        let actual = try reopened.preset(named: "客户交付")
        try expect(actual == expected && actual.name == "客户交付", "settings were changed during persistence")
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        let entries = file?["presets"] as? [[String: Any]]
        let keys = Set(entries?.first?.keys.map { $0 } ?? [])
        try expect(file?["version"] as? Int == 1 && keys == ["name", "format", "quality", "options", "lut"],
                   "unexpected version or preset fields: \(keys)")
        let base = try EpiczExportPreset(name: "Default", format: .jpeg, quality: 100, options: ExportOptions())
        try reopened.save(base)
        let unchanged = try store.preset(named: "Default").resolvedOptions { _ in
            throw Failure(description: "a preset without a LUT invoked the resolver")
        }
        try expect(unchanged == ExportOptions(), "optional settings did not stay unset")
        let builtIn = try EpiczExportPreset(name: "Built-in effect", format: .jpeg, quality: 100,
                                            options: ExportOptions(effect: "existing-effect"))
        try reopened.save(builtIn)
        try expect(try store.preset(named: "Built-in effect").resolvedOptions { _ in
            throw Failure(description: "a built-in effect invoked the LUT resolver")
        }.effect == "existing-effect", "opaque effect did not round-trip without a LUT")
    }

    private static func names(in directory: URL) throws {
        let first = EpiczExportPresetStore(directory: directory)
        let second = EpiczExportPresetStore(directory: directory)
        try expect(first.list().isEmpty, "a missing file should initialize an empty store")
        try first.save(EpiczExportPreset(name: " Proofs ", format: .jpeg, quality: 88, options: ExportOptions()))
        let other = try EpiczExportPreset(name: "Archive", format: .png, quality: 91, options: ExportOptions())
        try second.save(other)
        try expect(first.list().map(\.name) == ["Proofs", "Archive"], "writes were lost or reordered")
        try expect(first.preset(named: " proofs ").name == "Proofs", "lookup ignored normalized name")
        try rejects(.duplicateName("PROOFS")) {
            try second.save(EpiczExportPreset(name: "PROOFS", format: .heic, quality: 50, options: ExportOptions()))
        }
        try rejects(.duplicateName("archive")) { try second.rename(named: "Proofs", to: "archive") }
        try second.rename(named: "proofs", to: "PROOFS")
        try second.rename(named: "PROOFS", to: " Delivery ")
        let renamed = try first.preset(named: "delivery")
        try expect(renamed.name == "Delivery" && renamed.format == .jpeg && renamed.quality == 88,
                   "rename changed preset settings")
        let updated = try EpiczExportPreset(name: renamed.name, format: .heic, quality: 92, options: ExportOptions())
        try second.save(updated, replacingExisting: true)
        try expect(first.list() == [updated, other], "replacement changed order or contents")
        try rejects(.missingName("Proofs")) { _ = try first.preset(named: "Proofs") }
        try second.delete(named: " DELIVERY ")
        try expect(first.list() == [other], "delete left the wrong presets")
        try rejects(.missingName("Delivery")) { try first.delete(named: "Delivery") }
        try rejects(.missingName("Delivery")) { try first.rename(named: "Delivery", to: "New") }
        try rejects(.missingName("Delivery")) { try first.save(updated, replacingExisting: true) }
    }

    private static func validation(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let valid = try EpiczExportPreset(name: "Proof", format: .jpeg, quality: 80, options: ExportOptions())
        try store.save(valid)
        for name in ["", "　 \t\n", "Line\nbreak", "Nul\0byte"] {
            try rejects(.invalidName) {
                _ = try EpiczExportPreset(name: name, format: .jpeg, quality: 80, options: ExportOptions())
            }
        }
        try rejects(.invalidName) { try store.rename(named: valid.name, to: " ") }
        try rejects(.invalidName) { _ = try store.preset(named: "") }
        try rejects(.invalidName) { try store.delete(named: "\n") }
        for quality in [-1.0, 101.0, Double.nan] {
            try rejects(.invalidSettings) {
                _ = try EpiczExportPreset(name: "Bad", format: .jpeg, quality: quality, options: ExportOptions())
            }
        }
        for options in [ExportOptions(maxLongEdge: 0), ExportOptions(maxBytes: -1)] {
            try rejects(.invalidSettings) {
                _ = try EpiczExportPreset(name: "Bad", format: .jpeg, quality: 80, options: options)
            }
        }
        try expect(store.list() == [valid], "invalid names or settings affected the valid preset")
    }

    private static func qualityRange(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        for quality in [1.0, 20.0, 39.99, 100.01, .infinity] {
            try rejects(.invalidSettings) {
                _ = try EpiczExportPreset(name: "Proof", format: .jpeg, quality: quality, options: ExportOptions())
            }
        }
        for quality in [40.0, 83.5, 100.0] {
            try store.save(EpiczExportPreset(name: "Quality \(quality)", format: .jpeg, quality: quality, options: ExportOptions()))
        }
        try expect(store.list().map(\.quality) == [40, 83.5, 100], "valid slider settings did not round-trip")
        try rejectsStoredFields(in: store, [
            (["quality"], 1),
            (["quality"], 20),
        ])
    }

    private static func lutTokenValidation(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let selection = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Client.cube", intensity: 0.75)
        let token = "epicz-lut:v1:\(selection.assetID.uuidString.lowercased()):0.750"
        try rejects(.invalidSettings) {
            _ = try EpiczExportPreset(name: "None", format: .jpeg, quality: 85, options: ExportOptions(effect: token))
        }
        let invalidTokens = [
            "epicz-lut:v1:\(UUID()):0.75",
            "epicz-lut:v1:\(selection.assetID):0.25",
            "epicz-lut:v1:\(selection.assetID):nan",
            "epicz-lut:v2:\(selection.assetID):0.75",
            "epicz-lut:v1:\(selection.assetID):0.75:",
        ]
        for invalid in invalidTokens {
            try rejects(.invalidSettings) {
                _ = try EpiczExportPreset(name: "Bad LUT", format: .jpeg, quality: 85,
                                          options: ExportOptions(effect: invalid), lut: selection)
            }
        }
        let matched = try EpiczExportPreset(name: "Matched", format: .jpeg, quality: 85,
                                            options: ExportOptions(effect: token), lut: selection)
        try store.save(matched)
        try expect(store.preset(named: "Matched") == matched, "matching LUT selection failed to round-trip")
        try rejectsStoredFields(in: store, [
            (["lut"], nil),
            (["lut", "intensity"], 0.9),
            (["options", "effect"], invalidTokens[0]),
        ])
    }

    private static func corruptStorage(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let valid = try EpiczExportPreset(name: "Proof", format: .jpeg, quality: 80, options: ExportOptions())
        try store.save(valid)
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        guard let entry = (file?["presets"] as? [[String: Any]])?.first else {
            throw Failure(description: "missing version 1 entry")
        }
        let invalidEntries: [[[String: Any]]] = [
            [entry.filter { $0.key != "name" }],
            [entry.merging(["name": "\n"]) { _, new in new }],
            [entry, entry.merging(["name": "PROOF"]) { _, new in new }],
            [entry.merging(["format": "public.unknown"]) { _, new in new }],
        ]
        let malformed = try invalidEntries.map { try JSONSerialization.data(withJSONObject: ["version": 1, "presets": $0]) }
        for data in [Data("{\"version\":1,\"presets\":[".utf8)] + malformed {
            try data.write(to: store.fileURL)
            try rejects(.corruptStore) { _ = try store.list() }
            try rejects(.corruptStore) { try store.save(valid) }
            try expect(Data(contentsOf: store.fileURL) == data, "a mutation replaced a corrupt file")
        }
        let future = Data(#"{"version":99,"newSchema":true}"#.utf8)
        try future.write(to: store.fileURL)
        try rejects(.unsupportedVersion(99)) { _ = try store.list() }
        try rejects(.unsupportedVersion(99)) { try store.save(valid) }
        try expect(Data(contentsOf: store.fileURL) == future, "a mutation replaced a future-version file")
    }

    private static func borderValidation(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let border = BorderSpec(w: 20_000, h: 64, pixels: true, fill: .custom, rgb: 0,
                                equalPercent: 0, fitPercent: 20, edge: 64, customEdge: true)
        try store.save(EpiczExportPreset(name: "Border", format: .jpeg, quality: 85, options: ExportOptions(border: border)))
        let loaded = try store.preset(named: "Border").options.border
        try expect(loaded == border && loaded?.summary.hasSuffix("20%") == true, "valid boundary border did not round-trip")
        try rejectsStoredFields(in: store, [
            (["options", "border", "fitPercent"], 1e100),
            (["options", "border", "equalPercent"], -1),
            (["options", "border", "fitPercent"], 20.1),
            (["options", "border", "fitPercent"], "20"),
            (["options", "border", "w"], 20_001),
            (["options", "border", "h"], 0),
            (["options", "border", "h"], 63),
            (["options", "border", "pixels"], false),
            (["options", "border", "rgb"], 0x1000000),
            (["options", "border", "fill"], 999),
            (["options", "border", "edge"], 63),
            (["options", "border", "showExif"], nil),
        ])
    }

    private static func watermarkValidation(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        var style = WatermarkStyle()
        style.name = "Proof"
        style.kind = .image
        style.imageFile = "logo.png"
        style.angle = 180
        style.size = WatermarkStyle.sizeRange.upperBound
        style.spacing = WatermarkStyle.spacingRange.upperBound
        style.margin = WatermarkStyle.marginRange.upperBound
        style.opacity = 0
        style.customColor = [0, 0.5, 1]
        let job = WatermarkJob(style: style, text: "Proof {index}")
        try store.save(EpiczExportPreset(name: "Watermark", format: .jpeg, quality: 85, options: ExportOptions(watermark: job)))
        try expect(store.preset(named: "Watermark").options.watermark == job, "valid boundary watermark did not round-trip")
        try rejectsStoredFields(in: store, [
            (["options", "watermark", "style", "opacity"], 1.01),
            (["options", "watermark", "style", "angle"], 181),
            (["options", "watermark", "style", "spacing"], 6.01),
            (["options", "watermark", "style", "margin"], -0.01),
            (["options", "watermark", "style", "size"], 0),
            (["options", "watermark", "style", "customColor"], [0.2, 0.5]),
            (["options", "watermark", "style", "customColor"], [0.2, 0.5, 1.1]),
            (["options", "watermark", "style", "id"], "missing-uuid"),
            (["options", "watermark", "style", "layout"], "unknown"),
            (["options", "watermark", "style", "imageFile"], true),
            (["options", "watermark", "style", "bold"], nil),
            (["options", "watermark", "text"], 123),
            (["options", "watermark", "style"], nil),
        ])
    }

    private static func rejectsStoredFields(
        in store: EpiczExportPresetStore,
        _ cases: [(path: [String], value: Any?)]
    ) throws {
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        let valid = try store.list()[0]
        guard var document = original, var entries = document["presets"] as? [[String: Any]],
              let entry = entries.first else { throw Failure(description: "missing fixture") }
        for (path, value) in cases {
            entries[0] = try setting(value, at: path[...], in: entry)
            document["presets"] = entries
            let data = try JSONSerialization.data(withJSONObject: document)
            try data.write(to: store.fileURL)
            do {
                try rejects(.corruptStore) { _ = try store.list() }
                try rejects(.corruptStore) { try store.save(valid, replacingExisting: true) }
                try expect(Data(contentsOf: store.fileURL) == data, "a mutation replaced invalid stored fields")
            } catch {
                throw Failure(description: "\(path.joined(separator: ".")): \(error)")
            }
        }
    }

    private static func setting(_ value: Any?, at path: ArraySlice<String>, in source: [String: Any]) throws -> [String: Any] {
        guard let key = path.first else { throw Failure(description: "empty fixture path") }
        var result = source
        if path.count == 1 {
            result[key] = value
        } else {
            guard let nested = source[key] as? [String: Any] else { throw Failure(description: "missing fixture key \(key)") }
            result[key] = try setting(value, at: path.dropFirst(), in: nested)
        }
        return result
    }

    private static func failedWrite(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let valid = try EpiczExportPreset(name: "Proof", format: .jpeg, quality: 80, options: ExportOptions())
        try store.save(valid)
        let original = try Data(contentsOf: store.fileURL)
        var badStyle = WatermarkStyle()
        badStyle.size = .infinity
        for options in [ExportOptions(border: BorderSpec(equalPercent: .nan)),
                        ExportOptions(border: BorderSpec(w: 1, h: 101)),
                        ExportOptions(watermark: WatermarkJob(style: badStyle))] {
            try rejects(.invalidSettings) {
                let invalid = try EpiczExportPreset(name: "Proof", format: .heic, quality: 90, options: options)
                try store.save(invalid, replacingExisting: true)
            }
        }
        try expect(Data(contentsOf: store.fileURL) == original, "rejected settings changed the stored data")
        try expect(store.list() == [valid], "rejected settings changed the loaded preset")
    }

    private static func concurrentWrites(in directory: URL) throws {
        DispatchQueue.concurrentPerform(iterations: 16) { index in
            let store = EpiczExportPresetStore(directory: directory)
            let preset = try? EpiczExportPreset(name: "Proof \(index)", format: .jpeg, quality: 85, options: ExportOptions())
            if let preset { try? store.save(preset) }
        }
        let names = try EpiczExportPresetStore(directory: directory).list().map(\.name)
        try expect(Set(names) == Set((0..<16).map { "Proof \($0)" }), "concurrent updates were lost")
    }

    private static func missingLUT(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory.appendingPathComponent("exports"))
        let selection = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Missing.cube", intensity: 0.75)
        try store.save(EpiczExportPreset(name: "Client", format: .jpeg, quality: 85,
                                         options: ExportOptions(effect: "old-token"), lut: selection))
        let reloaded = try store.preset(named: "Client")
        let luts = directory.appendingPathComponent("luts")
        try FileManager.default.createDirectory(at: luts, withIntermediateDirectories: true)
        let asset = luts.appendingPathComponent(selection.assetID.uuidString).appendingPathExtension("cube")
        func resolve(_ lut: EpiczExportPreset.LUT) throws -> String {
            try expect(lut == selection, "resolver lost the selection")
            return try String(contentsOf: asset, encoding: .utf8)
        }
        do {
            _ = try reloaded.resolvedOptions(resolve)
            throw Failure(description: "missing LUT was silently omitted")
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {}
        try expect(store.preset(named: "Client") == reloaded, "failed resolution changed saved settings")
        try Data("replacement-token".utf8).write(to: asset)
        let replacement = try reloaded.resolvedOptions(resolve)
        try expect(replacement == ExportOptions(effect: "replacement-token"), "resolution changed other export settings")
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
