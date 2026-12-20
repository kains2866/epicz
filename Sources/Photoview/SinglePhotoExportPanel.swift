import AppKit
import UniformTypeIdentifiers

/// The source supplies pixels, metadata and the suggested filename. The initial save directory
/// is supplied independently because a Photos rendition lives in a private temporary directory.
@MainActor
final class SinglePhotoExportPanel {
    enum Mode { case export, resize, watermark, border, presets, draft }

    nonisolated static var copyTitle: String { L10n.t("menu.exportCopy", "导出副本…") }

    struct Choice {
        let destination: URL
        let confirmed: ImageExporter.ConfirmedDestination
        let uti: String
        let quality: Double
        let options: ExportOptions
        let tags: [String]
    }

    let panel = NSSavePanel()
    private(set) var accessory: ExportAccessory!
    private var estimateCancellation: AtomicFlag?
    private let estimateQueue = DispatchQueue(label: "epicz.single-export-estimate", qos: .userInitiated)
    private let source: URL
    private let turns: Int
    private let degrees: Double
    private let crop: Straighten.CropSpec?
    private let useViewerCache: Bool
    private var estimates = [String: String]()
    private let mode: Mode

    init(source: URL, directory: URL?, mode: Mode, initialLUT: EpiczExportPreset.LUT?,
         turns: Int = 0, degrees: Double = 0, crop: Straighten.CropSpec? = nil, useViewerCache: Bool = false) {
        self.source = source
        self.turns = turns
        self.degrees = degrees
        self.crop = crop
        self.useViewerCache = useViewerCache
        self.mode = mode
        let formats = BatchExportUI.exportFormats
        let defaults = UserDefaults.standard
        accessory = ExportAccessory(formats: formats.map(\.name), formatIndex: defaults.integer(forKey: "export.format"),
                                    quality: defaults.object(forKey: "export.quality") as? Double ?? 85,
                                    initialLUT: initialLUT, preselectWatermark: mode == .watermark) { [weak self] in self?.update() }
        let suffix: String
        let location = L10n.t("exp.message", "选择保存位置、文件名与格式")
        switch mode {
        case .resize:
            panel.title = L10n.t("exp.resizeTitle", "调整尺寸")
            panel.message = L10n.t("exp.resizeMessage", "填长边的像素数，导出一份缩小后的副本，原图不变")
            suffix = "-resized"
        case .draft:
            panel.title = SystemPhotoLibraryEditView.exportTitle
            panel.prompt = L10n.t("preset.confirm.export", "导出")
            panel.message = location
            suffix = "-draft"
        default:
            panel.title = Self.copyTitle
            panel.prompt = L10n.t("preset.confirm.export", "导出")
            let filter = L10n.t("exp.copy.lutHint", "可在 LUT 菜单中更改或移除副本的滤镜。")
            panel.message = "\(location)\n\(filter)"
            suffix = "-compressed"
        }
        if let directory { panel.directoryURL = directory }
        panel.accessoryView = accessory.view
        accessory.options.watermarkRow.presentation.savePanel = panel
        panel.delegate = accessory
        // The save service can return the first suggested URL while a later name change is in flight.
        let index = accessory.popup.indexOfSelectedItem
        let name = source.deletingPathExtension().lastPathComponent + suffix
        if formats.indices.contains(index) {
            panel.allowedContentTypes = [formats[index].uti]
            panel.nameFieldStringValue = name + "." + formats[index].ext
        } else {
            panel.nameFieldStringValue = name
        }
        accessory.setPhoto(url: source, turns: turns, degrees: degrees, crop: crop)
        if mode == .resize { accessory.options.focusLongEdge() }
        if mode == .border { accessory.options.enableBorder() }
        update()
    }

    func begin(in window: NSWindow, completion: @escaping (Result<Choice?, Error>) -> Void) {
        accessory.options.watermarkRow.presentation.host = window
        panel.beginSheetModal(for: window) { [self] response in
            let presentation = accessory.options.watermarkRow.presentation
            let hadChild = presentation.busy
            presentation.invalidate()
            accessory.preview.cancel()
            estimateCancellation?.set()
            guard !hadChild, response == .OK, let destination = panel.url else { completion(.success(nil)); return }
            do {
                try accessory.validateConfirmation()
                let index = accessory.popup.indexOfSelectedItem
                guard BatchExportUI.exportFormats.indices.contains(index),
                      BatchConvert.isSameFormat(destination, ext: BatchExportUI.exportFormats[index].ext),
                      panel.allowedContentTypes == [BatchExportUI.exportFormats[index].uti] else {
                    throw ExportConfirmationError.invalidFormat
                }
                let confirmed = try accessory.confirmedDestination ?? ImageExporter.confirmDestination(destination, source: source, allowReplacement: false)
                guard confirmed.url == destination else { throw CocoaError(.fileWriteUnknown) }
                let choice = Choice(destination: destination, confirmed: confirmed, uti: BatchExportUI.exportFormats[index].uti.identifier,
                                    quality: accessory.slider.doubleValue, options: accessory.options.options, tags: panel.tagNames ?? [])
                ExportOptions.saved = choice.options
                accessory.options.watermarkRow.rememberChoice()
                UserDefaults.standard.set(index, forKey: "export.format")
                UserDefaults.standard.set(choice.quality, forKey: "export.quality")
                completion(.success(choice))
            } catch { completion(.failure(error)) }
        }
        if mode == .presets { DispatchQueue.main.async { [weak self] in self?.accessory.focusPresetMenu() } }
    }

    func cancel() {
        accessory.options.watermarkRow.presentation.invalidate()
        estimateCancellation?.set()
        accessory.preview.cancel()
        panel.cancel(nil)
    }

    private func update() {
        guard let accessory else { return }
        estimateCancellation?.set()
        let index = accessory.popup.indexOfSelectedItem
        guard BatchExportUI.exportFormats.indices.contains(index), BatchExportUI.exportFormats[index].name == accessory.popup.titleOfSelectedItem else {
            accessory.slider.isEnabled = false
            accessory.estimateLabel.stringValue = ExportConfirmationError.invalidFormat.localizedDescription
            return
        }
        let format = BatchExportUI.exportFormats[index]
        if panel.allowedContentTypes != [format.uti] {
            let name: String? = panel.nameFieldStringValue
            panel.allowedContentTypes = [format.uti]
            if let name, !name.isEmpty {
                panel.nameFieldStringValue = (name as NSString).deletingPathExtension + "." + format.ext
            }
        }
        accessory.slider.isEnabled = format.uti != .png
        accessory.options.isPNG = format.uti == .png
        if let error = accessory.options.limitError {
            accessory.estimateLabel.stringValue = error.localizedDescription
            return
        }
        let flag = AtomicFlag()
        estimateCancellation = flag
        let options = accessory.options.options, quality = accessory.slider.doubleValue
        let key = "\(format.uti.identifier)|\(quality)|\(options)"
        let usesLUT = options.effect.map(EpiczLUTRendering.handlesExportToken) == true
        let provider = accessory.lutStoreProvider
        if !usesLUT, let cached = estimates[key] { accessory.estimateLabel.stringValue = cached; return }
        accessory.estimateLabel.stringValue = L10n.t("exp.estimating", "预计大小：计算中…")
        estimateQueue.asyncAfter(deadline: .now() + 0.3) { [source, turns, degrees, crop, useViewerCache, weak self] in
            guard !flag.isSet else { return }
            let decoded: CGImage?
            if useViewerCache && options.maxBytes == nil && options.maxLongEdge == nil { decoded = ImageLoader.shared.fullImage(for: source) }
            else { decoded = ImageLoader.decodedFull(url: source) }
            let rendered = decoded.flatMap { Straighten.applied(to: $0, turns: turns, degrees: degrees, crop: crop) }
            var failure: Error?
            let out = rendered.flatMap { image -> ImageExporter.Outcome? in
                do {
                    return try ImageExporter.encode(image, source: source, uti: format.uti.identifier, quality: quality,
                                                    options: options, lutStore: usesLUT ? provider() : nil,
                                                    onLUTError: { failure = $0 }, preview: true, cancelled: { flag.isSet })
                } catch { failure = error; return nil }
            }
            guard !flag.isSet else { return }
            let text: String
            let fmt = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            if let failure { text = ExportPreviewFailure(.filter, failure).localizedDescription }
            else if let out, let limit = options.maxBytes, !out.limitMet {
                text = L10n.f("exp.estimateOver", "预计大小： %1$@，仍超过 %2$@ 的限制", fmt(Int64(out.data.count)), fmt(limit))
            } else if let out, (options.maxBytes != nil && ImageExporter.isLossy(format.uti.identifier) && out.quality < Int(quality.rounded())) || options.maxLongEdge != nil {
                text = L10n.f("exp.estimateTuned", "预计大小： %1$@（质量 %2$d，长边 %3$d 像素）", fmt(Int64(out.data.count)), out.quality, max(out.width, out.height))
            } else { text = L10n.f("exp.estimate", "预计大小： %@", out.map { fmt(Int64($0.data.count)) } ?? "--") }
            let succeeded = out != nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !flag.isSet else { return }
                if succeeded && !usesLUT { self.estimates[key] = text }
                self.accessory.estimateLabel.stringValue = text
            }
        }
    }
}
