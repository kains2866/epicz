import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Owns the private directory returned by prepareCurrentFile through the last background read.
final class PreparedLibraryFile: Sendable {
    let url: URL
    let sizeSource: URL?
    convenience init(_ url: URL) { self.init(url, sizeSource: url) }
    init(_ url: URL, sizeSource: URL?) {
        self.url = url
        self.sizeSource = sizeSource
    }

    var sourceBytes: Int64? {
        guard let sizeSource else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: sizeSource.path))?[.size] as? Int64
    }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    @MainActor static func request(_ item: LibraryImageItem, from provider: LibraryDetailsProviding,
                                   completion: @escaping (Result<PreparedLibraryFile, Error>) -> Void) -> () -> Void {
        var replied = false
        var firstURL: URL?
        return provider.prepareCurrentFile(item: item) { result in
            if replied {
                if case let .success(url) = result, url != firstURL { _ = PreparedLibraryFile(url) }
                return
            }
            replied = true
            completion(result.map { url in firstURL = url; return PreparedLibraryFile(url) })
        }
    }
}

/// One explicitly requested rendition. Keep its staging file alive through the last background read.
@MainActor
final class LibraryPhotoExport {

    private let publication = ImageExporter.Publication()
    private var cancelDownload: (() -> Void)?
    private var presentWhenValidated: (() -> Void)?
    private var suspended = false
    private(set) var sheet: SinglePhotoExportPanel?

    func setSuspended(_ value: Bool) {
        suspended = value
        publication.setSuspended(value)
        if !value {
            let present = presentWhenValidated
            presentWhenValidated = nil
            present?()
        }
    }

    @discardableResult
    func cancel() -> Bool {
        guard publication.cancel() else { return false }
        cancelDownload?()
        cancelDownload = nil
        presentWhenValidated = nil
        sheet?.cancel()
        sheet = nil
        return true
    }

    func begin(item: LibraryImageItem, albumID: String?, provider: LibraryDetailsProviding, mode: SinglePhotoExportPanel.Mode,
               in window: NSWindow, directory: URL?, initialLUT: @escaping () throws -> EpiczExportPreset.LUT?,
               isCurrent: @escaping () -> Bool,
               completion: @escaping (Result<String?, Error>) -> Void) {
        begin(mode: mode, in: window, directory: directory, initialLUT: initialLUT, isCurrent: isCurrent,
              validate: { try provider.validateCurrent(item, albumID: albumID) }, prepare: { PreparedLibraryFile.request(item, from: provider, completion: $0) },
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
                    return try Self.stageDraft(image, metadataURL: input.metadataURL, filename: input.originalFilename)
                }
                DispatchQueue.main.async { deliver(result) }
            }
            return {}
        }, completion: completion)
    }

    private func begin(mode: SinglePhotoExportPanel.Mode, in window: NSWindow, directory: URL?,
                       initialLUT: @escaping () throws -> EpiczExportPreset.LUT?, isCurrent: @escaping () -> Bool,
                       validate: @escaping () throws -> Void,
                       prepare: (@escaping (Result<PreparedLibraryFile, Error>) -> Void) -> () -> Void,
                       completion: @escaping (Result<String?, Error>) -> Void) {
        var replied = false
        let cancel = prepare { [weak self, weak window] file in
            replied = true
            self?.cancelDownload = nil
            guard let self else { return }
            let present = { [weak self, weak window] in
                guard let self, !self.publication.isCancelled, let window, isCurrent() else { return }
                do {
                    let prepared = try file.get()
                    let sheet = try SinglePhotoExportPanel(source: prepared.url, directory: directory, mode: mode, initialLUT: initialLUT())
                    sheet.accessory.allowsReplacement = false
                    sheet.accessory.checkDestination = { [weak self, source = prepared.url] destination in
                        guard let self, !self.suspended, isCurrent() else {
                            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: L10n.t("photoLibrary.loading", "正在载入…")])
                        }
                        try Self.checkDestination(destination, source: source)
                    }
                    self.sheet = sheet
                    sheet.begin(in: window) { [weak self] result in
                        guard let self, !self.publication.isCancelled, isCurrent() else { return }
                        self.sheet = nil
                        do {
                            guard let choice = try result.get() else { completion(.success(nil)); return }
                            let publication = self.publication
                            SystemPhotoLibraryEditing.writes.enter()
                            DispatchQueue.global(qos: .userInitiated).async {
                                let result = Result { try Self.write(prepared, choice: choice, publication: publication, validate: validate) }
                                DispatchQueue.main.async {
                                    defer { SystemPhotoLibraryEditing.writes.leave() }
                                    if !publication.isCancelled && isCurrent() { completion(result) }
                                }
                            }
                        } catch { completion(.failure(error)) }
                    }
                } catch { completion(.failure(error)) }
            }
            if self.suspended { self.presentWhenValidated = present }
            else { present() }
        }
        if !replied { cancelDownload = cancel }
    }

    nonisolated static func stageDraft(_ image: CGImage, metadataURL: URL?, filename: String?) throws -> PreparedLibraryFile {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("epicz-draft-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let stem = ((filename ?? "") as NSString).deletingPathExtension
            let safeStem = stem.isEmpty || stem.hasPrefix(".") || stem.contains("/") || stem.utf8.count > 200 ||
                stem.rangeOfCharacter(from: .controlCharacters) != nil ? "Photo" : stem
            let url = directory.appendingPathComponent(safeStem).appendingPathExtension("tiff")
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
            else { throw LibraryEditingError.encoding }
            let properties = [kCGImagePropertyOrientation: CGImagePropertyOrientation.up.rawValue] as CFDictionary
            let metadata = metadataURL.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                .flatMap { ImageExporter.fixedMetadata(from: $0, width: image.width, height: image.height) }
            if let metadata { CGImageDestinationAddImageAndMetadata(writer, image, metadata, properties) }
            else { CGImageDestinationAddImage(writer, image, properties) }
            guard CGImageDestinationFinalize(writer) else { throw LibraryEditingError.encoding }
            return PreparedLibraryFile(url, sizeSource: metadataURL)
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

    private nonisolated static func write(_ prepared: PreparedLibraryFile, choice: SinglePhotoExportPanel.Choice,
                                          publication: ImageExporter.Publication, validate: () throws -> Void) throws -> String? {
        let source = prepared.url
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
        guard let original = prepared.sourceBytes, original > 0 else { return "\(name) (\(bytes))" }
        return L10n.f("msg.exported", "已导出 %1$@：%2$@ → %3$@", name, fmt(original), bytes)
    }
}

final class LibraryOpenWithMenu: NSMenu {
    var asset: LibraryImageItem?
    var target: LibraryMenuTarget?
}

struct LibraryContextTarget {
    weak var viewer: SystemPhotoLibraryViewController?
    let asset: LibraryImageItem
    let action: Selector
    var application: URL?
    /// Set for a filmstrip right-click: the clicked member, which may differ from the displayed asset.
    var menuTarget: LibraryMenuTarget?
    var batchScope: LibraryBatchScope?

    /// The library command wrapped by `item`, whether it is routed through the context dispatcher or direct.
    static func command(_ action: Selector, in item: NSMenuItem) -> Bool {
        let origin = item.representedObject as? LibraryContextTarget
        return origin?.action == action || item.action == action
    }
}

extension SystemPhotoLibraryViewController {
    @objc func exportAs(_ sender: Any?) { beginExport(.export, sender: sender) }
    @objc func resizeAs(_ sender: Any?) { beginExport(.resize, sender: sender) }
    @objc func exportWithWatermark(_ sender: Any?) { beginExport(.watermark, sender: sender) }
    @objc func addBorder(_ sender: Any?) { beginExport(.border, sender: sender) }
    @objc func showExportPresets(_ sender: Any?) { beginExport(.presets, sender: sender) }

    /// `target` is set for a filmstrip right-click so copy commands resolve the clicked member,
    /// which may differ from the displayed asset in a multi-selection.
    func contextMenu(for asset: LibraryImageItem, target: LibraryMenuTarget? = nil) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, target: LibraryMenuTarget? = nil, scope: LibraryBatchScope? = nil) {
            let command = menu.addItem(withTitle: title, action: #selector(performLibraryContextCommand(_:)), keyEquivalent: "")
            command.target = self
            command.representedObject = LibraryContextTarget(viewer: self, asset: asset, action: action,
                                                             menuTarget: target, batchScope: scope)
        }
        if asset.isVideo {
            add(ShortcutAction.playVideo.title, #selector(toggleVideoPlayback(_:)), target: target)
            return menu
        }
        if target == nil {
            add(ShortcutAction.slideshow.title, #selector(toggleSlideshow(_:)))
        }
        if asset.isLivePhoto {
            add(ShortcutAction.playLive.title, #selector(playLivePhoto(_:)), target: target)
            add(LiveEditSheet.title, #selector(editLivePhoto(_:)), target: target)
        }
        if hasPair(for: asset) {
            add(ShortcutAction.switchPair.title, #selector(switchRawJPEGMember(_:)), target: target)
            if !canUseSavedStill {
                add(L10n.t("photoLibrary.showSaved", "显示已保存的照片"), #selector(showSavedPhoto(_:)), target: target)
            }
        }
        let scope = batchScope(target: target)
        let commands = exportCommands(nil)
        add(commands.title(for: .export), #selector(exportAs(_:)), scope: scope)
        add(commands.title(for: .presets), #selector(showExportPresets(_:)), scope: scope)
        add(L10n.t("menu.share", "分享…"), #selector(shareCurrent(_:)), scope: scope)
        if asset.isLivePhoto { add(LiveShare.title, #selector(shareLivePhoto(_:)), scope: scope) }
        if let scope, scope.members.count > 1 {
            add(L10n.f("photoLibrary.batch.copyNames", "复制选中的 %d 个文件名", scope.members.count),
                #selector(copySelectedNames(_:)), scope: scope)
        }
        add(LibraryOriginalPanel.title, #selector(exportOriginalResources(_:)), target: target)
        add(L10n.t("lut.panel.title", "LUT 滤镜"), #selector(toggleLUTPanel(_:)))
        menu.addItem(.separator())
        for action in [#selector(revealInFinder(_:)), #selector(openInEditor(_:)), #selector(setWallpaper(_:))] {
            add(handoffTitle(for: action), action, target: target)
        }
        let openWith = menu.addItem(withTitle: L10n.t("menu.openWith", "打开方式"), action: nil, keyEquivalent: "")
        let applications = LibraryOpenWithMenu()
        applications.asset = asset
        applications.target = target
        applications.delegate = self
        openWith.submenu = applications
        for (command, action) in [(ShortcutAction.histogram, #selector(toggleHistogram(_:))),
                                  (.clipping, #selector(toggleClipping(_:))),
                                  (.focusPeaking, #selector(toggleFocusPeaking(_:))),
                                  (.afPoint, #selector(toggleAFPoint(_:)))] {
            add(command.title, action)
        }
        addCopyCommands(to: menu, item: asset, target: target)
        menu.addItem(.separator())
        add(L10n.t("menu.compare2", "并排对比 2 张"), #selector(toggleCompare(_:)), target: target)
        add(L10n.t("menu.compare4", "并排对比 4 张"), #selector(toggleCompare4(_:)), target: target)
        add(L10n.t("menu.beforeAfter", "修图前后对比"), #selector(toggleBeforeAfter(_:)), target: target)
        addPicksCommands(to: menu, target: target)
        appendMembershipCommands(to: menu, target: target)
        appendDeletionCommand(to: menu, item: asset, target: target)
        return menu
    }
}
