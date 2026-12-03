import AppKit
import Photos

/// A filmstrip menu has its own lifetime and may refer to a different asset than the canvas.
final class LibraryMenuTarget {
    let item: LibraryImageItem
    init(_ item: LibraryImageItem) { self.item = item }
}

@MainActor
final class LibraryPhotoClipboard: NSObject {
    private let canvas: ZoomableImageView
    private(set) var liveText: LiveTextController?
    var pasteboard: NSPasteboard = .general
    var recognize = TextRecognition.recognizeLines
    private var generation = 0
    private var cancelRequest: (() -> Void)?
    private var pendingTarget: LibraryMenuTarget?

    func invalidate(_ target: LibraryMenuTarget?) {
        if let target, target === pendingTarget { cancel() }
    }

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
        pendingTarget = nil
        let cancel = cancelRequest
        cancelRequest = nil
        cancel?()
    }

    func trackBatch(_ batch: LibrarySelectionBatch) -> Int {
        cancel()
        cancelRequest = { [weak batch] in batch?.stop() }
        return generation
    }

    func finishBatch(_ token: Int) -> Bool {
        guard generation == token else { return false }
        cancelRequest = nil
        return true
    }

    /// Metadata and OCR can complete after a later Copy (including one in another app).
    func copyValue<T>(target: LibraryMenuTarget?, whileCurrent: @escaping () -> Bool,
                      request: (@escaping (T?) -> Void) -> (() -> Void)?,
                      write: @escaping (NSPasteboard, T) -> Void) {
        cancel()
        pendingTarget = target
        let started = generation, change = pasteboard.changeCount
        let cancellation = request { [weak self] value in
            guard let self, self.generation == started else { return }
            self.generation += 1
            self.cancelRequest = nil
            self.pendingTarget = nil
            guard whileCurrent(), self.pasteboard.changeCount == change, let value else { return }
            write(self.pasteboard, value)
        }
        if started == generation { cancelRequest = cancellation }
    }
}

extension SystemPhotoLibraryViewController {
    func copyMenu(for item: LibraryImageItem, target: LibraryMenuTarget? = nil) -> NSMenu {
        let menu = NSMenu()
        if let scope = batchScope(target: target) {
            for (title, action) in [(L10n.t("menu.exportAs", "导出为…"), #selector(exportAs(_:))),
                                    (L10n.t("exp.preset.menu", "导出预设") + "…", #selector(showExportPresets(_:))),
                                    (L10n.t("menu.share", "分享…"), #selector(shareCurrent(_:)))] {
                let command = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                command.target = self
                command.representedObject = scope
            }
            if scope.members.count > 1 {
                let title = L10n.f("photoLibrary.batch.copyNames", "复制选中的 %d 个文件名", scope.members.count)
                let command = menu.addItem(withTitle: title, action: #selector(copySelectedNames(_:)), keyEquivalent: "")
                command.target = self
                command.representedObject = scope
            }
        }
        func add(_ key: String, _ title: String, _ action: Selector) {
            let command = menu.addItem(withTitle: L10n.t(key, title), action: action, keyEquivalent: "")
            command.target = self
            command.representedObject = target.map { $0 as Any } ?? item
        }
        add("menu.copyImage", "复制图片", #selector(copyImage(_:)))
        add("menu.copyNames", "拷贝文件名", #selector(copyFileNames(_:)))
        if TextRecognition.isAvailable { add("menu.copyText", "复制图中全部文字", #selector(copyAllText(_:))) }
        return menu
    }

    private func copyTarget(_ sender: Any?) -> LibraryImageItem? {
        guard let displayed = copyItem else { return nil }
        let origin = (sender as? NSMenuItem)?.representedObject
        if let target = origin as? LibraryMenuTarget { return target === filmstripMenuTarget ? target.item : nil }
        if let item = origin as? LibraryImageItem, item != displayed { return nil }
        return displayed
    }

    func canCopy(_ action: Selector?, sender: Any?) -> Bool {
        guard let item = copyTarget(sender) else { return false }
        if action == #selector(copyFileNames(_:)) { return true }
        if action == #selector(copyAllText(_:)), !TextRecognition.isAvailable { return false }
        return item != displayedAsset || clipboard.image != nil
    }

    /// An explicit single-item command may need pixels from a selected thumbnail other than the canvas.
    private func copyPixels(for item: LibraryImageItem, completion: @escaping (CGImage?) -> Void) -> (() -> Void)? {
        if item == displayedAsset { completion(clipboard.image); return nil }
        let token = source.request(item: item, size: PHImageManagerMaximumSize, network: true, progress: { _ in }) { result in
            switch result {
            case .image(let image, final: true): completion(image)
            case .image(_, final: false): break
            case .cloud, .failure: completion(nil)
            }
        }
        return { [source] in source.cancel(token) }
    }

    private func copyValue<T>(for item: LibraryImageItem, sender: Any?,
                              request: (@escaping (T?) -> Void) -> (() -> Void)?,
                              write: @escaping (NSPasteboard, T) -> Void) {
        let target = (sender as? NSMenuItem)?.representedObject as? LibraryMenuTarget
        clipboard.copyValue(target: target, whileCurrent: { [weak self] in
            guard let self, self.copyTarget(sender) == item else { return false }
            return item == self.displayedAsset || self.source.isCurrent(item)
        }, request: request, write: write)
    }

    private static func writeText(_ board: NSPasteboard, _ text: String) {
        guard !text.isEmpty else { return }
        board.clearContents()
        board.setString(text, forType: .string)
    }

    @objc func copy(_ sender: Any?) {
        guard canCopy(#selector(copy(_:)), sender: sender) else { return }
        if let liveText = clipboard.liveText, liveText.hasTextSelection {
            clipboard.cancel()
            liveText.copySelection(to: clipboard.pasteboard)
        } else { copyImage(sender) }
    }

    @objc func copyImage(_ sender: Any?) {
        guard canCopy(#selector(copyImage(_:)), sender: sender), let item = copyTarget(sender) else { return }
        copyValue(for: item, sender: sender) { finish in
            copyPixels(for: item, completion: finish)
        } write: { board, image in
            board.clearContents()
            board.writeObjects([NSImage(cgImage: image, size: .zero)])
        }
    }

    @objc func copyFileNames(_ sender: Any?) {
        guard let item = copyTarget(sender) else { return }
        if (sender as? NSMenuItem)?.representedObject == nil, beginBatch(.names, sender: sender) { return }
        copyValue(for: item, sender: sender, request: { finish in
            details.details(item: item) { finish($0?.filename) }
        }, write: Self.writeText)
    }

    @objc func copyAllText(_ sender: Any?) {
        guard canCopy(#selector(copyAllText(_:)), sender: sender), let item = copyTarget(sender) else { return }
        copyValue(for: item, sender: sender, request: { finish in
            if item == displayedAsset, let transcript = clipboard.liveText?.transcript, clipboard.image != nil {
                finish(TextRecognition.lines(of: transcript).joined(separator: "\n"))
                return nil
            }
            let recognize = clipboard.recognize
            return copyPixels(for: item) { image in
                guard let image else { finish(nil); return }
                recognize(image) { finish($0.joined(separator: "\n")) }
            }
        }, write: Self.writeText)
    }
}
