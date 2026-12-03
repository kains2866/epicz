import AppKit

/// Owns the private directory returned by prepareCurrentFile through the last background read.
final class PreparedLibraryFile: Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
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

@MainActor
final class LibraryPhotoExport {

    private let cancelled = AtomicFlag()
    private var cancelDownload: (() -> Void)?
    private(set) var sheet: SinglePhotoExportPanel?

    func cancel() {
        cancelled.set()
        cancelDownload?()
        cancelDownload = nil
        sheet?.cancel()
        sheet = nil
    }

    func begin(item: LibraryImageItem, provider: LibraryDetailsProviding, mode: SinglePhotoExportPanel.Mode,
               in window: NSWindow, directory: URL?, initialLUT: @escaping () throws -> EpiczExportPreset.LUT?,
               isCurrent: @escaping () -> Bool,
               completion: @escaping (Result<String?, Error>) -> Void) {
        var replied = false
        let cancel = PreparedLibraryFile.request(item, from: provider) { [weak self, weak window] file in
            replied = true
            self?.cancelDownload = nil
            guard let self, !self.cancelled.isSet, let window, isCurrent() else { return }
            do {
                let prepared = try file.get()
                let sheet = try SinglePhotoExportPanel(source: prepared.url, directory: directory, mode: mode, initialLUT: initialLUT())
                sheet.accessory.allowsReplacement = false
                sheet.accessory.checkDestination = { [source = prepared.url] in try Self.checkDestination($0, source: source) }
                self.sheet = sheet
                sheet.begin(in: window) { [weak self] result in
                    guard let self, !self.cancelled.isSet, isCurrent() else { return }
                    self.sheet = nil
                    do {
                        guard let choice = try result.get() else { completion(.success(nil)); return }
                        let flag = self.cancelled
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = Result { try Self.write(prepared.url, choice: choice, flag: flag) { try provider.validateCurrent(item) } }
                            DispatchQueue.main.async { if !flag.isSet && isCurrent() { completion(result) } }
                        }
                    } catch { completion(.failure(error)) }
                }
            } catch { completion(.failure(error)) }
        }
        if !replied { cancelDownload = cancel }
    }

    private nonisolated static func checkDestination(_ destination: URL, source: URL) throws {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let stage = source.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard !parent.pathComponents.starts(with: stage.pathComponents) else { throw CocoaError(.fileWriteNoPermission) }
    }

    private nonisolated static func write(_ source: URL, choice: SinglePhotoExportPanel.Choice, flag: AtomicFlag,
                                          validate: () throws -> Void) throws -> String? {
        try checkDestination(choice.destination, source: source)
        var error: Error?
        guard let out = ImageExporter.exportCopy(from: source, to: choice.destination, uti: choice.uti, quality: choice.quality,
                                                 options: choice.options, tags: choice.tags, onLUTError: { error = $0 },
                                                 onWriteError: { error = $0 }, cancelled: { flag.isSet },
                                                 confirmed: choice.confirmed, validateBeforePublishing: {
                                                     try validate()
                                                     try checkDestination(choice.destination, source: source)
                                                 }, render: { $0 }) else {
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

final class LibraryOpenWithMenu: NSMenu {
    var asset: LibraryImageItem?
}

struct LibraryContextTarget {
    weak var viewer: SystemPhotoLibraryViewController?
    let asset: LibraryImageItem
    let action: Selector
    var application: URL?
    /// Set for a filmstrip right-click: the clicked member, which may differ from the displayed asset.
    var menuTarget: LibraryMenuTarget?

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
        for (title, action) in [(L10n.t("menu.exportAs", "导出为…"), #selector(exportAs(_:))),
                                (L10n.t("exp.preset.menu", "导出预设") + "…", #selector(showExportPresets(_:))),
                                (L10n.t("lut.panel.title", "LUT 滤镜"), #selector(toggleLUTPanel(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        for action in [#selector(revealInFinder(_:)), #selector(openInEditor(_:)), #selector(setWallpaper(_:))] {
            menu.addItem(withTitle: handoffTitle(for: action), action: action, keyEquivalent: "").target = self
        }
        let openWith = menu.addItem(withTitle: L10n.t("menu.openWith", "打开方式"), action: nil, keyEquivalent: "")
        let applications = LibraryOpenWithMenu()
        applications.asset = asset
        applications.delegate = self
        openWith.submenu = applications
        for (command, action) in [(ShortcutAction.histogram, #selector(toggleHistogram(_:))),
                                  (.clipping, #selector(toggleClipping(_:))),
                                  (.focusPeaking, #selector(toggleFocusPeaking(_:)))] {
            menu.addItem(withTitle: command.title, action: action, keyEquivalent: "").target = self
        }
        for item in menu.items where !item.isSeparatorItem && item.submenu == nil {
            if let action = item.action {
                item.representedObject = LibraryContextTarget(viewer: self, asset: asset, action: action)
                item.action = #selector(performLibraryContextCommand(_:))
            }
        }
        addCopyCommands(to: menu, item: asset, target: target)
        return menu
    }
}
