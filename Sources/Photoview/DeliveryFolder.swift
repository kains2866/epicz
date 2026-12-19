import AppKit

/// Additional sidecars belong only to the confirmed copy, never to move, rename or Trash.
struct CopySidecars {
    var files: [URL: [URL]] = [:]
    var conflicts: [URL] = []
    var identities: [URL: RawFileSafety.FileIdentity] = [:]

    static func find(_ urls: [URL]) -> Self {
        var result = Self()
        for (directory, selection) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
            guard let inventory = RawFileSafety.Directory(at: directory) else { continue }
            let originals = inventory.files.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
            let names = Dictionary(grouping: originals, by: { $0.lastPathComponent.lowercased() })
            let stems = Dictionary(grouping: originals, by: RawFileSafety.stem)
            let selected = Set(selection.map(\.lastPathComponent))
            let extras = inventory.files.filter { ["dop", "pp3"].contains($0.pathExtension.lowercased()) }
            let duplicates = Dictionary(grouping: extras, by: { $0.lastPathComponent.lowercased() })
            for entry in extras {
                let file = directory.appendingPathComponent(entry.lastPathComponent)
                let key = RawFileSafety.stem(file)
                let owners = (names[key] ?? []) + (stems[key] ?? [])
                guard owners.contains(where: { selected.contains($0.lastPathComponent) }) else { continue }
                guard owners.count == 1, let owner = owners.first,
                      duplicates[file.lastPathComponent.lowercased()]?.count == 1,
                      let stamp = RawFileSafety.FileIdentity(at: file) else { result.conflicts.append(file); continue }
                result.files[directory.appendingPathComponent(owner.lastPathComponent), default: []].append(file)
                result.identities[file] = stamp
            }
        }
        return result
    }
}

struct DeliveryFolder: Codable, Equatable {
    let url: URL
    private let bookmark: Data
    private let identity: RawFileSafety.FileIdentity

    init(_ directory: URL) throws {
        url = directory.resolvingSymlinksInPath().standardizedFileURL
        guard let id = RawFileSafety.FileIdentity(at: url, directory: true) else { throw CocoaError(.fileNoSuchFile) }
        identity = id
        bookmark = try url.bookmarkData()
    }

    // Never silently redirect a delivery to a moved folder or a replacement volume.
    func matches(_ directory: URL) -> Bool {
        directory.standardizedFileURL.path == url.path &&
            RawFileSafety.FileIdentity(at: directory, directory: true).map(identity.isSameFile(as:)) == true
    }

    var available: Bool {
        availableForReading && FileManager.default.isWritableFile(atPath: url.path)
    }

    var availableForReading: Bool {
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale) else { return false }
        return !stale && matches(resolved) && FileManager.default.isReadableFile(atPath: url.path)
    }

    static func hasSpace(for files: [URL], available: Int?) -> Bool {
        guard var remaining = available else { return true }
        for file in Set(files) {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            guard size <= remaining else { return false }
            remaining -= size
        }
        return true
    }

    private static let key = "deliveryFolders"
    static var saved: [Self] {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func populate(_ menu: NSMenu) {
        MainActor.assumeIsolated { populate(menu, folders: saved, cache: .shared) }
    }

    @MainActor static func populate(_ menu: NSMenu, folders: [Self], cache: DeliveryAvailability) {
        menu.removeAllItems()
        let remove = NSMenu(title: L10n.t("delivery.remove", "移出常用文件夹"))
        #if !FLIPIC_PRO
        let compare = NSMenu(title: L10n.t("menu.beforeAfter", "修图前后对比"))
        #endif
        for folder in folders {
            let path = (folder.url.path as NSString).abbreviatingWithTildeInPath
            let copy = menu.addItem(withTitle: path + "…", action: #selector(ViewerViewController.copyToFavorite(_:)), keyEquivalent: "")
            copy.representedObject = folder
            #if !FLIPIC_PRO
            compare.addItem(withTitle: path, action: #selector(ViewerViewController.compareDelivery(_:)), keyEquivalent: "").representedObject = folder
            #endif
            remove.addItem(withTitle: path, action: #selector(ViewerViewController.removeFavoriteFolder(_:)), keyEquivalent: "").representedObject = folder
        }
        if !folders.isEmpty { menu.addItem(.separator()) }
        #if !FLIPIC_PRO
        if !folders.isEmpty { menu.addItem(withTitle: compare.title, action: nil, keyEquivalent: "").submenu = compare }
        #endif
        menu.addItem(withTitle: L10n.t("delivery.add", "添加常用文件夹…"), action: #selector(ViewerViewController.addFavoriteFolder(_:)), keyEquivalent: "")
        if !folders.isEmpty { menu.addItem(withTitle: remove.title, action: nil, keyEquivalent: "").submenu = remove }
        cache.refresh(menu, folders: folders)
    }
}

/// Only the probe touches a volume. Menu validation reads the last result for this exact bookmark.
@MainActor final class DeliveryAvailability: NSObject {
    enum Access {
        case checking, unavailable, readOnly, writable

        var label: String {
            switch self {
            case .checking: return L10n.t("delivery.checking", "正在检查…")
            case .unavailable: return L10n.t("delivery.offline", "无法访问")
            case .readOnly: return L10n.t("delivery.readOnly", "只读")
            case .writable: return ""
            }
        }
    }

    private struct Entry {
        let folder: DeliveryFolder
        let request = UUID()
        var access = Access.checking
        var checked = Date.distantPast
    }

    static let shared = DeliveryAvailability()
    private weak var menu: NSMenu?
    private var entries: [URL: Entry] = [:]
    private let probe: (DeliveryFolder, @escaping (Access) -> Void) -> Void

    init(probe: @escaping (DeliveryFolder, @escaping (Access) -> Void) -> Void = { folder, reply in
        DispatchQueue.global(qos: .utility).async {
            let access: Access = !folder.availableForReading ? .unavailable :
                (FileManager.default.isWritableFile(atPath: folder.url.path) ? .writable : .readOnly)
            DispatchQueue.main.async { reply(access) }
        }
    }) {
        self.probe = probe
        super.init()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumeChanged(_:)), name: name, object: nil)
        }
    }

    @objc private func volumeChanged(_ notification: Notification) { invalidate() }

    func invalidate() {
        let folders = entries.values.map(\.folder)
        entries.removeAll()
        if let menu { refresh(menu, folders: folders) }
    }

    func refresh(_ menu: NSMenu, folders: [DeliveryFolder]) {
        self.menu = menu
        let urls = Set(folders.map(\.url))
        entries = entries.filter { urls.contains($0.key) }
        for folder in folders {
            if let entry = entries[folder.url], entry.folder == folder,
               entry.access == .checking || Date().timeIntervalSince(entry.checked) < 5 { continue }
            let entry = Entry(folder: folder)
            entries[folder.url] = entry
            probe(folder) { [weak self] access in
                guard let self, self.entries[folder.url]?.request == entry.request else { return }
                self.entries[folder.url]?.access = access
                self.entries[folder.url]?.checked = Date()
                self.updateItems()
            }
        }
        updateItems()
    }

    func allows(_ item: NSMenuItem) -> Bool {
        guard let folder = item.representedObject as? DeliveryFolder else { return false }
        if item.action == #selector(ViewerViewController.removeFavoriteFolder(_:)) { return true }
        guard let entry = entries[folder.url], entry.folder == folder else { return false }
        #if !FLIPIC_PRO
        if item.action == #selector(ViewerViewController.compareDelivery(_:)) { return entry.access == .readOnly || entry.access == .writable }
        #endif
        return entry.access == .writable
    }

    private func updateItems() {
        guard let menu else { return }
        for list in [menu] + menu.items.compactMap(\.submenu) {
            for item in list.items {
                guard let folder = item.representedObject as? DeliveryFolder, let entry = entries[folder.url], entry.folder == folder else { continue }
                let path = (folder.url.path as NSString).abbreviatingWithTildeInPath
                let suffix = item.action == #selector(ViewerViewController.copyToFavorite(_:)) ? "…" : ""
                item.title = path + suffix + (entry.access == .writable ? "" : " · " + entry.access.label)
                item.isEnabled = allows(item)
            }
            list.update()
        }
    }
}

extension ViewerViewController {
    @objc func addFavoriteFolder(_ sender: NSMenuItem) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("preset.add", "添加")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let folder = try DeliveryFolder(url)
                DeliveryFolder.saved = [folder] + DeliveryFolder.saved.filter { $0.url.path != folder.url.path }
            } catch { self?.flash(error.localizedDescription) }
        }
    }

    @objc func removeFavoriteFolder(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? DeliveryFolder else { return }
        DeliveryFolder.saved.removeAll { $0.url == folder.url }
    }

    var canCopyToFavorite: Bool {
        mainViewerActive && cleanup == nil && folder.current != nil && !needsReselection && !isProcessing && view.window?.attachedSheet == nil
    }

    @objc func copyToFavorite(_ sender: NSMenuItem) {
        guard canCopyToFavorite, let destination = sender.representedObject as? DeliveryFolder,
              let window = view.window, let source = folder.current?.url.deletingLastPathComponent() else { return }
        let selection = actionURLs, generation = folderGeneration
        let urls = folder.withHiddenPartners(selection)
        let review = transferReview(urls)
        isProcessing = true
        ratingQueue.async { [weak self, weak window] in
            let available = destination.available
            let reviewed = review().identities
            let expected = Self.deliverySnapshot(urls)
            let extras = CopySidecars.find(urls)
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self else { return }
                self.isProcessing = false
                guard let window, self.view.window === window, self.canCopyToFavorite else { return }
                guard available else {
                    DeliveryAvailability.shared.invalidate()
                    self.flash(L10n.t("delivery.unavailable", "无法访问常用文件夹。请检查磁盘连接或重新添加文件夹。"))
                    return
                }
                guard let expected, expected == reviewed, self.folderGeneration == generation, self.actionURLs == selection,
                      self.folder.withHiddenPartners(selection) == urls else {
                    self.flash(RawFileSafety.unverifiedMessage); return
                }
                self.confirmDelivery(destination, in: window, selection: selection, urls: urls, source: source,
                                     generation: generation, expected: expected, extras: extras)
            }
        }
    }

    private func confirmDelivery(_ destination: DeliveryFolder, in window: NSWindow, selection: [URL], urls: [URL],
                                 source: URL, generation: Int, expected: [URL: RawFileSafety.FileIdentity], extras: CopySidecars) {
        let alert = NSAlert()
        alert.messageText = L10n.f("delivery.confirm", "复制所选的 %d 项？", selection.count)
        alert.informativeText = destination.url.path + "\n\n" + L10n.t("delivery.note", "一并复制配对和附属文件。同名文件会自动编号。")
        let options = ["dop", "pp3"].compactMap { ext -> NSButton? in
            let names = extras.identities.keys.filter { $0.pathExtension.lowercased() == ext }.map(\.lastPathComponent).sorted()
            guard !names.isEmpty else { return nil }
            let button = NSButton(checkboxWithTitle: ".\(ext) (\(names.count))", target: nil, action: nil)
            button.identifier = .init(ext)
            button.toolTip = names.joined(separator: "\n")
            return button
        }
        if !options.isEmpty {
            let stack = NSStackView(views: [NSTextField(labelWithString: L10n.t("pro.linked", "一起走的扩展名："))] + options)
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
        }
        if !extras.conflicts.isEmpty {
            alert.informativeText += "\n\n" + L10n.f("msg.batchFailed", "%d 个文件没能处理", extras.conflicts.count) + "\n" + extras.conflicts.prefix(5).map(\.lastPathComponent).joined(separator: "\n")
        }
        alert.addButton(withTitle: L10n.t("menu.copy", "拷贝"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            guard self.folderGeneration == generation, self.actionURLs == selection,
                  self.folder.withHiddenPartners(selection) == urls, !self.isProcessing else {
                self.flash(RawFileSafety.unverifiedMessage); return
            }
            let selected = Set(options.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue })
            let linked = extras.files.mapValues { $0.filter { selected.contains($0.pathExtension.lowercased()) } }.filter { !$0.value.isEmpty }
            let stamps = extras.identities.filter { selected.contains($0.key.pathExtension.lowercased()) }
            self.runFolderExport(urls, to: destination.url, from: source, move: false, known: [], expected: expected.merging(stamps) { first, _ in first },
                                 selectedCompanions: linked, folderGen: generation, favorite: destination)
        }
    }
}
