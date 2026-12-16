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

struct DeliveryFolder: Codable {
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
        menu.removeAllItems()
        let folders = saved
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
            let reviewed = review().identities
            let expected = Self.deliverySnapshot(urls)
            let extras = CopySidecars.find(urls)
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self else { return }
                self.isProcessing = false
                guard let window, self.view.window === window, self.canCopyToFavorite else { return }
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
