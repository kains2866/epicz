#if DEBUG
import AppKit

enum EpiczExportPresetUISelfTest {
    private struct Failure: Error {
        let message: String
    }

    static func run(in directory: URL) -> Int32 {
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let checks: [(String, () throws -> Void)] = [
            ("options apply in place and propagate edits", applyOptions),
            ("applied watermark survives library updates and deletion", { try frozenWatermark(in: workspace) }),
            ("single and batch menus share presets and preserve destination", { try workflow(in: workspace) }),
            ("quality-only JPEG preset converts an existing JPEG", { try batchQualityPreset(.jpeg, in: workspace) }),
            ("quality-only HEIC preset converts an existing HEIC", { try batchQualityPreset(.heic, in: workspace) }),
            ("quality-only PNG preset still skips an existing PNG", { try batchQualityPreset(.png, in: workspace) }),
            ("manually changing format clears preset-only batch recompression", { try batchPresetFormatChange(in: workspace) }),
            ("batch skip notice follows LUT, watermark, and border edits", { try batchEffectNotice(in: workspace) }),
            ("legacy out-of-range quality is rejected in both panels", { try invalidQuality(in: workspace) }),
            ("unpaired LUT tokens are rejected before applying", { try unpairedLUT(in: workspace) }),
            ("None clears a stale LUT effect", { try clearStaleLUT(in: workspace) }),
            ("LUT None preserves a non-LUT effect", { try preserveNonLUTEffect(in: workspace) }),
            ("unavailable LUT keeps both panels unchanged and explains why", { try missingAsset(in: workspace) }),
            ("a failed first manual LUT choice blocks single and batch confirmation", { try firstManualLUTFailure(in: workspace) }),
            ("65-point LUT validation stays off main and drops cancelled selections", { try cancelValidation(in: workspace) }),
            ("single and batch confirmation wait for LUT validation", { try waitForValidationBeforeConfirming(in: workspace) }),
            ("editing during LUT validation requires a new selection before export", { try editDuringValidation(in: workspace) }),
            ("both panels can retry only the LUT from an interrupted export preset", { try retryPresetLUTAfterEdit(in: workspace) }),
            ("single Save blocks an unavailable inherited LUT until explicitly cleared", { try unavailableInheritedLUTForSingle(in: workspace) }),
            ("batch Start blocks an unavailable inherited LUT until explicitly cleared", { try unavailableInheritedLUTForBatch(in: workspace) }),
            ("both panels confirm with the inherited LUT after validation", { try availableInheritedLUT(in: workspace) }),
            ("both panels can retry an interrupted inherited LUT and keep edits", { try retryInheritedLUTAfterEdit(in: workspace) }),
            ("single save rejects a checked size limit that overflows", { try singleSizeLimit(in: workspace) }),
            ("batch Start rejects overflow and exports after correction", { try batchSizeLimit(in: workspace) }),
            ("single export reports a LUT that vanished", { try lostLUT(in: workspace) }),
            ("token recognizes only valid LUT effects", tokenRoundTrip),
        ]
        var failures = 0
        for (name, check) in checks {
            do {
                try check()
                print("EXPORTPRESETUITEST ok \(name)")
            } catch let error as Failure {
                failures += 1
                print("EXPORTPRESETUITEST FAIL \(name): \(error.message)")
            } catch {
                failures += 1
                print("EXPORTPRESETUITEST FAIL \(name): \(error)")
            }
        }
        print("EXPORTPRESETUITEST summary \(checks.count) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }

    private static let presetLabel = L10n.t("exp.preset.menu", "导出预设")
    private static let lutLabel = L10n.t("exp.preset.lut", "LUT")
    private static let applyTitle = L10n.t("exp.preset.apply", "应用")
    private static let nameLabel = L10n.t("exp.preset.name", "预设名称")

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(message: message) }
    }

    private static func require<Value>(_ value: Value?, _ message: String) throws -> Value {
        guard let value else { throw Failure(message: message) }
        return value
    }

    private static func testOptions() -> ExportOptions {
        var style = WatermarkStyle()
        style.id = UUID()
        style.name = "Synthetic proof"
        style.text = "Proof"
        let watermark = WatermarkJob(style: style, text: "Client proof\n{index}")
        let border = BorderSpec(w: 1200, h: 800, pixels: true, fill: .custom, rgb: 0x203040,
                                equalPercent: 8, fitPercent: 12, edge: 1600, customEdge: true, showExif: true)
        return ExportOptions(keepMetadata: true, stripGPS: true, maxLongEdge: 1920, maxBytes: 824_000,
                             toSRGB: true, watermark: watermark, border: border, stripSerial: true)
    }

    private static func applyOptions() throws {
        let view = ExportOptionsView(options: ExportOptions())
        var changes = 0
        var layouts = 0
        view.onChange = { changes += 1 }
        view.onLayout = { layouts += 1 }
        let expected = testOptions()
        view.apply(expected)
        try expect(view.options == expected && changes == 1 && layouts == 1, "initial snapshot or callbacks differ")
        let row = view.watermarkRow
        view.apply(expected)
        try expect(view.watermarkRow === row && view.options == expected && changes == 2 && layouts == 1,
                   "reapplying an identical style replaced the row or lost a callback")
        row.field.debugType("Edited after apply")
        try expect(view.options.watermark?.text == "Edited after apply" && changes == 3, "text editor stopped forwarding changes")
        view.apply(ExportOptions())
        try expect(view.options == ExportOptions() && view.watermarkRow === row && changes == 4 && layouts == 2,
                   "clearing left watermark, border, limit, or metadata settings")
        let small = ExportOptions(maxLongEdge: 32, maxBytes: 1)
        view.apply(small)
        try expect(view.options == small && changes == 5, "programmatic limits were rounded or clamped")
    }

    private static func frozenWatermark(in directory: URL) throws {
        let originalStore = WatermarkStore.shared
        let store = WatermarkStore(directory: directory.appendingPathComponent("watermark-library"))
        WatermarkStore.shared = store
        defer { WatermarkStore.shared = originalStore }
        let expected = testOptions()
        let frozen = try require(expected.watermark, "test watermark not available")
        try expect(store.add(frozen.style), "could not add fixture watermark")
        let view = ExportOptionsView(options: ExportOptions())
        let row = view.watermarkRow
        view.apply(expected)
        var edited = frozen.style
        edited.name = "Renamed in library"
        edited.opacity = 0.13
        store.update(edited)
        try expect(view.options.watermark == frozen, "library edit replaced the applied watermark")
        row.field.debugType("Typed since apply")
        let typed = WatermarkJob(style: frozen.style, text: "Typed since apply")
        store.remove(id: edited.id)
        try expect(view.watermarkRow === row && view.options.watermark == typed
                   && row.popup.titleOfSelectedItem == frozen.style.displayName,
                   "library deletion changed the row, label, or edited frozen watermark")
        let live = try require(store.addNew(), "could not add a live watermark")
        row.debugSelect(try require(store.index(of: live.id), "live watermark is missing") + 1)
        store.remove(id: live.id)
        try expect(view.options.watermark == nil, "an explicitly selected library style stopped following the library")
    }

    private static func workflow(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let lutStore = EpiczLUTStore(rootDirectory: directory.appendingPathComponent("LUTs"))
        let source = directory.appendingPathComponent("photo.jpg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cube = directory.appendingPathComponent("Identity.cube")
        var lines = ["TITLE \"Identity\"", "LUT_3D_SIZE 17"]
        for blue in 0...16 {
            for green in 0...16 {
                for red in 0...16 {
                    lines.append("\(Double(red) / 16) \(Double(green) / 16) \(Double(blue) / 16)")
                }
            }
        }
        try lines.joined(separator: "\n").write(to: cube, atomically: true, encoding: .utf8)
        let imported = try lutStore.importCube(from: cube)
        _ = try lutStore.savePreset(named: "Studio LUT", lut: imported.asset, intensity: 0.625)
        let lookup = EpiczExportPreset.LUT(assetID: imported.asset.id, assetName: imported.asset.name, intensity: 0.625)

        var changes = 0
        let single = ExportAccessory(formats: ["HEIC", "JPEG", "PNG"], formatIndex: 0, quality: 83.5,
                                     presetStore: store, lutStore: { lutStore }) { changes += 1 }
        let batch = BatchAccessory(source: source, formatIndex: 0, quality: 85, mode: .export,
                                   presetStore: store, lutStore: { lutStore })
        let chosen = directory.appendingPathComponent("User-confirmed destination")
        batch.debugChoose(chosen)
        let settings = testOptions()
        single.options.apply(settings)
        let lookupMenu = try openMenu(in: single.view, label: lutLabel)
        try perform("Studio LUT", in: lookupMenu)
        try waitFor("saved LUT did not finish validation") { single.options.selectedLUT == lookup }
        try expect(single.options.selectedLUT == lookup && single.options.options.effect == EpiczExportLUTToken.encode(lookup),
                   "selecting a saved LUT did not produce its render token")
        try expect(changes == 2, "single export did not receive one change per update")

        let singleMenu = try openMenu(in: single.view, label: presetLabel)
        try withPrompt(reply: .alertFirstButtonReturn, text: "Client proof") {
            try perform(L10n.t("exp.preset.save", "保存当前设置…"), in: singleMenu)
        }
        let saved = try store.preset(named: "Client proof")
        try expect(saved.format == .heic && saved.quality == 83.5 && saved.options == settings && saved.lut == lookup,
                   "the Save menu did not serialize the controls")
        try withPrompt(reply: .alertFirstButtonReturn, text: "Client proof", followUp: "Client proof") {
            try perform(L10n.t("exp.preset.save", "保存当前设置…"), in: singleMenu)
        }
        try expect(try store.list().count == 1, "duplicate name changed the preset store")

        let batchMenu = try openMenu(in: batch.view, label: presetLabel)
        let batchOptions = batch.options
        let savedActions = try submenu("Client proof", in: batchMenu)
        let shortcut = try require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
            timestamp: 0, windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
            isARepeat: false, keyCode: 18), "missing preset shortcut")
        try expect(savedActions.item(withTitle: applyTitle)?.keyEquivalent == "1" && batch.view.performKeyEquivalent(with: shortcut),
                   "first preset must apply from the export panel with Command-Option-1")
        try waitFor("batch preset did not finish validation") { batch.options.selectedLUT == lookup }
        var resolved = settings
        resolved.effect = EpiczExportLUTToken.encode(lookup)
        try expect(batch.options === batchOptions && batch.settings.uti == saved.format.rawValue
                   && batch.settings.quality == 83.5 && batch.settings.options == resolved,
                   "batch did not apply the single panel's snapshot")
        try expect(batch.settings.outDir == chosen && batch.userChose, "applying changed the confirmed destination")

        try withPrompt(reply: .alertFirstButtonReturn, text: "Renamed proof") {
            try perform(L10n.t("exp.preset.rename", "重命名…"), in: savedActions)
        }
        try expect(try store.list().map(\.name) == ["Renamed proof"], "rename was not persisted")
        let renamed = try submenu("Renamed proof", in: openMenu(in: single.view, label: presetLabel))
        single.popup.selectItem(at: 2)
        single.slider.doubleValue = 55
        single.options.apply(ExportOptions())
        let singleOptions = single.options
        let changeCount = changes
        try perform(applyTitle, in: renamed)
        try waitFor("single preset did not finish validation") { single.options.selectedLUT == lookup }
        try expect(changes == changeCount + 1 && single.options === singleOptions && single.popup.indexOfSelectedItem == 0
                   && single.slider.doubleValue == 83.5 && single.options.options == resolved
                   && single.qualityLabel.stringValue == L10n.f("exp.quality", "质量 %d", 83),
                   "single panel did not restore controls and notify its caller")
        let deleteTitle = L10n.t("exp.preset.delete", "删除…")
        try withPrompt(reply: .alertFirstButtonReturn) { try perform(deleteTitle, in: renamed) }
        try expect(try store.list().count == 1, "cancelling deletion changed the store")
        try withPrompt(reply: .alertSecondButtonReturn) { try perform(deleteTitle, in: renamed) }
        try expect(try store.list().isEmpty && batch.settings.outDir == chosen, "delete did not remove only the preset")

        let png = try EpiczExportPreset(name: "PNG", format: .png, quality: 40, options: ExportOptions())
        try store.save(png)
        try perform(applyTitle, in: submenu("PNG", in: openMenu(in: batch.view, label: presetLabel)))
        try expect(batch.settings.uti == png.format.rawValue && batch.settings.quality == 40 && !batch.slider.isEnabled
                   && batch.options.isPNG && batch.settings.options == ExportOptions() && batch.settings.outDir == chosen,
                   "PNG format did not reset options, respect quality, or keep the confirmed destination")

        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            for panel in [single.view, batch.view] {
                panel.appearance = NSAppearance(named: theme)
                panel.layoutSubtreeIfNeeded()
                let buttons = try [presetLabel, lutLabel].map { label in
                    try require(findPopup(in: panel, label: label), "missing \(label)")
                }
                let frames = buttons.compactMap { button in
                    button.superview?.convert(button.alignmentRect(forFrame: button.frame), to: panel)
                }
                try expect(frames.count == buttons.count && frames.allSatisfy { $0.width > 100 && panel.bounds.contains($0) },
                           "preset controls \(frames) do not fit in \(panel.bounds) under \(theme.rawValue)")
            }
        }
    }

    private static func batchQualityPreset(_ format: EpiczExportPreset.Format, in directory: URL) throws {
        let folder = directory.appendingPathComponent("quality-only-\(format.filenameExtension)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let jpeg = folder.appendingPathComponent("original.jpg")
        ExportSelfTest.makeSource(jpeg, metadata: false)
        let source = folder.appendingPathComponent("original.\(format.filenameExtension)")
        if format != .jpeg {
            let image = try require(ImageLoader.decodedFull(url: jpeg), "source fixture could not be decoded")
            _ = try require(ImageExporter.write(image, to: source, uti: format.rawValue, quality: 1),
                            "same-format fixture could not be encoded")
        }
        let originalBytes = try Data(contentsOf: source)
        let options = ExportOptions()
        let quality = 44.0
        let store = EpiczExportPresetStore(directory: folder)
        let formatIndex = try require(BatchConvert.formats.firstIndex { $0.uti == format.rawValue }, "missing batch format")
        let batch = BatchAccessory(source: source, formatIndex: formatIndex, quality: 85, presetStore: store)
        batch.debugChoose(folder.appendingPathComponent("output", isDirectory: true))
        batch.options.apply(options)
        batch.slider.doubleValue = quality
        _ = batch.slider.sendAction(batch.slider.action, to: batch.slider.target)
        let ordinary = BatchConvert.run([source], settings: try batch.confirmedSettings())
        try expect(ordinary.skipped == 1 && ordinary.converted == 0 && ordinary.failed == 0 && ordinary.outputs.isEmpty,
                   "ordinary same-format conversion should still skip after a manual quality change")
        let preset = try EpiczExportPreset(name: "Quality only", format: format, quality: quality, options: options)
        try store.save(preset)
        let menu = try openMenu(in: batch.view, label: presetLabel)
        try perform(applyTitle, in: submenu(preset.name, in: menu))
        let settings = try batch.confirmedSettings()
        try expect(settings.quality == quality && settings.options == options, "preset changed more than the intended quality")
        let result = BatchConvert.run([source], settings: settings)
        let sourceAfter = try Data(contentsOf: source)
        try expect(sourceAfter == originalBytes, "batch conversion modified its original")
        if format != .png {
            try expect(result.converted == 1 && result.skipped == 0 && result.failed == 0,
                       "the applied quality-only preset skipped its same-format source")
            try expect(textFields(in: batch.view).contains { $0.stringValue.contains(reencodeNotice) },
                       "the lossy preset did not say that same-format photos would be re-encoded")
            let output = try require(result.outputs.first, "the batch did not save its converted file")
            let outputBytes = try Data(contentsOf: output)
            try expect(outputBytes.count < originalBytes.count && ImageLoader.decodedFull(url: output) != nil,
                       "the output was not recompressed at the preset's lower quality")
        } else {
            try expect(result.skipped == 1 && result.converted == 0 && result.failed == 0 && result.outputs.isEmpty,
                       "PNG re-encoded the source despite quality having no effect on PNG")
        }
    }

    private static func batchPresetFormatChange(in directory: URL) throws {
        let folder = directory.appendingPathComponent("preset-format-change")
        let store = EpiczExportPresetStore(directory: folder)
        let png = try EpiczExportPreset(name: "PNG preset", format: .png, quality: 44, options: ExportOptions())
        let jpeg = try EpiczExportPreset(name: "JPEG preset", format: .jpeg, quality: 44, options: ExportOptions())
        try store.save(png)
        try store.save(jpeg)
        let source = folder.appendingPathComponent("original.jpg")
        ExportSelfTest.makeSource(source, metadata: false)
        let batch = BatchAccessory(source: source, formatIndex: 0, quality: 85, presetStore: store)

        func apply(_ preset: EpiczExportPreset) throws {
            try perform(applyTitle, in: submenu(preset.name, in: openMenu(in: batch.view, label: presetLabel)))
        }

        func select(_ format: String) {
            batch.popup.selectItem(withTitle: format)
            _ = batch.popup.sendAction(batch.popup.action, to: batch.popup.target)
        }

        try apply(png)
        select("JPEG")
        let withoutJPEGIntent = try batch.confirmedSettings()
        try expect(!BatchConvert.needsWork(source, settings: withoutJPEGIntent),
                   "manually switching a PNG preset to JPEG forced same-format recompression")

        try apply(jpeg)
        try expect(batch.confirmedSettings().forceReencode, "applying the JPEG preset did not opt into recompression")
        select("HEIC")
        try expect(!batch.confirmedSettings().forceReencode, "switching to HEIC kept the JPEG preset's recompression")
        select("JPEG")
        try expect(!batch.confirmedSettings().forceReencode, "switching back revived the old recompression intent")
        try apply(jpeg)
        try expect(batch.confirmedSettings().forceReencode, "reapplying the JPEG preset did not restore recompression")
    }

    private static var reencodeNotice: String {
        L10n.t("bc.reencodeNote", "同格式的静态照片也会重新编码。")
    }

    private static func batchEffectNotice(in directory: URL) throws {
        let source = directory.appendingPathComponent("effect-notice.png")
        let batch = BatchAccessory(source: source, formatIndex: 1, quality: 85)
        let plain = ExportOptions()
        let skipNotice = L10n.t("bc.sameNote", "已经是这个格式的照片，没设限制时会跳过。")
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Notice.cube", intensity: 1)
        let effects: [(name: String, options: ExportOptions, lut: EpiczExportPreset.LUT?)] = [
            ("LUT", plain, lut),
            ("watermark", ExportOptions(watermark: WatermarkJob(style: WatermarkStyle(), text: "Proof")), nil),
            ("border", ExportOptions(border: BorderSpec(w: 1, h: 1, equalPercent: 10)), nil),
        ]
        for effect in effects {
            batch.options.apply(plain)
            try expect(textFields(in: batch.view).contains { $0.stringValue.contains(skipNotice) },
                       "clearing \(effect.name) did not restore the same-format skip notice")
            batch.options.apply(effect.options, lut: effect.lut)
            let labels = textFields(in: batch.view)
            try expect(labels.contains { $0.stringValue.contains(reencodeNotice) }
                       && !labels.contains { $0.stringValue.contains(skipNotice) },
                       "enabling \(effect.name) did not replace the skip notice with the re-encoding notice")
        }
    }

    private static func invalidQuality(in directory: URL) throws {
        for quality in [1, 20] {
            let store = EpiczExportPresetStore(directory: directory.appendingPathComponent("quality-\(quality)"))
            try writeLegacyPreset(to: store) { $0["quality"] = quality }
            let single = ExportAccessory(formats: ["JPEG", "PNG", "HEIC"], formatIndex: 0, quality: 85, presetStore: store) {}
            let batch = BatchAccessory(source: store.directory.appendingPathComponent("photo.jpg"), formatIndex: 0,
                                       quality: 85, presetStore: store)
            for panel in [single.view, batch.view] { try attemptLegacyPreset(in: panel) }
            try expect(single.slider.doubleValue == 85 && single.slider.minValue == 40 && single.popup.indexOfSelectedItem == 0,
                       "single accepted legacy quality \(quality)")
            try expect(batch.settings.quality == 85 && batch.slider.minValue == 40 && batch.formatIndex == 0,
                       "batch accepted legacy quality \(quality)")
        }
    }

    private static func unpairedLUT(in directory: URL) throws {
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Unpaired", intensity: 0.5)
        let token = EpiczExportLUTToken.encode(lut)
        let store = EpiczExportPresetStore(directory: directory.appendingPathComponent("unpaired"))
        try writeLegacyPreset(to: store) { preset in
            var options = preset["options"] as? [String: Any] ?? [:]
            options["effect"] = token
            preset["options"] = options
        }
        let single = ExportAccessory(formats: ["JPEG", "PNG", "HEIC"], formatIndex: 0, quality: 85, presetStore: store) {}
        try attemptLegacyPreset(in: single.view)
        try expect(single.popup.indexOfSelectedItem == 0 && single.slider.doubleValue == 85 && single.options.options.effect == nil,
                   "an encoded LUT without a record partly changed export settings")
    }

    private static func clearStaleLUT(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory)
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Unpaired", intensity: 0.5)
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, presetStore: store) {}
        single.options.apply(ExportOptions(effect: EpiczExportLUTToken.encode(lut)))
        try perform(L10n.t("wm.none", "无"), in: openMenu(in: single.view, label: lutLabel))
        try expect(single.options.selectedLUT == nil && single.options.options.effect == nil,
                   "None left an unpaired LUT effect in the output options")
        single.options.apply(ExportOptions(), lut: lut)
        try expect(single.options.selectedLUT == lut && single.options.options.effect == EpiczExportLUTToken.encode(lut),
                   "a structured LUT record did not regenerate its render token")
        try perform(L10n.t("wm.none", "无"), in: openMenu(in: single.view, label: lutLabel))
        try expect(single.options.selectedLUT == nil && single.options.options.effect == nil,
                   "None left either the selected record or its render token")
    }

    private static func preserveNonLUTEffect(in directory: URL) throws {
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85,
                                     presetStore: EpiczExportPresetStore(directory: directory)) {}
        #if FLIPIC_PRO
        let effect = try require(FilmExportUI.token(forIndex: 1, initial: nil), "first film has no export token")
        #else
        let effect = "film:existing-effect"
        #endif
        single.options.apply(ExportOptions(effect: effect))
        let before = try require(single.options.options.effect, "test effect was not selected")
        try perform(L10n.t("wm.none", "无"), in: openMenu(in: single.view, label: lutLabel))
        try expect(single.options.options.effect == before, "LUT None cleared the film effect")
    }

    private static func writeLegacyPreset(to store: EpiczExportPresetStore, edit: (inout [String: Any]) -> Void) throws {
        try store.save(EpiczExportPreset(name: "Legacy", format: .heic, quality: 80, options: ExportOptions()))
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL))
        var document = try require(raw as? [String: Any], "could not read fixture document")
        let presets = try require(document["presets"] as? [[String: Any]], "could not read fixture list")
        var preset = try require(presets.first, "could not read fixture preset")
        edit(&preset)
        document["presets"] = [preset]
        try JSONSerialization.data(withJSONObject: document).write(to: store.fileURL, options: .atomic)
    }

    private static func attemptLegacyPreset(in panel: NSView) throws {
        let menu = try openMenu(in: panel, label: presetLabel)
        guard let actions = menu.item(withTitle: "Legacy")?.submenu,
              actions.item(withTitle: applyTitle)?.isEnabled == true else {
            let readError = menu.item(withTitle: L10n.t("exp.preset.readError", "无法读取导出预设"))
            try expect(readError?.isEnabled == false, "menu failed to report the invalid preset document")
            return
        }
        try withPrompt(reply: .alertFirstButtonReturn, required: false) { try perform(applyTitle, in: actions) }
    }

    private static func missingAsset(in directory: URL) throws {
        let store = EpiczExportPresetStore(directory: directory.appendingPathComponent("missing"))
        let lutStore = EpiczLUTStore(rootDirectory: store.directory.appendingPathComponent("LUTs"))
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Unavailable.cube", intensity: 0.9)
        try store.save(EpiczExportPreset(name: "Missing", format: .png, quality: 41, options: testOptions(), lut: lut))
        var changes = 0
        let single = ExportAccessory(formats: ["JPEG", "PNG", "HEIC"], formatIndex: 0, quality: 85,
                                     presetStore: store, lutStore: { lutStore }) { changes += 1 }
        let batch = BatchAccessory(source: directory.appendingPathComponent("photo.jpg"), formatIndex: 0, quality: 85,
                                   mode: .export, presetStore: store, lutStore: { lutStore })
        let initial = single.options.options
        let beforeBatch = try batch.settings
        for panel in [single.view, batch.view] {
            let actions = try submenu("Missing", in: openMenu(in: panel, label: presetLabel))
            try withPrompt(reply: .alertFirstButtonReturn, containing: lut.assetName) {
                try perform(applyTitle, in: actions)
            }
        }
        try expect(changes == 0 && single.popup.indexOfSelectedItem == 0 && single.slider.doubleValue == 85
                   && single.options.options == initial, "missing LUT partly changed single export")
        try expect(batch.settings.uti == beforeBatch.uti && batch.settings.quality == beforeBatch.quality
                   && batch.settings.outDir == beforeBatch.outDir && batch.settings.options == beforeBatch.options,
                   "missing LUT partly changed batch export")
    }

    private static func firstManualLUTFailure(in directory: URL) throws {
        let folder = directory.appendingPathComponent("first-manual-lut")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let presets = EpiczExportPresetStore(directory: folder)
        let store = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        let cube = folder.appendingPathComponent("First.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let asset = try store.importCube(from: cube).asset
        let name = "First manual LUT"
        _ = try store.savePreset(named: name, lut: asset, intensity: 0.75)
        try FileManager.default.removeItem(at: store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube"))

        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85,
                                     presetStore: presets, lutStore: { store }) {}
        let batch = BatchAccessory(source: cube, formatIndex: 0, quality: 85,
                                   mode: .export, presetStore: presets, lutStore: { store })
        let alert = NSAlert()
        let start = alert.addButton(withTitle: "Start")
        alert.accessoryView = batch.view
        batch.alert = alert

        for view in [single.view, batch.view] {
            let menu = try openMenu(in: view, label: lutLabel)
            try withPrompt(reply: .alertFirstButtonReturn, containing: asset.name) { try perform(name, in: menu) }
        }
        let singleError = confirmationError(single.validateConfirmation)
        let batchError = confirmationError { _ = try batch.confirmedSettings() }
        try expect(singleError == .interruptedLUT && batchError == .interruptedLUT && !start.isEnabled,
                   "a failed first LUT allowed Save or Start without an explicit choice")

        for view in [single.view, batch.view] {
            try perform(L10n.t("wm.none", "无"), in: openMenu(in: view, label: lutLabel))
        }
        try single.validateConfirmation()
        let batchSettings = try batch.confirmedSettings()
        try expect(single.options.options.effect == nil && batchSettings.options.effect == nil && start.isEnabled,
                   "explicitly choosing None did not restore confirmation without a LUT")
    }

    private static func tokenRoundTrip() throws {
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Private Display Name", intensity: 0.625)
        let token = EpiczExportLUTToken.encode(lut)
        let decoded = try require(EpiczExportLUTToken.decode(token), "cannot decode encoded token")
        try expect(decoded.id == lut.assetID && decoded.intensity == lut.intensity && !token.contains(lut.assetName),
                   "token failed to preserve identity and intensity")
        for invalid in ["film:v1", "epicz-lut:v1::0.5", "epicz-lut:v1:\(lut.assetID):nan", "\(token):extra"] {
            try expect(EpiczExportLUTToken.decode(invalid) == nil, "recognized malformed token \(invalid)")
        }
    }

    private static func cancelValidation(in directory: URL) throws {
        let folder = directory.appendingPathComponent("cancel")
        let store = EpiczExportPresetStore(directory: folder)
        let lutStore = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cube = folder.appendingPathComponent("65-point.cube")
        let contents = "LUT_3D_SIZE 65\n" + String(repeating: "0 0 0\n", count: 65 * 65 * 65)
        try contents.write(to: cube, atomically: true, encoding: .utf8)
        let imported = try lutStore.importCube(from: cube)
        _ = try lutStore.savePreset(named: "First", lut: imported.asset, intensity: 0.5)
        _ = try lutStore.savePreset(named: "Latest", lut: imported.asset, intensity: 0.75)
        let probe = ValidationProbe(store: lutStore)
        defer { probe.release.signal() }
        var changes = 0
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85,
                                     presetStore: store, lutStore: { probe.lookupStore() }) { changes += 1 }
        let menu = try openMenu(in: single.view, label: lutLabel)
        probe.arm()
        try perform("First", in: menu)
        try waitFor("first LUT lookup did not start") { probe.firstOnMain != nil }
        try expect(probe.firstOnMain == false, "65-point LUT validation ran on the main thread")
        try expect(single.options.selectedLUT == nil, "LUT applied before validation returned")
        let button = try require(findPopup(in: single.view, label: lutLabel), "could not find LUT popup")
        try expect(button.accessibilityValue() as? String == L10n.t("exp.preset.lutValidating", "正在验证 LUT…"),
                   "the panel did not expose its pending validation state")
        try perform(L10n.t("wm.none", "无"), in: menu)
        try perform("Latest", in: menu)
        try waitFor("the later 65-point lookup was blocked by the cancelled request") {
            single.options.selectedLUT?.intensity == 0.75
        }
        probe.release.signal()
        let showedStaleAlert = try withPrompt(reply: .alertFirstButtonReturn, required: false) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }
        try expect(single.options.selectedLUT?.intensity == 0.75 && changes == 1 && !showedStaleAlert,
                   "cancelled validation overwrote the later LUT choice or showed an alert")
    }

    private static func waitForValidationBeforeConfirming(in directory: URL) throws {
        let folder = directory.appendingPathComponent("confirmation")
        let store = EpiczExportPresetStore(directory: folder)
        let lutStore = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cube = folder.appendingPathComponent("Proof.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let asset = try lutStore.importCube(from: cube).asset
        let lut = EpiczExportPreset.LUT(assetID: asset.id, assetName: asset.name, intensity: 1)
        try store.save(EpiczExportPreset(name: "Proof", format: .png, quality: 80, options: ExportOptions(), lut: lut))

        let singleProbe = ValidationProbe(store: lutStore)
        let batchProbe = ValidationProbe(store: lutStore)
        defer {
            singleProbe.release.signal()
            batchProbe.release.signal()
        }
        let single = ExportAccessory(formats: ["JPEG", "PNG"], formatIndex: 0, quality: 85,
                                     presetStore: store, lutStore: { singleProbe.lookupStore() }) {}
        let destination = folder.appendingPathComponent("output.png")
        let batch = BatchAccessory(source: folder.appendingPathComponent("input.jpg"), formatIndex: 0, quality: 85,
                                   mode: .export, presetStore: store, lutStore: { batchProbe.lookupStore() })
        let alert = NSAlert()
        let start = alert.addButton(withTitle: "Start")
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.accessoryView = batch.view
        batch.alert = alert

        singleProbe.arm()
        batchProbe.arm()
        for view in [single.view, batch.view] {
            let actions = try submenu("Proof", in: openMenu(in: view, label: presetLabel))
            try perform(applyTitle, in: actions)
        }
        try waitFor("both LUT validations did not start") {
            singleProbe.firstOnMain != nil && batchProbe.firstOnMain != nil
        }
        let saveSelector = #selector(NSOpenSavePanelDelegate.panel(_:validate:))
        let saveBlocked: Bool
        do {
            try single.panel(single, validate: destination)
            saveBlocked = false
        } catch {
            saveBlocked = error.localizedDescription == EpiczExportPresetUI.validatingLUTTitle
        }
        try expect(single.responds(to: saveSelector) && saveBlocked && !start.isEnabled && cancel.isEnabled,
                   "pending confirmation: Save blocked \(saveBlocked), Start enabled \(start.isEnabled), Cancel enabled \(cancel.isEnabled)")

        singleProbe.release.signal()
        let host = promptHost()
        defer { host.orderOut(nil) }
        var response: NSApplication.ModalResponse?
        alert.beginSheetModal(for: host) { response = $0 }
        start.performClick(nil)
        batchProbe.release.signal()
        try waitFor("batch LUT did not validate") { batch.options.selectedLUT == lut && start.isEnabled }
        try expect(response == nil, "Start completed during validation")
        start.performClick(nil)
        try waitFor("batch did not confirm after validation") { response != nil }
        try expect(response == .alertFirstButtonReturn && batch.options.selectedLUT == lut,
                   "Start completed before validation or did not resume after it")
        try waitFor("both panels did not apply the validated LUT") {
            single.options.selectedLUT == lut && batch.options.selectedLUT == lut
        }
        try single.panel(single, validate: destination)
        try expect(start.isEnabled && batch.settings.uti == "public.png", "confirmation stayed blocked after validation")
    }

    private static func editDuringValidation(in directory: URL) throws {
        let folder = directory.appendingPathComponent("edit-during-validation")
        let store = EpiczExportPresetStore(directory: folder)
        let lutStore = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        let missingLUT = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Missing.cube", intensity: 1)
        try store.save(EpiczExportPreset(name: "Missing LUT", format: .jpeg, quality: 70,
                                         options: ExportOptions(), lut: missingLUT))
        try store.save(EpiczExportPreset(name: "Without LUT", format: .jpeg, quality: 75,
                                         options: ExportOptions()))
        let singleProbe = ValidationProbe(store: lutStore)
        let batchProbe = ValidationProbe(store: lutStore)
        defer {
            singleProbe.release.signal()
            batchProbe.release.signal()
        }
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85,
                                     presetStore: store, lutStore: { singleProbe.lookupStore() }) {}
        let source = folder.appendingPathComponent("input.jpg")
        let destination = folder.appendingPathComponent("output.jpg")
        let batch = BatchAccessory(source: source, formatIndex: 0, quality: 85,
                                   mode: .export, presetStore: store, lutStore: { batchProbe.lookupStore() })
        let alert = NSAlert()
        let start = alert.addButton(withTitle: "Start")
        alert.addButton(withTitle: "Cancel")
        alert.accessoryView = batch.view
        batch.alert = alert
        singleProbe.arm()
        batchProbe.arm()
        for view in [single.view, batch.view] {
            let actions = try submenu("Missing LUT", in: openMenu(in: view, label: presetLabel))
            try perform(applyTitle, in: actions)
        }
        try waitFor("both LUT validations did not start") {
            singleProbe.firstOnMain == false && batchProbe.firstOnMain == false
        }

        single.slider.doubleValue = 82
        _ = single.slider.sendAction(single.slider.action, to: single.slider.target)
        let metadataTitle = L10n.t("exp.keepMeta", "保留拍摄信息、说明和版权")
        let metadata = try require(batch.options.arrangedSubviews.compactMap { $0 as? NSButton }
            .first { $0.title == metadataTitle }, "could not find the batch metadata checkbox")
        let keepMetadata = try batch.settings.options.keepMetadata
        metadata.performClick(nil)
        try expect(single.slider.doubleValue == 82 && batch.settings.options.keepMetadata != keepMetadata,
                   "the quality and metadata edits were not applied")

        var saveError: String?
        var startError: String?
        do { try single.panel(single, validate: destination) }
        catch { saveError = error.localizedDescription }
        do { _ = try batch.confirmedSettings() }
        catch { startError = error.localizedDescription }
        try expect(saveError != nil && saveError != EpiczExportPresetUI.validatingLUTTitle
                   && startError == saveError && !start.isEnabled,
                   "editing allowed export with the previous settings (Save: \(saveError ?? "accepted"), Start: \(startError ?? "accepted"))")

        try perform(L10n.t("wm.none", "无"), in: openMenu(in: single.view, label: lutLabel))
        try single.panel(single, validate: destination)
        try expect(single.slider.doubleValue == 82 && single.options.selectedLUT == nil,
                   "explicitly choosing no LUT did not preserve the manual quality edit")

        let replacement = try submenu("Without LUT", in: openMenu(in: batch.view, label: presetLabel))
        try perform(applyTitle, in: replacement)
        let settings = try batch.confirmedSettings()
        try expect(start.isEnabled && settings.quality == 75 && settings.options.effect == nil,
                   "applying another preset did not restore batch confirmation")
    }

    private static func retryPresetLUTAfterEdit(in directory: URL) throws {
        let folder = directory.appendingPathComponent("retry-preset-lut")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let presetStore = EpiczExportPresetStore(directory: folder)
        let lutStore = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        let cube = folder.appendingPathComponent("Export preset only.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let asset = try lutStore.importCube(from: cube).asset
        let lut = EpiczExportPreset.LUT(assetID: asset.id, assetName: asset.name, intensity: 0.625)
        let preset = try EpiczExportPreset(name: "Delivery", format: .heic, quality: 46,
                                           options: ExportOptions(maxLongEdge: 320), lut: lut)
        try presetStore.save(preset)
        try expect(lutStore.loadPresets().isEmpty, "the fixture already had a standalone LUT preset")
        let singleProbe = ValidationProbe(store: lutStore)
        let batchProbe = ValidationProbe(store: lutStore)
        defer {
            singleProbe.release.signal()
            batchProbe.release.signal()
        }
        let single = ExportAccessory(formats: ["JPEG", "PNG", "HEIC"], formatIndex: 0, quality: 85,
                                     presetStore: presetStore, lutStore: { singleProbe.lookupStore() }) {}
        let batch = BatchAccessory(source: cube, formatIndex: 0, quality: 85, mode: .export,
                                   presetStore: presetStore, lutStore: { batchProbe.lookupStore() })
        single.options.apply(ExportOptions())
        batch.options.apply(ExportOptions())
        singleProbe.arm()
        batchProbe.arm()
        for view in [single.view, batch.view] {
            let actions = try submenu(preset.name, in: openMenu(in: view, label: presetLabel))
            try perform(applyTitle, in: actions)
        }
        try waitFor("both export preset LUT validations did not start") {
            singleProbe.firstOnMain == false && batchProbe.firstOnMain == false
        }

        single.slider.doubleValue = 82
        _ = single.slider.sendAction(single.slider.action, to: single.slider.target)
        let metadataTitle = L10n.t("exp.keepMeta", "保留拍摄信息、说明和版权")
        let metadata = try require(batch.options.arrangedSubviews.compactMap { $0 as? NSButton }
            .first { $0.title == metadataTitle }, "could not find the batch metadata checkbox")
        metadata.performClick(nil)
        try expect(!batch.settings.options.keepMetadata
                   && confirmationError(single.validateConfirmation) == .interruptedLUT
                   && confirmationError { _ = try batch.confirmedSettings() } == .interruptedLUT,
                   "manual edits did not interrupt the export preset")

        let retryTitle = "\(L10n.t("pro.clip.retry", "重试")) \(lut.assetName)"
        for view in [single.view, batch.view] {
            try perform(retryTitle, in: openMenu(in: view, label: lutLabel))
        }
        try waitFor("retry did not apply the export preset's LUT") {
            single.options.selectedLUT == lut && batch.options.selectedLUT == lut
        }
        try single.validateConfirmation()
        let batchSettings = try batch.confirmedSettings()
        let token = EpiczExportLUTToken.encode(lut)
        try expect(single.popup.indexOfSelectedItem == 0 && single.slider.doubleValue == 82
                   && single.options.options == ExportOptions(effect: token),
                   "single retry reapplied the export preset or lost the manual quality edit")
        try expect(batchSettings.uti == "public.jpeg" && batchSettings.quality == 85
                   && batchSettings.options == ExportOptions(keepMetadata: false, effect: token),
                   "batch retry reapplied the export preset or lost the manual metadata edit")
    }

    private static func unavailableInheritedLUTForSingle(in directory: URL) throws {
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Missing inherited single.cube", intensity: 1)
        var accessory: ExportAccessory?
        try withPrompt(reply: .alertFirstButtonReturn, containing: lut.assetName) {
            let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, initialLUT: lut,
                                         lutStore: { EpiczLUTStore(rootDirectory: directory.appendingPathComponent("MissingSingle")) }) {}
            accessory = single
            try expect(confirmationError(single.validateConfirmation) == .pendingLUT && single.options.options.effect == nil,
                       "Save accepted or applied the inherited LUT before validating it")
        }
        let single = try require(accessory, "could not open single export")
        try expect(confirmationError(single.validateConfirmation) == .interruptedLUT,
                   "Save accepted the previous settings after the inherited LUT failed")
        try perform(L10n.t("wm.none", "无"), in: openMenu(in: single.view, label: lutLabel))
        try single.validateConfirmation()
        try expect(single.options.options.effect == nil, "clearing the failed inherited LUT left an effect")
    }

    private static func unavailableInheritedLUTForBatch(in directory: URL) throws {
        let lut = EpiczExportPreset.LUT(assetID: UUID(), assetName: "Missing inherited batch.cube", intensity: 1)
        let source = directory.appendingPathComponent("input.jpg")
        var panel: (NSAlert, BatchAccessory)?
        try withPrompt(reply: .alertFirstButtonReturn, containing: lut.assetName) {
            let (alert, batch) = BatchExportUI.buildAlert(source: source, count: 2, picked: true,
                                                         mode: .export, initialLUT: lut)
            panel = (alert, batch)
            try expect(confirmationError { _ = try batch.confirmedSettings() } == .pendingLUT
                       && alert.buttons.first?.isEnabled == false && batch.options.options.effect == nil,
                       "Start was enabled or accepted the inherited LUT before validating it")
        }
        let (alert, batch) = try require(panel, "could not open batch export")
        try expect(confirmationError { _ = try batch.confirmedSettings() } == .interruptedLUT
                   && alert.buttons.first?.isEnabled == false,
                   "Start was enabled or accepted the previous settings after the inherited LUT failed")
        try perform(L10n.t("wm.none", "无"), in: openMenu(in: batch.view, label: lutLabel))
        let settings = try batch.confirmedSettings()
        try expect(alert.buttons.first?.isEnabled == true && settings.options.effect == nil,
                   "explicitly clearing the failed LUT did not restore batch confirmation")
    }

    private static func availableInheritedLUT(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try EpiczLUTStore.applicationSupport()
        let cube = directory.appendingPathComponent("Inherited.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let asset = try store.importCube(from: cube).asset
        let managedCube = store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube")
        defer { try? FileManager.default.removeItem(at: managedCube) }
        let lut = EpiczExportPreset.LUT(assetID: asset.id, assetName: asset.name, intensity: 0.75)
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, initialLUT: lut) {}
        let (alert, batch) = BatchExportUI.buildAlert(source: cube, count: 2, picked: true, mode: .export, initialLUT: lut)
        try expect(confirmationError(single.validateConfirmation) == .pendingLUT
                   && confirmationError { _ = try batch.confirmedSettings() } == .pendingLUT
                   && alert.buttons.first?.isEnabled == false,
                   "confirmation bypassed validation for a usable inherited LUT")
        try waitFor("both panels did not apply the inherited LUT") {
            single.options.selectedLUT == lut && batch.options.selectedLUT == lut
        }
        try single.validateConfirmation()
        let settings = try batch.confirmedSettings()
        let token = EpiczExportLUTToken.encode(lut)
        try expect(single.options.options.effect == token && settings.options.effect == token
                   && alert.buttons.first?.isEnabled == true,
                   "confirmation did not preserve the validated inherited LUT")
    }

    private static func retryInheritedLUTAfterEdit(in directory: URL) throws {
        let folder = directory.appendingPathComponent("retry-inherited-lut")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        let cube = folder.appendingPathComponent("Imported without a preset.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let asset = try store.importCube(from: cube).asset
        let lut = EpiczExportPreset.LUT(assetID: asset.id, assetName: asset.name, intensity: 0.625)
        let singleProbe = ValidationProbe(store: store)
        let batchProbe = ValidationProbe(store: store)
        let originalStore = EpiczExportPresetUI.debugLUTStore
        defer {
            EpiczExportPresetUI.debugLUTStore = originalStore
            singleProbe.release.signal()
            batchProbe.release.signal()
        }
        singleProbe.arm()
        EpiczExportPresetUI.debugLUTStore = { singleProbe.lookupStore() }
        let single = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85, initialLUT: lut) {}
        batchProbe.arm()
        EpiczExportPresetUI.debugLUTStore = { batchProbe.lookupStore() }
        let (alert, batch) = BatchExportUI.buildAlert(source: cube, count: 2, picked: true, mode: .export, initialLUT: lut)
        try waitFor("both inherited LUT validations did not start") {
            singleProbe.firstOnMain == false && batchProbe.firstOnMain == false
        }

        single.slider.doubleValue = 82
        _ = single.slider.sendAction(single.slider.action, to: single.slider.target)
        batch.slider.doubleValue = 76
        _ = batch.slider.sendAction(batch.slider.action, to: batch.slider.target)
        try expect(confirmationError(single.validateConfirmation) == .interruptedLUT
                   && confirmationError { _ = try batch.confirmedSettings() } == .interruptedLUT,
                   "the edits did not interrupt inherited LUT validation")

        let retryLabel = L10n.t("pro.clip.retry", "重试")
        do {
            try single.validateConfirmation()
            throw Failure(message: "Save accepted the interrupted LUT")
        } catch let error as ExportConfirmationError {
            try expect(error.localizedDescription.contains(retryLabel),
                       "the Save confirmation error did not point to the LUT retry option")
        }
        let retryTitle = "\(retryLabel) \(lut.assetName)"
        for view in [single.view, batch.view] {
            try perform(retryTitle, in: openMenu(in: view, label: lutLabel))
        }
        try expect(confirmationError(single.validateConfirmation) == .pendingLUT
                   && confirmationError { _ = try batch.confirmedSettings() } == .pendingLUT,
                   "retry skipped validation")
        try waitFor("retry did not restore both inherited LUTs") {
            single.options.selectedLUT == lut && batch.options.selectedLUT == lut
        }
        try single.validateConfirmation()
        let settings = try batch.confirmedSettings()
        let token = EpiczExportLUTToken.encode(lut)
        try expect(single.options.options.effect == token && settings.options.effect == token
                   && single.slider.doubleValue == 82 && settings.quality == 76 && alert.buttons.first?.isEnabled == true,
                   "retry dropped the inherited LUT or reverted the manual edits")
    }

    private static func confirmationError(_ confirm: () throws -> Void) -> ExportConfirmationError? {
        do {
            try confirm()
            return nil
        } catch {
            return error as? ExportConfirmationError
        }
    }

    private static func singleSizeLimit(in directory: URL) throws {
        let accessory = ExportAccessory(formats: ["JPEG"], formatIndex: 0, quality: 85) {}
        let destination = directory.appendingPathComponent("overflow.jpg")
        accessory.options.debugSet(long: 64, megabytes: 8_796_093_022_208, srgb: false, strip: false)
        var rejected = false
        do {
            try accessory.panel(accessory, validate: destination)
        } catch {
            rejected = true
        }
        try expect(rejected, "Save accepted an enabled size limit that could not be represented")
        accessory.options.apply(ExportOptions(maxBytes: Int64.max))
        try accessory.panel(accessory, validate: destination)
        try expect(accessory.options.options.maxBytes == Int64.max, "Save changed an exact preset limit")
        accessory.options.debugSet(long: 64, megabytes: 8_796_093_022_208, srgb: false, strip: false)
        accessory.options.isPNG = true
        try accessory.panel(accessory, validate: destination)
        try expect(accessory.options.options.maxBytes == nil, "PNG incorrectly used a byte limit")
    }

    private static func batchSizeLimit(in directory: URL) throws {
        let folder = directory.appendingPathComponent("batch-overflow")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("input.jpg")
        ExportSelfTest.makeSource(source, metadata: false)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let defaults = UserDefaults.standard
        let keys = ["export.keepMeta", "export.stripGPS", "export.stripSerial", "export.longEdgeOn", "export.longEdge",
                    "export.sizeOn", "export.sizeMB", "export.sizeBytes", "export.srgb", "export.format", "export.quality",
                    WatermarkMemory.exportKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let skipDone = BatchExportUI.debugSkipDoneAlert
        let lastSummary = BatchExportUI.debugLastSummary
        let batchHook = BatchExportUI.debugBatchHandler
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            BatchExportUI.debugSkipDoneAlert = skipDone
            BatchExportUI.debugLastSummary = lastSummary
            BatchExportUI.debugBatchHandler = batchHook
        }
        defaults.set(0, forKey: "export.format")
        BatchExportUI.debugSkipDoneAlert = true
        BatchExportUI.debugBatchHandler = nil
        var firstClick: Bool = false
        var corrected = false
        var showedError = false
        var summary: BatchConvert.Summary?
        let timer = Timer(timeInterval: 0.15, repeats: true) { _ in
            guard let modal = window.attachedSheet else { return }
            guard let content = modal.contentView else { return }
            if let options: ExportOptionsView = findView(in: content) {
                guard let start = modal.defaultButtonCell?.controlView as? NSButton else { return }
                if !firstClick {
                    firstClick = true
                    options.debugSet(long: 64, megabytes: 8_796_093_022_208, srgb: false, strip: false)
                    start.performClick(nil)
                } else if showedError, !corrected {
                    corrected = true
                    options.debugSet(long: 64, megabytes: 0.5, srgb: false, strip: false)
                    start.performClick(nil)
                }
            } else if firstClick, !corrected, !showedError {
                showedError = true
                window.endSheet(modal, returnCode: .alertFirstButtonReturn)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        BatchExportUI.promptAndRun(urls: [source], picked: true, mode: .export, in: window,
                                   setProcessing: { _ in }, onComplete: { summary = $0 })
        try waitFor("Start did not complete a batch export") { summary != nil }
        try expect(firstClick && showedError && corrected, "batch exported before the invalid size limit was corrected")
        try expect(summary?.converted == 1 && summary?.outputs.allSatisfy {
            FileManager.default.fileExists(atPath: $0.path)
        } == true && ExportOptions.saved.maxBytes == 524_288, "corrected batch did not persist or export with the valid limit")
    }

    private static func findView<View: NSView>(in root: NSView) -> View? {
        if let match = root as? View { return match }
        return root.subviews.lazy.compactMap { findView(in: $0) as View? }.first
    }

    private static func lostLUT(in directory: URL) throws {
        let folder = directory.appendingPathComponent("missing-at-export")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("input.jpg")
        ExportSelfTest.makeSource(source, metadata: false)
        let cube = folder.appendingPathComponent("Missing.cube")
        try ("LUT_3D_SIZE 17\n" + String(repeating: "0 0 0\n", count: 17 * 17 * 17))
            .write(to: cube, atomically: true, encoding: .utf8)
        let store = EpiczLUTStore(rootDirectory: folder.appendingPathComponent("LUTs"))
        let asset = try store.importCube(from: cube).asset
        _ = try store.load(asset)
        try FileManager.default.removeItem(at: store.rootDirectory.appendingPathComponent("Cubes/\(asset.id.uuidString).cube"))
        let token = EpiczExportLUTToken.encode(.init(assetID: asset.id, assetName: asset.name, intensity: 1))
        let destination = folder.appendingPathComponent("output.jpg")
        let existing = Data("existing output".utf8)
        try existing.write(to: destination)
        let viewer = ViewerViewController()
        var message: String?
        viewer.runExport(sourceURL: source, turns: 0, destURL: destination, uti: "public.jpeg", quality: 85,
                         options: ExportOptions(effect: token), currentBytes: 0) { message = $0 }
        try waitFor("single export did not complete") { message != nil }
        try expect(message?.contains(EpiczLUTError.missingLUT(asset.id).localizedDescription) == true,
                   "single export lost its LUT failure: \(message ?? "")")
        try expect(Data(contentsOf: destination) == existing, "the failed export replaced an existing file")
    }

    private static func waitFor(_ message: String, condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try expect(condition(), message)
    }

    private final class ValidationProbe: @unchecked Sendable {
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private let store: EpiczLUTStore
        private var armed = false
        private var mainThread: Bool?
        var firstOnMain: Bool? { lock.withLock { mainThread } }

        init(store: EpiczLUTStore) { self.store = store }

        func arm() { lock.withLock { armed = true } }

        func lookupStore() -> EpiczLUTStore {
            let shouldWait = lock.withLock {
                guard armed, mainThread == nil else { return false }
                mainThread = Thread.isMainThread
                return !Thread.isMainThread
            }
            if shouldWait { _ = release.wait(timeout: .now() + 6) }
            return store
        }
    }

    private static func openMenu(in view: NSView, label: String) throws -> NSMenu {
        let popup = try require(findPopup(in: view, label: label), "cannot find \(label) popup")
        let menu = try require(popup.menu, "cannot find \(label) menu")
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu
    }

    private static func findPopup(in view: NSView, label: String) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityLabel() == label { return popup }
        return view.subviews.lazy.compactMap { findPopup(in: $0, label: label) }.first
    }

    private static func submenu(_ title: String, in menu: NSMenu) throws -> NSMenu {
        try require(menu.item(withTitle: title)?.submenu, "cannot find \(title) submenu")
    }

    private static func perform(_ title: String, in menu: NSMenu) throws {
        let index = menu.indexOfItem(withTitle: title)
        try expect(index >= 0 && menu.item(at: index)?.isEnabled == true, "cannot perform \(title)")
        menu.performActionForItem(at: index)
    }

    private static func promptHost() -> NSWindow {
        let host = NSWindow(contentRect: .init(x: 0, y: 0, width: 680, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        host.orderFront(nil)
        return host
    }

    @discardableResult
    private static func withPrompt(reply: NSApplication.ModalResponse, text: String? = nil, containing: String? = nil,
                                   required: Bool = true, followUp: String? = nil, action: () throws -> Void) throws -> Bool {
        let owner = promptHost()
        ExportPresentation.testOwner = owner
        defer { ExportPresentation.testOwner = nil; owner.orderOut(nil) }
        try action()
        if required { try waitFor("expected a sheet on the export window") { owner.attachedSheet != nil } }
        guard let window = owner.attachedSheet else { return false }
        try expect(NSApp.modalWindow == nil, "preset prompt blocked the application")
        let fields = window.contentView.map { textFields(in: $0) } ?? []
        if let text {
            let input = try require(fields.first { $0.accessibilityLabel() == nameLabel }, "missing name input")
            input.stringValue = text
            (input.currentEditor() as? NSTextView)?.string = text
            window.endEditing(for: input)
        }
        if let containing {
            try expect(fields.contains { $0.stringValue.contains(containing) }, "alert did not name the unavailable asset")
        }
        owner.endSheet(window, returnCode: reply)
        try waitFor("prompt did not detach") { !owner.sheets.contains(window) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if let followUp {
            try waitFor("duplicate name warning did not appear") { owner.attachedSheet != nil }
            let warning = try require(owner.attachedSheet, "missing warning")
            try expect(warning.contentView.map { textFields(in: $0).contains { $0.stringValue.contains(followUp) } } == true,
                       "duplicate warning did not show the conflicting name")
            owner.endSheet(warning, returnCode: .alertFirstButtonReturn)
            try waitFor("warning did not detach") { owner.sheets.isEmpty }
        }
        return true
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

}
#endif
