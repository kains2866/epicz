import AppKit
import ImageIO
import UniformTypeIdentifiers

/// One explicitly requested rendition. Keep its staging file alive through the last background read.
@MainActor
final class LibraryPhotoExport {
    private final class PreparedFile: Sendable {
        let url: URL
        init(_ url: URL) { self.url = url }
        deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    private let publication = ImageExporter.Publication()
    private var cancelDownload: (() -> Void)?
    private(set) var sheet: SinglePhotoExportPanel?

    @discardableResult
    func cancel() -> Bool {
        guard publication.cancel() else { return false }
        cancelDownload?()
        cancelDownload = nil
        sheet?.cancel()
        sheet = nil
        return true
    }

    func begin(item: LibraryImageItem, provider: LibraryDetailsProviding, mode: SinglePhotoExportPanel.Mode,
               in window: NSWindow, directory: URL?, initialLUT: @escaping () throws -> EpiczExportPreset.LUT?,
               isCurrent: @escaping () -> Bool,
               completion: @escaping (Result<String?, Error>) -> Void) {
        begin(mode: mode, in: window, directory: directory, initialLUT: initialLUT, isCurrent: isCurrent,
              validate: { try provider.validateCurrent(item) }, prepare: { provider.prepareCurrentFile(item: item, completion: $0) },
              completion: completion)
    }

    func beginDraft(item: LibraryImageItem, albumID: String?, input: LibraryEditingInput, image: CGImage,
                    provider: LibraryDetailsProviding, in window: NSWindow, directory: URL?, isCurrent: @escaping () -> Bool,
                    completion: @escaping (Result<String?, Error>) -> Void) {
        let validate: () throws -> Void = { try provider.validateCurrent(item, albumID: albumID) }
        begin(mode: .draft, in: window, directory: directory, initialLUT: { nil }, isCurrent: isCurrent,
              validate: validate, prepare: { [publication] deliver in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result {
                    guard !publication.isCancelled else { throw CancellationError() }
                    try validate()
                    guard !publication.isCancelled else { throw CancellationError() }
                    return try Self.stageDraft(image, metadataURL: input.metadataURL)
                }
                DispatchQueue.main.async { deliver(result) }
            }
            return {}
        }, completion: completion)
    }

    private func begin(mode: SinglePhotoExportPanel.Mode, in window: NSWindow, directory: URL?,
                       initialLUT: @escaping () throws -> EpiczExportPreset.LUT?, isCurrent: @escaping () -> Bool,
                       validate: @escaping () throws -> Void,
                       prepare: (@escaping (Result<URL, Error>) -> Void) -> () -> Void,
                       completion: @escaping (Result<String?, Error>) -> Void) {
        var replied = false
        var deliveredURL: URL?
        let cancel = prepare { [weak self, weak window] result in
            if replied {
                if case let .success(url) = result, url != deliveredURL { _ = PreparedFile(url) }
                return
            }
            replied = true
            self?.cancelDownload = nil
            let file = result.map { url in deliveredURL = url; return PreparedFile(url) }
            guard let self, !self.publication.isCancelled, let window, isCurrent() else { return }
            do {
                let prepared = try file.get()
                let sheet = try SinglePhotoExportPanel(source: prepared.url, directory: directory, mode: mode, initialLUT: initialLUT())
                sheet.accessory.allowsReplacement = false
                sheet.accessory.checkDestination = { [source = prepared.url] in try Self.checkDestination($0, source: source) }
                self.sheet = sheet
                sheet.begin(in: window) { [weak self] result in
                    guard let self, !self.publication.isCancelled, isCurrent() else { return }
                    self.sheet = nil
                    do {
                        guard let choice = try result.get() else { completion(.success(nil)); return }
                        let publication = self.publication
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = Result { try Self.write(prepared.url, choice: choice, publication: publication, validate: validate) }
                            DispatchQueue.main.async { if !publication.isCancelled && isCurrent() { completion(result) } }
                        }
                    } catch { completion(.failure(error)) }
                }
            } catch { completion(.failure(error)) }
        }
        if !replied { cancelDownload = cancel }
    }

    private nonisolated static func stageDraft(_ image: CGImage, metadataURL: URL?) throws -> URL {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("epicz-draft-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let url = directory.appendingPathComponent("Photo.tiff")
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
            else { throw LibraryEditingError.encoding }
            let properties = [kCGImagePropertyOrientation: CGImagePropertyOrientation.up.rawValue] as CFDictionary
            let metadata = metadataURL.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                .flatMap { ImageExporter.fixedMetadata(from: $0, width: image.width, height: image.height) }
            if let metadata { CGImageDestinationAddImageAndMetadata(writer, image, metadata, properties) }
            else { CGImageDestinationAddImage(writer, image, properties) }
            guard CGImageDestinationFinalize(writer) else { throw LibraryEditingError.encoding }
            return url
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
    }

    private nonisolated static func checkDestination(_ destination: URL, source: URL) throws {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let stage = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard !parent.pathComponents.starts(with: stage.pathComponents) else { throw CocoaError(.fileWriteNoPermission) }
    }

    private nonisolated static func write(_ source: URL, choice: SinglePhotoExportPanel.Choice,
                                          publication: ImageExporter.Publication, validate: () throws -> Void) throws -> String? {
        try checkDestination(choice.destination, source: source)
        var error: Error?
        guard let out = ImageExporter.exportCopy(from: source, to: choice.destination, uti: choice.uti, quality: choice.quality,
                                                 options: choice.options, tags: choice.tags, onLUTError: { error = $0 },
                                                 onWriteError: { error = $0 }, cancelled: { publication.isCancelled },
                                                 confirmed: choice.confirmed, validateBeforePublishing: {
                                                     try validate()
                                                     try checkDestination(choice.destination, source: source)
                                                 }, publication: publication, render: { $0 }) else {
            throw error ?? CocoaError(.fileWriteUnknown)
        }
        let fmt = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let name = choice.destination.lastPathComponent, bytes = fmt(Int64(out.data.count))
        if !out.limitMet, let limit = choice.options.maxBytes {
            return L10n.f("msg.exportedOver", "已导出 %1$@：%2$@，没能压到 %3$@ 以内，这已经是最小的了", name, bytes, fmt(limit))
        }
        let original = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? Int64) ?? 0
        return L10n.f("msg.exported", "已导出 %1$@：%2$@ → %3$@", name, fmt(original), bytes)
    }
}

extension SystemPhotoLibraryViewController {
    @objc func exportAs(_ sender: Any?) { beginExport(.export, sender: sender) }
    @objc func resizeAs(_ sender: Any?) { beginExport(.resize, sender: sender) }
    @objc func exportWithWatermark(_ sender: Any?) { beginExport(.watermark, sender: sender) }
    @objc func addBorder(_ sender: Any?) { beginExport(.border, sender: sender) }
    @objc func showExportPresets(_ sender: Any?) { beginExport(.presets, sender: sender) }

    func exportMenu(for item: LibraryImageItem) -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [(L10n.t("menu.exportAs", "导出为…"), #selector(exportAs(_:))),
                                (L10n.t("exp.preset.menu", "导出预设") + "…", #selector(showExportPresets(_:)))] {
            let command = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            command.target = self
            command.representedObject = item
        }
        menu.addItem(withTitle: L10n.t("lut.panel.title", "LUT 滤镜"), action: #selector(toggleLUTPanel(_:)), keyEquivalent: "").target = self
        return menu
    }
}
