import AppKit
import Photos
#if canImport(LibrarySelectionBatchCore)
import LibrarySelectionBatchCore
#endif

/// Serialize compression across superseded copies as well as within a selection.
private actor LibraryClipboardEncoder {
    static let shared = LibraryClipboardEncoder()
    static let maximumItems = 256
    static let maximumBytes = 256 * 1024 * 1024
    static let maximumPixels = 128_000_000

    func png(_ image: CGImage) -> Data? {
        guard !Task.isCancelled, image.width <= Self.maximumPixels / max(1, image.height) else { return nil }
        return autoreleasepool {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return data as Data
        }
    }
}

/// A filmstrip menu has its own lifetime and may refer to a different asset than the canvas.
final class LibraryMenuTarget {
    let item: LibraryImageItem
    init(_ item: LibraryImageItem) { self.item = item }
}

@MainActor
final class LibraryPhotoClipboard: NSObject {
    private let canvas: ZoomableImageView
    private let canAnalyze: () -> Bool
    private(set) var liveText: LiveTextController?
    var pasteboard: NSPasteboard = .general
    var recognize = TextRecognition.recognizeLines
    private var generation = 0
    private var cancelRequest: (() -> Void)?
    private var pendingTarget: LibraryMenuTarget?
    private var deferredAnalysis = false

    func invalidate(_ target: LibraryMenuTarget?) {
        if let target, target === pendingTarget { cancel() }
    }

    init(canvas: ZoomableImageView, canAnalyze: @escaping () -> Bool) {
        self.canvas = canvas
        self.canAnalyze = canAnalyze
    }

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
        guard ViewerSettingsChange.read(note) == .liveText else { return }
        deferredAnalysis = TextRecognition.autoAnalyze && !canAnalyze()
        scheduleAnalysis()
    }

    func resumeAnalysisIfNeeded() {
        guard deferredAnalysis, canAnalyze() else { return }
        deferredAnalysis = false
        scheduleAnalysis()
    }

    func scheduleAnalysis() {
        guard let liveText else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(analyze), object: nil)
        if canAnalyze(), TextRecognition.autoAnalyze, image != nil {
            perform(#selector(analyze), with: nil, afterDelay: 0.5)
        } else { liveText.reset() }
    }

    @objc private func analyze() {
        if canAnalyze(), TextRecognition.autoAnalyze, let image { liveText?.analyze(image) }
    }

    func reset() {
        deferredAnalysis = false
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
    /// Copy commands for `item`, routed through the library context dispatcher like every other command.
    /// A filmstrip `target` records the clicked member so the command resolves that member of a
    /// multi-selection rather than the displayed asset, and an old menu cannot act on a later context.
    func addCopyCommands(to menu: NSMenu, item: LibraryImageItem, target: LibraryMenuTarget? = nil) {
        func add(_ title: String, _ action: Selector, scope: LibraryBatchScope? = nil) {
            let command = menu.addItem(withTitle: title, action: #selector(performLibraryContextCommand(_:)), keyEquivalent: "")
            command.target = self
            command.representedObject = LibraryContextTarget(viewer: self, asset: item, action: action,
                                                             menuTarget: target, batchScope: scope)
        }
        add(L10n.t("menu.copyImage", "复制图片"), #selector(copyImage(_:)))
        if let scope = batchScope(target: target), scope.members.count > 1, selectionCanUseSavedPhotos {
            add(L10n.f("menu.copySelectedImages", "复制所选图片（共 %d 张）", scope.members.count),
                #selector(copySelectedImages(_:)), scope: scope)
        }
        add(L10n.t("menu.copyNames", "拷贝文件名"), #selector(copyFileNames(_:)))
        if TextRecognition.isAvailable {
            add(L10n.t("menu.copyText", "复制图中全部文字"), #selector(copyAllText(_:)))
        }
    }

    private func copyTarget(_ sender: Any?) -> LibraryImageItem? {
        guard let displayed = copyItem, acceptsContext(sender) else { return nil }
        return ((sender as? NSMenuItem)?.representedObject as? LibraryContextTarget)?.asset ?? displayed
    }

    func canCopy(_ action: Selector?, sender: Any?) -> Bool {
        guard let item = copyTarget(sender) else { return false }
        if action == #selector(copySelectedImages(_:)) {
            guard let context = (sender as? NSMenuItem)?.representedObject as? LibraryContextTarget,
                  context.action == action, let scope = context.batchScope else { return false }
            return (2...LibraryClipboardEncoder.maximumItems).contains(scope.members.count)
                && canUseSavedStill && selectionCanUseSavedPhotos
        }
        if action == #selector(copyFileNames(_:)) { return true }
        if action == #selector(copyAllText(_:)), !TextRecognition.isAvailable { return false }
        guard !item.isVideo else { return false }
        return item != displayedAsset || (canUseCanvasPhoto && clipboard.image != nil)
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

    private func copyValue<T>(for item: LibraryImageItem, sender: Any?, action: Selector,
                              request: (@escaping (T?) -> Void) -> (() -> Void)?,
                              write: @escaping (NSPasteboard, T) -> Void) {
        let target = ((sender as? NSMenuItem)?.representedObject as? LibraryContextTarget)?.menuTarget
        clipboard.copyValue(target: target, whileCurrent: { [weak self] in
            guard let self, self.copyTarget(sender) == item,
                  self.canCopy(action, sender: sender) else { return false }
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
        copyValue(for: item, sender: sender, action: #selector(copyImage(_:))) { finish in
            copyPixels(for: item, completion: finish)
        } write: { board, image in
            board.clearContents()
            board.writeObjects([NSImage(cgImage: image, size: .zero)])
        }
    }

    @objc func copySelectedImages(_ sender: NSMenuItem) {
        let action = #selector(copySelectedImages(_:))
        guard canCopy(action, sender: sender), let context = sender.representedObject as? LibraryContextTarget,
              let items = context.batchScope?.items, items.allSatisfy(canUseSavedPhoto) else { return }
        let board = clipboard.pasteboard, change = board.changeCount
        let current = { [weak self] in
            self?.canCopy(action, sender: sender) == true && board.changeCount == change
        }
        clipboard.copyValue(target: context.menuTarget, whileCurrent: { [weak self] in
            guard let self, current() else { return false }
            return items.allSatisfy(self.source.isCurrent)
        }, request: { finish in
            let requests = LibraryBatchRequests(isCancelled: { Task.isCancelled })
            let task = Task { @MainActor [source] in
                // Keep only one full rendition and a bounded collection of encoded pasteboard items.
                var remaining = LibraryClipboardEncoder.maximumBytes
                var payload = [NSPasteboardItem]()
                defer { finish(payload.count == items.count ? payload : nil) }
                for item in items {
                    guard !Task.isCancelled, current(), source.isCurrent(item) else { return }
                    guard item.pixelSize.width * item.pixelSize.height <= CGFloat(LibraryClipboardEncoder.maximumPixels) else {
                        NSSound.beep()
                        return
                    }
                    let image: CGImage? = try? await requests.request { reply in
                        let token = source.request(item: item, size: PHImageManagerMaximumSize, network: true, progress: { _ in }) {
                            switch $0 {
                            case .image(let image, final: true): reply(.success(image))
                            case .image(_, final: false): break
                            case .cloud, .failure: reply(.failure(CocoaError(.fileReadUnknown)))
                            }
                        }
                        return { source.cancel(token) }
                    }
                    guard !Task.isCancelled, current() else { return }
                    let entry = NSPasteboardItem()
                    guard let image, let data = await LibraryClipboardEncoder.shared.png(image),
                          data.count <= remaining, entry.setData(data, forType: .png) else {
                        if !Task.isCancelled, current() { NSSound.beep() }
                        return
                    }
                    remaining -= data.count
                    payload.append(entry)
                }
            }
            return { task.cancel(); requests.cancelPending() }
        }) { board, payload in
            board.clearContents()
            if !board.writeObjects(payload) { NSSound.beep() }
        }
    }

    @objc func copyFileNames(_ sender: Any?) {
        guard let item = copyTarget(sender) else { return }
        if (sender as? NSMenuItem)?.representedObject == nil, beginBatch(.names, sender: sender) { return }
        copyValue(for: item, sender: sender, action: #selector(copyFileNames(_:)), request: { finish in
            details.filename(item: item, completion: finish)
        }, write: Self.writeText)
    }

    @objc func copyAllText(_ sender: Any?) {
        guard canCopy(#selector(copyAllText(_:)), sender: sender), let item = copyTarget(sender) else { return }
        copyValue(for: item, sender: sender, action: #selector(copyAllText(_:)), request: { finish in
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
