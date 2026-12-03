import AppKit

@MainActor
final class LibraryPhotoClipboard: NSObject {
    private let canvas: ZoomableImageView
    private(set) var liveText: LiveTextController?
    var pasteboard: NSPasteboard = .general
    var recognize = TextRecognition.recognizeLines
    private var generation = 0
    private var cancelRequest: (() -> Void)?

    init(canvas: ZoomableImageView) { self.canvas = canvas }

    var image: CGImage? { canvas.isShowingDraft ? nil : canvas.currentImage }

    func configure() {
        guard TextRecognition.liveTextSupported else { return }
        let overlay = LiveTextController(imageView: canvas)
        liveText = overlay
        canvas.onImageFrameChange = { [weak overlay] in overlay?.imageFrameChanged() }
        canvas.ignoresDoubleClick = { [weak overlay] in overlay?.hasInteractiveItem(at: $0) == true }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged(_:)),
                                               name: SettingsWindowController.didChange, object: nil)
    }

    @objc private func settingsChanged(_ note: Notification) {
        if note.userInfo?["what"] as? String == "liveText" { scheduleAnalysis() }
    }

    func scheduleAnalysis() {
        guard let liveText else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(analyze), object: nil)
        if TextRecognition.autoAnalyze && image != nil {
            perform(#selector(analyze), with: nil, afterDelay: 0.5)
        } else { liveText.reset() }
    }

    @objc private func analyze() {
        if TextRecognition.autoAnalyze, let image { liveText?.analyze(image) }
    }

    func reset() {
        cancel()
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(analyze), object: nil)
        liveText?.reset()
    }

    func cancel() {
        generation += 1
        let cancel = cancelRequest
        cancelRequest = nil
        cancel?()
    }

    /// Metadata and OCR can complete after a later Copy (including one in another app).
    func copyText(whileCurrent: @escaping () -> Bool,
                  request: (@escaping (String?) -> Void) -> (() -> Void)?) {
        cancel()
        let started = generation, change = pasteboard.changeCount
        let cancellation = request { [weak self] text in
            guard let self, self.generation == started else { return }
            self.generation += 1
            self.cancelRequest = nil
            guard whileCurrent(), self.pasteboard.changeCount == change, let text, !text.isEmpty else { return }
            self.pasteboard.clearContents()
            self.pasteboard.setString(text, forType: .string)
        }
        if started == generation { cancelRequest = cancellation }
    }
}

extension SystemPhotoLibraryViewController {
    func copyMenu(for item: LibraryImageItem) -> NSMenu {
        let menu = NSMenu()
        func add(_ key: String, _ title: String, _ action: Selector) {
            let command = menu.addItem(withTitle: L10n.t(key, title), action: action, keyEquivalent: "")
            command.target = self
            command.representedObject = item
        }
        add("menu.copyImage", "复制图片", #selector(copyImage(_:)))
        add("menu.copyNames", "拷贝文件名", #selector(copyFileNames(_:)))
        if TextRecognition.isAvailable { add("menu.copyText", "复制图中全部文字", #selector(copyAllText(_:))) }
        return menu
    }

    func canCopy(_ action: Selector?, sender: Any?) -> Bool {
        guard let item = copyItem else { return false }
        if let origin = (sender as? NSMenuItem)?.representedObject as? LibraryImageItem, origin != item { return false }
        if action == #selector(copyFileNames(_:)) { return true }
        if action == #selector(copyAllText(_:)), !TextRecognition.isAvailable { return false }
        return clipboard.image != nil
    }

    @objc func copy(_ sender: Any?) {
        guard canCopy(#selector(copy(_:)), sender: sender) else { return }
        if let liveText = clipboard.liveText, liveText.hasTextSelection {
            clipboard.cancel()
            liveText.copySelection(to: clipboard.pasteboard)
        } else { copyImage(sender) }
    }

    @objc func copyImage(_ sender: Any?) {
        guard canCopy(#selector(copyImage(_:)), sender: sender), let image = clipboard.image else { return }
        clipboard.cancel()
        clipboard.pasteboard.clearContents()
        clipboard.pasteboard.writeObjects([NSImage(cgImage: image, size: .zero)])
    }

    @objc func copyFileNames(_ sender: Any?) {
        guard canCopy(#selector(copyFileNames(_:)), sender: sender), let item = copyItem else { return }
        clipboard.copyText(whileCurrent: { [weak self] in self?.copyItem == item }) { finish in
            details.details(item: item) { finish($0?.filename) }
        }
    }

    @objc func copyAllText(_ sender: Any?) {
        guard canCopy(#selector(copyAllText(_:)), sender: sender), let item = copyItem, let image = clipboard.image else { return }
        clipboard.copyText(whileCurrent: { [weak self] in self?.copyItem == item }) { finish in
            if let transcript = clipboard.liveText?.transcript {
                finish(TextRecognition.lines(of: transcript).joined(separator: "\n"))
            } else {
                clipboard.recognize(image) { finish($0.joined(separator: "\n")) }
            }
            return nil
        }
    }
}
