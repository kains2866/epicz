import AppKit

extension FolderCleanup.Rule {
    var title: String {
        switch self {
        case .unmarked: return L10n.t("menu.trashUnmarked", "没标记的移到废纸篓…")
        case .unrated: return L10n.t("menu.trashUnrated", "没评星的移到废纸篓…")
        case .outside: return L10n.t("folderCleanup.outside", "将多选以外的照片移到废纸篓…")
        }
    }
}

extension ViewerViewController {
    func canReviewFolderCleanup(_ sender: NSMenuItem) -> Bool {
        guard let rule = FolderCleanup.Rule(rawValue: sender.tag), canSelectByFilename,
              view.window?.attachedSheet == nil else { return false }
        return rule != .outside || stripPicked.count > 1
    }

    private var cleanupScope: FolderCleanup.Scope? {
        guard canSelectByFilename, let directory = folder.folderURL else { return nil }
        return .init(directory: directory, generation: folderGeneration,
                     visible: folder.items.map(\.url), known: folder.knownPhotoFiles, picked: Set(stripPicked))
    }

    @objc func reviewFolderCleanup(_ sender: NSMenuItem) {
        guard canReviewFolderCleanup(sender), let rule = FolderCleanup.Rule(rawValue: sender.tag),
              let scope = cleanupScope, let window = view.window else { return }
        checkCleanup(scope, rule: rule, window: window, confirming: nil)
    }

    // Serialize with pending mark/rating writes. Recheck viewer state on both
    // sides of the disk scan, including when a folder is reopened at the same URL.
    private func checkCleanup(_ scope: FolderCleanup.Scope, rule: FolderCleanup.Rule,
                              window: NSWindow, confirming preview: FolderCleanup?) {
        guard cleanupScope == scope, view.window === window else { flash(RawFileSafety.unverifiedMessage); return }
        isProcessing = true
        ratingQueue.async { [weak self] in
            let result: FolderCleanup?
            if let preview { result = preview.handoff(confirmed: true, current: scope) }
            else { result = FolderCleanup.scan(scope, rule) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProcessing = false
                guard self.view.window === window, window.isVisible, window.attachedSheet == nil,
                      self.cleanupScope == scope, let result else {
                    self.flash(RawFileSafety.unverifiedMessage)
                    return
                }
                if result.candidates.isEmpty {
                    self.flash(L10n.t("photoSearch.noResults", "没有匹配的照片"))
                } else if preview == nil {
                    self.presentCleanup(result, window: window)
                } else {
                    self.isProcessing = true
                    self.trashSelection(result.photos, selectedUnits: result.photos.map { [$0] },
                                        expected: result.expected, known: scope.known, restorePhoto: nil,
                                        folderGen: scope.generation, standaloneOnly: true)
                }
            }
        }
    }

    private func presentCleanup(_ preview: FolderCleanup, window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = preview.rule.title + " · " + L10n.f("cleanup.detail.count", "%d 张照片", preview.candidates.count)
        alert.informativeText = preview.scope.directory.path + "\n" + L10n.t("folderCleanup.scope",
            "只检查当前列表。保留多选、隐藏、配对、带 XMP 或元数据无法确认的照片。请核对下列文件的标记和星级。")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 220))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.font = .systemFont(ofSize: NSFont.systemFontSize)
        let marked = L10n.t("ui.marked", "已标记")
        text.string = preview.candidates.map { item in
            let name = item.url.lastPathComponent.debugDescription
            return "\(Rating.stars(item.rating))  \(item.marked ? marked : "")  \(name)"
        }.joined(separator: "\n")
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.t("menu.trash", "移到废纸篓")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.checkCleanup(preview.scope, rule: preview.rule, window: window, confirming: preview)
        }
    }
}
