import AppKit
import LibrarySelectionBatchCore

@MainActor
final class FilenameSelectionSheet: NSObject, NSTextViewDelegate {
    struct Photo: Equatable, Sendable {
        let url: URL
        let partner: URL?
    }

    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 392),
                                styleMask: [.titled], backing: .buffered, defer: false)
    private let input = NSTextView.scrollableTextView()
    private let output = NSTextView.scrollableTextView()
    private let apply = NSButton()
    private var snapshot: () -> [Photo]? = { nil }
    private var preview: (photos: [Photo], indices: [Int])?
    private var work: Task<Void, Never>?

    func present(in window: NSWindow, snapshot: @escaping () -> [Photo]?, select: @escaping ([Int]) -> Void) {
        self.snapshot = snapshot
        panel.title = L10n.t("namematch.title", "按文件名清单挑图")
        let hint = NSTextField(wrappingLabelWithString: L10n.t("nameSelect.hint", "输入文件名或完整尾号，用换行或逗号分隔。仅匹配当前列表中的照片。"))
        hint.frame = NSRect(x: 20, y: 332, width: 500, height: 42)
        let content = panel.contentView!
        content.addSubview(hint)
        for scroll in [input, output] {
            scroll.frame = NSRect(x: 20, y: scroll === input ? 224 : 64, width: 500, height: scroll === input ? 102 : 148)
            let text = scroll.documentView as! NSTextView
            text.isRichText = false
            text.isEditable = scroll === input
            text.font = .systemFont(ofSize: 13)
            text.textContainerInset = NSSize(width: 6, height: 8)
            text.isAutomaticDashSubstitutionEnabled = false
            text.isAutomaticQuoteSubstitutionEnabled = false
            text.isAutomaticSpellingCorrectionEnabled = false
            text.setAccessibilityLabel(scroll === input ? panel.title : L10n.t("wm.preview", "预览"))
            scroll.borderType = scroll === input ? .bezelBorder : .noBorder
            content.addSubview(scroll)
        }
        let editor = input.documentView as! NSTextView
        editor.delegate = self
        panel.initialFirstResponder = editor
        let cancel = NSButton(title: L10n.t("alert.cancel", "取消"), target: self, action: #selector(cancelSheet))
        cancel.keyEquivalent = "\u{1b}"
        apply.bezelStyle = .rounded
        apply.keyEquivalent = "\r"
        apply.keyEquivalentModifierMask = .command
        apply.target = self
        apply.action = #selector(confirm)
        let buttons = NSStackView(views: [cancel, apply])
        buttons.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(buttons)
        NSLayoutConstraint.activate([buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                                     buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)])
        display(L10n.t("namematch.placeholder", "例如：0123, 0156, DSC0208.JPG"))
        window.beginSheet(panel) { [self, weak window] response in
            work?.cancel()
            guard response == .OK, let preview else { return }
            // AppKit can call completion with the sheet still attached. Paging must be
            // available before applying a selection that also changes the displayed photo.
            DispatchQueue.main.async {
                guard let window, window.isVisible, window.attachedSheet == nil,
                      snapshot() == preview.photos else { return }
                select(preview.indices)
            }
        }
    }

    private func display(_ message: String) {
        let text = output.documentView as! NSTextView
        text.string = message
        text.scrollToBeginningOfDocument(nil)
        apply.isEnabled = preview != nil
        apply.title = L10n.f("nameSelect.apply", "选中 %d 张", preview?.indices.count ?? 0) + "  ⌘↩"
    }

    func textDidChange(_ notification: Notification) {
        refresh()
    }

    private func refresh(changed: Bool = false) {
        work?.cancel()
        preview = nil
        let text = (input.documentView as! NSTextView).string
        let notice = changed ? L10n.t("nameSelect.changed", "列表已变化，请重新核对。") + "\n" : ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            display(L10n.t("namematch.placeholder", "例如：0123, 0156, DSC0208.JPG"))
            return
        }
        display(notice + "…")
        work = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self else { return }
            guard let photos = snapshot() else { cancelSheet(); return }
            let result = await Self.match(text, photos)
            guard !Task.isCancelled else { return }
            var lines: [String] = []
            if !result.indices.isEmpty {
                preview = (photos, result.indices)
                let names = result.indices.map { photos[$0].url.lastPathComponent }.joined(separator: ", ")
                lines.append(L10n.f("namematch.found", "匹配到 %d 张照片", result.indices.count) + " · " + names)
            } else { lines.append(L10n.t("namematch.none", "没有找到匹配的照片")) }
            for (key, fallback, names) in [("nameSelect.ambiguous", "多项匹配", result.ambiguous),
                                           ("nameSelect.videos", "视频，暂不支持", result.videos),
                                           ("nameSelect.duplicates", "重复", result.duplicates)] where !names.isEmpty {
                lines.append("\(L10n.t(key, fallback)) (\(names.count)) · " + names.joined(separator: ", "))
            }
            if !result.missing.isEmpty {
                lines.append(L10n.f("namematch.unmatched", "未找到 %1$d 项：%2$@", result.missing.count, result.missing.joined(separator: ", ")))
            }
            display(notice + lines.joined(separator: "\n\n"))
        }
    }

    nonisolated private static func match(_ text: String, _ photos: [Photo]) async -> FilenameSelection {
        FilenameSelection(text, raw: CleanupUnit.rawExtensions, jpeg: RawFileSafety.jpegAliases, videos: Video.extensions) { add in
            for (i, photo) in photos.enumerated() {
                if Task.isCancelled { break }
                guard !photo.url.hasDirectoryPath else { continue }
                add(i, photo.url.lastPathComponent)
                if !Video.isVideo(photo.url), let partner = photo.partner { add(i, partner.lastPathComponent) }
            }
        }
    }

    @objc private func confirm() {
        guard let preview else { return }
        guard snapshot() == preview.photos else { refresh(changed: true); return }
        panel.sheetParent?.endSheet(panel, returnCode: .OK)
    }

    @objc private func cancelSheet() { panel.sheetParent?.endSheet(panel, returnCode: .cancel) }
}
