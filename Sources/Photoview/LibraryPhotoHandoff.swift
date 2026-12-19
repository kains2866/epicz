import AppKit
import UniformTypeIdentifiers

/// One request for one saved asset revision. The recipient owns the published file.
@MainActor
final class LibraryPhotoHandoff {
    /// Hold the user's folder grant until Launch Services finishes opening the copy.
    final class FolderAccess {
        private let scoped: URL?
        init(_ folder: URL) { scoped = folder.startAccessingSecurityScopedResource() ? folder : nil }
        deinit { scoped?.stopAccessingSecurityScopedResource() }
    }

    private let cancelled = AtomicFlag()
    private var cancelDownload: (() -> Void)?
    var dismissPanel: (() -> Void)?

    func cancel() {
        cancelled.set()
        cancelDownload?()
        cancelDownload = nil
        dismissPanel?()
        dismissPanel = nil
    }

    func write(item: LibraryImageItem, albumID: String?, provider: LibraryDetailsProviding, folder: URL,
               completion: @escaping (Result<URL, Error>) -> Void) {
        let flag = cancelled
        var replied = false
        let cancel = PreparedLibraryFile.request(item, from: provider) { [weak self] result in
            replied = true
            self?.cancelDownload = nil
            LibraryFilePromise.writes.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { LibraryFilePromise.writes.leave() }
                let written = Result {
                    let file = try result.get()
                    defer { withExtendedLifetime(file) {} }
                    let stage = file.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    guard !folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(with: stage.pathComponents)
                    else { throw CocoaError(.fileWriteNoPermission) }
                    var name = file.url.lastPathComponent
                    var suffix = 2
                    while !flag.isSet {
                        let output = folder.appendingPathComponent(name)
                        do {
                            try ImageExporter.publishNewCopy(from: file.url, to: output, cancelled: { flag.isSet }) {
                                try provider.validateCurrent(item, albumID: albumID)
                            }
                            return output
                        } catch let error as CocoaError where error.code == .fileWriteFileExists {
                            let stem = file.url.deletingPathExtension().lastPathComponent
                            name = "\(stem) (\(suffix)).\(file.url.pathExtension)"
                            suffix += 1
                        }
                    }
                    throw CancellationError()
                }
                DispatchQueue.main.async { completion(written) }
            }
        }
        if !replied { cancelDownload = cancel }
    }
}

final class LibraryFilePromise: NSObject, NSFilePromiseProviderDelegate, NSDraggingSource, Sendable {
    static let writes = DispatchGroup()
    static let outstandingDrags = DispatchGroup()

    private final class DragLifetime {
        init() { outstandingDrags.enter() }
        deinit { outstandingDrags.leave() }
    }
    @MainActor private var lifetime: DragLifetime?
    private let file: PreparedLibraryFile
    private let item: LibraryImageItem
    private let albumID: String?
    private let provider: LibraryDetailsProviding

    init(file: PreparedLibraryFile, item: LibraryImageItem, albumID: String?, provider: LibraryDetailsProviding) {
        self.file = file
        self.item = item
        self.albumID = albumID
        self.provider = provider
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { lifetime = DragLifetime() }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if operation.isEmpty { lifetime = nil }
    }

    @MainActor func makeProvider() -> NSFilePromiseProvider {
        let type = UTType(filenameExtension: file.url.pathExtension) ?? .data
        let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        promise.userInfo = self // AppKit's delegate reference is weak, including after the drop.
        return promise
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        file.url.lastPathComponent
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        Self.writes.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                Self.writes.leave()
                DispatchQueue.main.async { self.lifetime = nil }
            }
            do {
                try ImageExporter.writePromisedCopy(from: file.url, to: url) {
                    try provider.validateCurrent(item, albumID: albumID)
                }
                completionHandler(nil)
            } catch { completionHandler(error) }
        }
    }
}

private struct LibraryOpenWithTarget {
    weak var viewer: SystemPhotoLibraryViewController?
    let application: URL?
    let asset: LibraryImageItem?
    let selection: [String]
}

extension SystemPhotoLibraryViewController: NSMenuDelegate {
    func handoffTitle(for action: Selector?) -> String {
        switch action {
        case #selector(revealInFinder(_:)): return L10n.t("photoLibrary.revealCopy", "导出副本并在 Finder 中显示…")
        case #selector(openInEditor(_:)): return L10n.t("photoLibrary.editCopy", "在外部编辑器中打开副本…")
        default: return L10n.t("photoLibrary.wallpaperCopy", "保存副本并设为桌面壁纸…")
        }
    }

    @objc func revealInFinder(_ sender: Any?) { if acceptsContext(sender) { beginHandoff(.reveal, sender: sender) } }
    @objc func setWallpaper(_ sender: Any?) { if acceptsContext(sender) { beginHandoff(.wallpaper, sender: sender) } }
    @objc func openInEditor(_ sender: Any?) {
        guard acceptsContext(sender) else { return }
        if let app = ViewerViewController.storedEditorAppURL { beginHandoff(.open(app), sender: sender) }
        else { chooseHandoffApp(remember: true, sender: sender) }
    }

    func acceptsOpenWith(_ sender: NSMenuItem) -> Bool {
        guard acceptsLibraryMenu(sender), acceptsContext(sender) else { return false }
        if let target = sender.representedObject as? LibraryOpenWithTarget {
            let context = ViewerCommandContext()
            return context.canOpenWith && context.photos === self && target.viewer === self && target.asset == selected &&
                target.selection == orderedSelectionIDs
        }
        return true
    }

    @objc func openCopyWith(_ sender: NSMenuItem) {
        guard acceptsOpenWith(sender) else { return }
        let application = (sender.representedObject as? LibraryContextTarget)?.application
            ?? (sender.representedObject as? LibraryOpenWithTarget)?.application
            ?? sender.representedObject as? URL
        if let application { beginHandoff(.open(application), sender: sender) }
        else { chooseHandoffApp(remember: false, sender: sender) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu is LibraryOpenWithMenu {
            populateOpenWithMenu(menu)
        } else if let rating = menu.items.first(where: { $0.identifier == LibraryPickMenu.ratingIdentifier }) {
            LibraryPickMenu.describe(rating, title: LibraryPickMenu.ratingTitle, reason: ratingUnavailableReason(for: rating))
        }
    }

    func populateOpenWithMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let action = #selector(openCopyWith(_:))
        let context = menu as? LibraryOpenWithMenu
        let asset = context?.asset
        // The specific container is only known after an explicit rendition request.
        for app in NSWorkspace.shared.urlsForApplications(toOpen: UTType.image) where app != Bundle.main.bundleURL {
            let item = menu.addItem(withTitle: ViewerViewController.appName(app), action: action, keyEquivalent: "")
            item.target = self
            if let asset { item.representedObject = LibraryContextTarget(viewer: self, asset: asset, action: action, application: app, menuTarget: context?.target) }
            else { item.representedObject = LibraryOpenWithTarget(viewer: self, application: app, asset: selected, selection: orderedSelectionIDs) }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let other = menu.addItem(withTitle: L10n.t("menu.openWithOther", "其他…"), action: action, keyEquivalent: "")
        other.target = self
        if let asset {
            other.representedObject = LibraryContextTarget(viewer: self, asset: asset, action: action, menuTarget: context?.target)
        } else {
            other.representedObject = LibraryOpenWithTarget(viewer: self, application: nil, asset: selected, selection: orderedSelectionIDs)
        }
    }
}

@MainActor
struct LibraryHandoffEndpoints {
    enum Action { case reveal, open(URL), wallpaper }

    var chooseFolder: (NSWindow, @escaping (URL?) -> Void) -> () -> Void = { window, done in
        let panel = NSOpenPanel()
        panel.message = L10n.t("photoLibrary.copyFolder", "选择保存照片副本的文件夹。")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.url : nil) }
        return { panel.cancel(nil) }
    }
    var deliver: (Action, URL, NSWindow, @escaping (Error?) -> Void) -> Void = { action, file, window, done in
        switch action {
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([file])
            done(nil)
        case let .open(app):
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init()) { _, error in
                DispatchQueue.main.async { done(error) }
            }
        case .wallpaper:
            do {
                guard let screen = window.screen ?? NSScreen.main else { throw CocoaError(.featureUnsupported) }
                try NSWorkspace.shared.setDesktopImageURL(file, for: screen)
                done(nil)
            } catch { done(error) }
        }
    }
}
