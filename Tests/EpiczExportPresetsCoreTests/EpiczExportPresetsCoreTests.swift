import EpiczExportPresetsCore
import Foundation
import XCTest

final class EpiczExportPresetsCoreTests: XCTestCase {
    private func makeStore() throws -> ExportPresetFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epicz-export-presets-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        return ExportPresetFile(directory: directory)
    }

    func testReadsAndRewritesVersionOneDocument() throws {
        let store = try makeStore()
        let legacy = Data(#"""
        {
          "version": 1,
          "presets": [
            {
              "name": "  客户交付  ", "format": "public.heic", "quality": 83.5,
              "options": {
                "keepMetadata": false, "stripGPS": true, "stripSerial": true,
                "maxLongEdge": 1920, "maxBytes": 9007199254740993, "toSRGB": true,
                "effect": "epicz-lut:v1:01a9d3e5-0000-4000-8000-00000000000a:0.625",
                "border": {
                  "w": 1200, "h": 800, "pixels": true, "fill": 3, "rgb": 2109504,
                  "equalPercent": 8, "fitPercent": 12, "edge": 1600, "customEdge": true, "showExif": true
                },
                "watermark": {
                  "style": {
                    "id": "01A9D3E5-0000-4000-8000-00000000000B", "name": "", "builtIn": "proof",
                    "kind": "image", "text": "Saved text", "imageFile": "managed-logo.png", "layout": "single",
                    "angle": -22, "spacing": 2, "anchor": "topLeft", "margin": 0.02, "size": 0.15,
                    "opacity": 0.6, "tint": "custom", "customColor": [0.2, 0.4, 0.6], "edge": "outline", "bold": true
                  },
                  "text": "  Saved text  "
                }
              },
              "lut": {"assetID": "01A9D3E5-0000-4000-8000-00000000000A", "assetName": "Portrait.cube", "intensity": 0.625}
            },
            {
              "name": "Default", "format": "public.jpeg", "quality": 100,
              "options": {"keepMetadata": true, "stripGPS": false, "stripSerial": false, "toSRGB": false}
            }
          ]
        }
        """#.utf8)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try legacy.write(to: store.fileURL)

        let original = try store.list()
        XCTAssertEqual(original.map(\.name), ["客户交付", "Default"])
        let preset = try store.preset(named: "客户交付")
        XCTAssertEqual(preset.format, .heic)
        XCTAssertEqual(preset.format.filenameExtension, "heic")
        XCTAssertEqual(preset.quality, 83.5)
        XCTAssertEqual(preset.options.maxBytes, 9_007_199_254_740_993)
        XCTAssertEqual(preset.options.border?.fill, .custom)
        XCTAssertEqual(preset.options.border?.rgb, 0x203040)
        XCTAssertEqual(preset.options.watermark?.style.name, "")
        XCTAssertEqual(preset.options.watermark?.text, "  Saved text  ")
        XCTAssertEqual(preset.lut?.assetName, "Portrait.cube")
        XCTAssertEqual(preset.lut?.intensity, 0.625)
        XCTAssertEqual(original.last?.options, ExportPresetRecord.Options())
        XCTAssertNil(original.last?.lut)

        try store.rename(named: preset.name, to: "Proof")
        let reopened = try ExportPresetFile(directory: store.directory).list()
        XCTAssertEqual(reopened, [try ExportPresetRecord(name: "Proof", format: preset.format, quality: preset.quality,
                                                         options: preset.options, lut: preset.lut), original[1]])
        let written = try jsonDocument(at: store.fileURL)
        let entries = try XCTUnwrap(written["presets"] as? [[String: Any]])
        var expected = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        var expectedEntries = try XCTUnwrap(expected["presets"] as? [[String: Any]])
        expectedEntries[0]["name"] = "Proof"
        expected["presets"] = expectedEntries
        XCTAssertEqual(written as NSDictionary, expected as NSDictionary)
        XCTAssertEqual(Set(entries[0].keys), ["name", "format", "quality", "options", "lut"])
    }

    func testCreateFindReplaceRenameAndDeleteAcrossStoreInstances() throws {
        let first = try makeStore()
        let second = ExportPresetFile(directory: first.directory)
        XCTAssertTrue(try first.list().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directory.path))
        let proof = try ExportPresetRecord(name: " Proofs ", format: .jpeg, quality: 88, options: .init(effect: "opaque"))
        let archive = try ExportPresetRecord(name: "Archive", format: .png, quality: 91, options: .init())
        try first.save(proof)
        try second.save(archive)
        XCTAssertEqual(try first.list(), [proof, archive])
        XCTAssertEqual(try first.preset(named: " proofs "), proof)
        let duplicate = try ExportPresetRecord(name: "PROOFS", format: .jpeg, quality: 50, options: .init())
        assertRejects(.duplicateName("PROOFS"), try second.save(duplicate))
        assertRejects(.duplicateName("archive"), try second.rename(named: "Proofs", to: "archive"))
        try second.rename(named: "proofs", to: "PROOFS")
        XCTAssertEqual(try first.list().map(\.name), ["PROOFS", "Archive"])
        try second.rename(named: "PROOFS", to: " Delivery ")
        let renamed = try first.preset(named: "delivery")
        XCTAssertEqual(renamed, try ExportPresetRecord(name: "Delivery", format: .jpeg, quality: 88, options: proof.options))
        let updated = try ExportPresetRecord(name: renamed.name, format: .heic, quality: 92, options: .init())
        try second.save(updated, replacingExisting: true)
        XCTAssertEqual(try first.list(), [updated, archive])
        assertRejects(.missingName("Proofs"), try first.preset(named: "Proofs"))
        try second.delete(named: " DELIVERY ")
        XCTAssertEqual(try first.list(), [archive])
        assertRejects(.missingName("Delivery"), try first.delete(named: "Delivery"))
        assertRejects(.missingName("Delivery"), try first.rename(named: "Delivery", to: "New"))
        assertRejects(.missingName("Delivery"), try first.save(updated, replacingExisting: true))
    }

    func testInvalidNamesAndSettingsKeepTheLastUsableFile() throws {
        let store = try makeStore()
        let valid = try ExportPresetRecord(name: "Proof", format: .jpeg, quality: 80, options: .init())
        try store.save(valid)
        let original = try Data(contentsOf: store.fileURL)
        for name in ["", "　 \t\n", "Line\nbreak", "Nul\0byte"] {
            assertRejects(.invalidName, try ExportPresetRecord(name: name, format: .jpeg, quality: 80, options: .init()), name)
        }
        assertRejects(.invalidName, try store.rename(named: valid.name, to: " "))
        assertRejects(.invalidName, try store.preset(named: ""))
        assertRejects(.invalidName, try store.delete(named: "\n"))

        var badStyle = WatermarkStyle()
        badStyle.size = .infinity
        let invalidOptions: [ExportPresetRecord.Options] = [
            .init(maxLongEdge: 0), .init(maxBytes: -1), .init(border: BorderSpec(equalPercent: .nan)),
            .init(border: BorderSpec(w: 1, h: 101)), .init(watermark: .init(style: badStyle)),
        ]
        for options in invalidOptions {
            assertRejects(.invalidSettings, try store.save(
                ExportPresetRecord(name: "Proof", format: .heic, quality: 90, options: options), replacingExisting: true))
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
        XCTAssertEqual(try store.list(), [valid])
    }

    func testQualityMatchesTheExportSliders() throws {
        let store = try makeStore()
        for quality in [-1.0, 1.0, 20.0, 39.99, 100.01, 101.0, .infinity, .nan] {
            assertRejects(.invalidSettings, try ExportPresetRecord(name: "Proof", format: .jpeg, quality: quality, options: .init()),
                          "quality \(quality)")
        }
        let valid = try [40.0, 83.5, 100.0].map { quality in
            try ExportPresetRecord(name: "Quality \(quality)", format: .jpeg, quality: quality, options: .init())
        }
        for preset in valid { try store.save(preset) }
        XCTAssertEqual(try store.list().map(\.quality), [40, 83.5, 100])
        try assertRejectsStoredFields(in: store, [(["quality"], 1), (["quality"], 20)])
    }

    func testLUTTokensRequireMatchingAssetAndIntensity() throws {
        let store = try makeStore()
        let selection = ExportPresetRecord.LUT(assetID: UUID(), assetName: "Client.cube", intensity: 0.75)
        let token = "epicz-lut:v1:\(selection.assetID.uuidString.lowercased()):0.750"
        assertRejects(.invalidSettings, try ExportPresetRecord(name: "None", format: .jpeg, quality: 85,
                                                               options: .init(effect: token)))
        let invalidTokens = [
            "epicz-lut:v1:\(UUID()):0.75",
            "epicz-lut:v1:\(selection.assetID):0.25",
            "epicz-lut:v1:\(selection.assetID):nan",
            "epicz-lut:v2:\(selection.assetID):0.75",
            "epicz-lut:v1:\(selection.assetID):0.75:",
        ]
        for invalid in invalidTokens {
            assertRejects(.invalidSettings, try ExportPresetRecord(name: "Bad LUT", format: .jpeg, quality: 85,
                                                                   options: .init(effect: invalid), lut: selection), invalid)
        }
        for intensity in [-0.01, 1.01, .infinity, .nan] {
            let invalid = ExportPresetRecord.LUT(assetID: selection.assetID, assetName: selection.assetName, intensity: intensity)
            assertRejects(.invalidSettings, try ExportPresetRecord(name: "Bad LUT", format: .jpeg, quality: 85,
                                                                   options: .init(), lut: invalid), "intensity \(intensity)")
        }
        let matched = try ExportPresetRecord(name: "Matched", format: .jpeg, quality: 85, options: .init(effect: token), lut: selection)
        try store.save(matched)
        XCTAssertEqual(try store.preset(named: "Matched"), matched)
        try assertRejectsStoredFields(in: store, [
            (["lut"], nil),
            (["lut", "intensity"], 0.9),
            (["options", "effect"], invalidTokens[0]),
        ])
    }

    func testCorruptAndUnsupportedDocumentsRemainOnDisk() throws {
        let store = try makeStore()
        let valid = try ExportPresetRecord(name: "Proof", format: .jpeg, quality: 80, options: .init())
        try store.save(valid)
        let document = try jsonDocument(at: store.fileURL)
        let entries = try XCTUnwrap(document["presets"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first)
        let invalidEntries = [
            [entry.filter { $0.key != "name" }],
            [entry.merging(["name": "\n"]) { _, new in new }],
            [entry, entry.merging(["name": "PROOF"]) { _, new in new }],
            [entry.merging(["format": "public.unknown"]) { _, new in new }],
        ]
        let malformed = try invalidEntries.map { try JSONSerialization.data(withJSONObject: ["version": 1, "presets": $0]) }
        for data in [Data(#"{"version":1,"presets":["#.utf8)] + malformed {
            try assertPreserved(data, in: store, saving: valid, error: .corruptStore)
        }
        let future = Data(#"{"version":99,"newSchema":true}"#.utf8)
        try assertPreserved(future, in: store, saving: valid, error: .unsupportedVersion(99))
    }

    func testBorderValidationRejectsMissingAndMalformedFields() throws {
        let store = try makeStore()
        let border = BorderSpec(w: 20_000, h: 64, pixels: true, fill: .custom, rgb: 0,
                                equalPercent: 0, fitPercent: 20, edge: 64, customEdge: true)
        try store.save(ExportPresetRecord(name: "Border", format: .jpeg, quality: 85, options: .init(border: border)))
        XCTAssertEqual(try store.preset(named: "Border").options.border, border)
        try assertRejectsStoredFields(in: store, [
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

    func testWatermarkValidationRejectsMissingAndMalformedFields() throws {
        let store = try makeStore()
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
        let job = ExportPresetRecord.Watermark(style: style, text: "Proof {index}")
        try store.save(ExportPresetRecord(name: "Watermark", format: .jpeg, quality: 85, options: .init(watermark: job)))
        XCTAssertEqual(try store.preset(named: "Watermark").options.watermark, job)
        try assertRejectsStoredFields(in: store, [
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

    func testConcurrentStoreInstancesKeepEveryWrite() throws {
        let store = try makeStore()
        let presets = try (0..<16).map { index in
            try ExportPresetRecord(name: "Proof \(index)", format: .jpeg, quality: 85, options: .init())
        }
        DispatchQueue.concurrentPerform(iterations: presets.count) { index in
            do {
                try ExportPresetFile(directory: store.directory).save(presets[index])
            } catch {
                XCTFail("Could not save \(presets[index].name): \(error)")
            }
        }
        let loaded = try store.list()
        XCTAssertEqual(Set(loaded.map(\.name)), Set(presets.map(\.name)))
    }

    func testLUTResolutionPropagatesErrorsAndChangesOnlyEffect() throws {
        let store = try makeStore()
        let lut = ExportPresetRecord.LUT(assetID: UUID(), assetName: "Missing.cube", intensity: 0.75)
        let options = ExportPresetRecord.Options(keepMetadata: false, maxLongEdge: 1920, effect: "old-token")
        let preset = try ExportPresetRecord(name: "Client", format: .jpeg, quality: 85, options: options, lut: lut)
        try store.save(preset)
        let loaded = try store.preset(named: "Client")
        let original = try Data(contentsOf: store.fileURL)
        let asset = store.directory.appendingPathComponent("\(lut.assetID.uuidString).cube")
        func resolve(_ selection: ExportPresetRecord.LUT) throws -> String {
            XCTAssertEqual(selection, lut)
            return try String(contentsOf: asset, encoding: .utf8)
        }
        XCTAssertThrowsError(try loaded.resolvedOptions(resolve)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
        try Data("replacement-token".utf8).write(to: asset)
        var expectedOptions = options
        expectedOptions.effect = "replacement-token"
        XCTAssertEqual(try loaded.resolvedOptions(resolve), expectedOptions)
        XCTAssertEqual(try store.preset(named: "Client"), preset)
    }

    func testOpaqueEffectWithoutLUTCarriesThroughResolution() throws {
        let store = try makeStore()
        let options = ExportPresetRecord.Options(effect: "existing-effect")
        try store.save(ExportPresetRecord(name: "Built-in effect", format: .jpeg, quality: 100, options: options))
        let preset = try store.preset(named: "Built-in effect")
        XCTAssertEqual(preset.resolvedOptions { _ in
            XCTFail("a preset without a LUT invoked the resolver")
            return "unexpected"
        }, options)
    }

    private func assertRejects<T>(_ expected: EpiczExportPresetError, _ action: @autoclosure () throws -> T,
                                  _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), message, file: file, line: line) { error in
            XCTAssertEqual(error as? EpiczExportPresetError, expected, message, file: file, line: line)
        }
    }

    private func assertPreserved(_ data: Data, in store: ExportPresetFile, saving preset: ExportPresetRecord,
                                 error: EpiczExportPresetError, _ message: String = "",
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        try data.write(to: store.fileURL)
        assertRejects(error, try store.list(), message, file: file, line: line)
        assertRejects(error, try store.save(preset, replacingExisting: true), message, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), data, message, file: file, line: line)
    }

    private func assertRejectsStoredFields(in store: ExportPresetFile, _ cases: [(path: [String], value: Any?)],
                                           file: StaticString = #filePath, line: UInt = #line) throws {
        var document = try jsonDocument(at: store.fileURL)
        var entries = try XCTUnwrap(document["presets"] as? [[String: Any]])
        let entry = try XCTUnwrap(entries.first)
        let preset = try XCTUnwrap(store.list().first)
        for (path, value) in cases {
            entries[0] = try setting(value, at: path[...], in: entry)
            document["presets"] = entries
            let data = try JSONSerialization.data(withJSONObject: document)
            try assertPreserved(data, in: store, saving: preset, error: .corruptStore, path.joined(separator: "."),
                                file: file, line: line)
        }
    }

    private func setting(_ value: Any?, at path: ArraySlice<String>, in source: [String: Any]) throws -> [String: Any] {
        let key = try XCTUnwrap(path.first)
        var result = source
        if path.count == 1 {
            result[key] = value
        } else {
            let nested = try XCTUnwrap(source[key] as? [String: Any])
            result[key] = try setting(value, at: path.dropFirst(), in: nested)
        }
        return result
    }

    private func jsonDocument(at url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
}
