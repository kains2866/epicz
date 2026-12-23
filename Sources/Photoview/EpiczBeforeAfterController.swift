import AppKit
import UniformTypeIdentifiers

@MainActor
final class EpiczBeforeAfterController: NSObject {
    var onReturnToImage: ((URL) -> Void)?
    var onFirst: (() -> Void)?
    var onLast: (() -> Void)?
    var onEscape: (() -> Void)?
    var onClose: (() -> Void)?

    var isActive: Bool { session != nil }

    private var session: Session?
    private var loadTask: Task<Void, Never>?
    private var keyMonitor: Any?

    private enum NextStep {
        case choose(before: URL?, after: URL?, directory: URL?)
        case load(EpiczBeforeAfterPair)
        case cancel
    }

    @MainActor
    private final class Session {
        let id = UUID()
        let current: URL
        let viewState: ZoomableImageView.ViewState
        let overlay = EpiczBeforeAfterView()
        let progress = NSProgressIndicator()
        let message = NSTextField(wrappingLabelWithString: "")
        var sequence: [EpiczBeforeAfterPair.Match] = []
        var displayedIndex: Int?
        var pendingIndex: Int?
        var skipped = Set<Int>()
        var loadID = UUID()
        var nextStep: NextStep?
        weak var window: NSWindow?
        weak var source: ZoomableImageView?
        weak var firstResponder: NSResponder?
        var sheet: NSWindow?

        init(window: NSWindow, source: ZoomableImageView, current: URL) {
            self.current = current
            self.window = window
            self.source = source
            self.firstResponder = window.firstResponder
            self.viewState = source.viewState
        }
    }

    private enum LoadError: Error {
        case unreadable(URL)
        case sameImage
    }

    private struct Frame {
        let image: CGImage
        let logicalSize: CGSize

        func upgraded(from url: URL) -> Self {
            let edge = min(max(logicalSize.width, logicalSize.height), ImageLoader.displayMaxPixel)
            let previewEdge = CGFloat(max(image.width, image.height))
            guard previewEdge < edge - 1, let full = ImageLoader.shared.fullImage(for: url),
                  max(full.width, full.height) > Int(previewEdge) else { return self }
            return Self(image: full, logicalSize: logicalSize)
        }
    }

    @discardableResult
    func open(in host: NSView, sourceImageView: ZoomableImageView, current: URL, visible: [URL], candidates: [URL],
              delivery: DeliveryFolder? = nil) -> Bool {
        guard session == nil, let window = host.window, sourceImageView.window === window,
              window.attachedSheet == nil else { return false }

        let active = Session(window: window, source: sourceImageView, current: current)
        session = active
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded(_:)),
                                               name: NSWindow.didEndSheetNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        let id = active.id
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let active = self.session, active.id == id, let window = active.window,
                  (event.window ?? NSApp.keyWindow) === window, window.attachedSheet == nil
            else { return event }
            if ContextHelpPanel.dismissForKey(event, in: window) { return nil }
            if event.keyCode == 53, event.modifierFlags.intersection(KeyCombo.relevantMods).isEmpty {
                self.close(returningToPair: true)
                self.onEscape?()
                return nil
            }
            guard Shortcuts.action(for: event) == .beforeAfter else { return event }
            if !event.isARepeat { self.close(returningToPair: true) }
            return nil
        }
        mount(active, in: host)

        active.progress.startAnimation(nil)
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let photos: [URL]
            let pair: EpiczBeforeAfterPair?
            if let delivery {
                guard delivery.availableForReading,
                      let files = try? FileManager.default.contentsOfDirectory(at: delivery.url, includingPropertiesForKeys: nil,
                                                                               options: [.skipsHiddenFiles]) else {
                    await self?.showLoadError(.unreadable(delivery.url), id: id)
                    return
                }
                photos = files.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) && !$0.hasDirectoryPath }
                pair = EpiczBeforeAfterPair.delivery(current: current, candidates: photos)
            } else {
                photos = candidates.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
                pair = EpiczBeforeAfterPair.resolve(current: current, candidates: photos)
            }
            guard !Task.isCancelled else { return }
            let rows = visible.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
            let sequence = pair == nil ? [] : EpiczBeforeAfterPair.sequence(visible: rows, candidates: photos,
                                                                           current: current, delivery: delivery != nil)
            guard !Task.isCancelled else { return }
            await self?.finishLookup(pair, directory: delivery?.url, sequence: sequence, id: id)
        }
        return true
    }

    func close(returningToPair: Bool = false) {
        let destination = session.flatMap { active in active.displayedIndex.map { active.sequence[$0].folderURL } }
        endSession(restoringViewer: true)
        if returningToPair, let destination { onReturnToImage?(destination) }
    }

    deinit {
        loadTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func mount(_ active: Session, in host: NSView) {
        let overlay = active.overlay
        let id = active.id
        overlay.onNavigate = { [weak self] delta in
            guard let self, let active = self.session, active.id == id else { return }
            self.navigate(delta, in: active)
        }
        overlay.onFirst = { [weak self] in self?.close(id: id, then: self?.onFirst) }
        overlay.onLast = { [weak self] in self?.close(id: id, then: self?.onLast) }

        let closeButton = NSButton(title: L10n.t("beforeAfter.close", "关闭对比"),
                                   target: self, action: #selector(closeFromButton))
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(closeButton)

        let progress = active.progress
        progress.style = .spinning
        progress.isIndeterminate = true
        progress.isDisplayedWhenStopped = false
        progress.appearance = NSAppearance(named: .darkAqua)
        progress.setAccessibilityLabel(L10n.t("beforeAfter.loading", "正在加载对比照片…"))
        progress.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(progress)

        let message = active.message
        message.identifier = .init("beforeAfter.message")
        message.isHidden = true
        message.textColor = .white
        message.drawsBackground = true
        message.backgroundColor = .black.withAlphaComponent(0.85)
        message.alignment = .center
        message.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(message)

        overlay.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(overlay, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: host.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            closeButton.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 8),
            closeButton.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -8),
            progress.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            progress.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            message.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 8),
            message.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -32),
        ])
        host.layoutSubtreeIfNeeded()
        overlay.focusImage()
    }

    private func close(id: UUID, then callback: (() -> Void)?) {
        guard session?.id == id else { return }
        close()
        callback?()
    }

    @objc private func closeFromButton() {
        close(returningToPair: true)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, session?.window === window else { return }
        endSession(restoringViewer: false)
    }

    private func endSession(restoringViewer: Bool) {
        guard let active = session else { return }
        session = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        loadTask?.cancel()
        loadTask = nil
        let window = active.window
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndSheetNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        if let sheet = active.sheet, let window, sheet.sheetParent === window {
            window.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
        active.progress.stopAnimation(nil)
        active.overlay.removeFromSuperview()

        if restoringViewer, let window {
            let source = active.source.flatMap { $0.window === window ? $0 : nil }
            if let source, source.viewState != active.viewState {
                source.applyViewState(active.viewState)
            }
            restoreFocus(to: active.firstResponder, fallback: source, in: window)
        }
        onClose?()
    }

    private func restoreFocus(to responder: NSResponder?, fallback source: ZoomableImageView?, in window: NSWindow) {
        if let view = responder as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor,
           window.makeFirstResponder(view) { return }
        window.makeFirstResponder(responder === window ? window : source)
    }

    private func finishLookup(_ pair: EpiczBeforeAfterPair?, directory: URL?, sequence: [EpiczBeforeAfterPair.Match], id: UUID) {
        guard let active = session, active.id == id else { return }
        if let pair {
            active.sequence = sequence
            load(pair, for: active, index: sequence.firstIndex { $0.pair == pair })
        } else {
            active.progress.stopAnimation(nil)
            choosePartner(for: active, directory: directory)
        }
    }

    private func inform(_ text: String, in active: Session) {
        active.message.stringValue = text
        active.message.isHidden = false
        NSAccessibility.post(element: active.message, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private func navigate(_ delta: Int, in active: Session) {
        guard delta != 0, active.window?.attachedSheet == nil else { return }
        guard let current = active.pendingIndex ?? active.displayedIndex else {
            inform(L10n.t("beforeAfter.noSequence", "此配对没有可浏览的序列。"), in: active)
            return
        }
        let direction = delta.signum()
        var next = current + direction
        while active.skipped.contains(next) { next += direction }
        guard active.sequence.indices.contains(next) else {
            inform(L10n.t("beforeAfter.boundary", "此方向没有更多配对。"), in: active)
            return
        }
        load(active.sequence[next].pair, for: active, index: next)
    }

    private func choosePartner(for active: Session, directory: URL?) {
        let edited = EpiczBeforeAfterPair.isEdited(active.current)
        active.nextStep = .choose(before: edited ? nil : active.current, after: edited ? active.current : nil, directory: directory)
        advance(active.id)
    }

    @objc private func sheetEnded(_ notification: Notification) {
        guard let active = session, let host = notification.object as? NSWindow, active.window === host else { return }
        let id = active.id
        DispatchQueue.main.async { [weak self] in self?.advance(id) }
    }

    private func completed(_ sheet: NSWindow, id: UUID, next: NextStep) {
        guard let active = session, active.id == id, active.sheet === sheet, active.nextStep == nil else { return }
        active.nextStep = next
        DispatchQueue.main.async { [weak self] in self?.advance(id) }
    }

    // AppKit can deliver completion and didEndSheet in either order. Keep the selection
    // until the originating sheet and any intervening sheet have both detached.
    private func advance(_ id: UUID) {
        guard let active = session, active.id == id, let next = active.nextStep else { return }
        guard let window = active.window, window.isVisible, active.source?.window === window,
              active.overlay.window === window else { endSession(restoringViewer: false); return }
        guard active.sheet?.sheetParent == nil, window.attachedSheet == nil else { return }
        active.sheet = nil
        active.nextStep = nil
        switch next {
        case .cancel: close()
        case .load(let pair): load(pair, for: active)
        case .choose(let before, let after, let directory):
            chooseImage(for: active, in: window, before: before, after: after, directory: directory)
        }
    }

    private func chooseImage(for active: Session, in window: NSWindow, before: URL?, after: URL?, directory: URL?) {
        let panel = NSOpenPanel()
        let title = before == nil
            ? L10n.t("beforeAfter.chooseBefore", "选择修图前照片")
            : L10n.t("beforeAfter.chooseAfter", "选择修图后照片")
        panel.title = title
        panel.message = title
        panel.prompt = L10n.t("panel.choose", "选择")
        panel.directoryURL = directory ?? (before ?? active.current).deletingLastPathComponent()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image] + ImageLoader.supportedExtensions.sorted().compactMap {
            UTType(filenameExtension: $0)
        }
        active.sheet = panel
        let id = active.id
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel else { return }
            guard response == .OK, let selection = panel.url else {
                self.completed(panel, id: id, next: .cancel)
                return
            }
            if let before {
                self.completed(panel, id: id, next: .load(.init(before: before, after: selection)))
            } else if let after {
                self.completed(panel, id: id, next: .load(.init(before: selection, after: after)))
            } else {
                self.completed(panel, id: id, next: .choose(before: selection, after: nil, directory: nil))
            }
        }
    }

    private func load(_ pair: EpiczBeforeAfterPair, for active: Session, index: Int? = nil) {
        loadTask?.cancel()
        let loadID = UUID()
        active.loadID = loadID
        active.pendingIndex = index
        active.message.isHidden = true
        let size = active.overlay.bounds.size
        let scale = active.window?.backingScaleFactor ?? 2
        let maxPixel = min(max(max(size.width, size.height) * scale, 1024), 8192)
        let id = active.id
        active.overlay.focusImage()
        active.progress.startAnimation(nil)
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try Task.checkCancellation()
                let beforeFile = try Self.validate(pair.before)
                try Task.checkCancellation()
                let afterFile = try Self.validate(pair.after)
                if beforeFile.path == afterFile.path ||
                    (beforeFile.identifier != nil && beforeFile.identifier == afterFile.identifier) {
                    throw LoadError.sameImage
                }
                let before = try Self.preview(pair.before, maxPixel: maxPixel)
                let after = try Self.preview(pair.after, maxPixel: maxPixel)
                try Task.checkCancellation()
                guard await self?.display(before: before, after: after, id: id, loadID: loadID) == true else {
                    return
                }

                try Task.checkCancellation()
                let fullBefore = before.upgraded(from: pair.before)
                try Task.checkCancellation()
                let fullAfter = after.upgraded(from: pair.after)
                try Task.checkCancellation()
                if fullBefore.image !== before.image || fullAfter.image !== after.image {
                    _ = await self?.display(before: fullBefore, after: fullAfter, id: id, loadID: loadID)
                }
            } catch let error as LoadError {
                guard !Task.isCancelled else { return }
                await self?.showLoadError(error, id: id, loadID: loadID)
            } catch {
                return
            }
        }
    }

    private nonisolated static func validate(_ url: URL) throws -> (path: String, identifier: NSObject?) {
        guard url.isFileURL, ImageLoader.isSupportedExtension(url.lastPathComponent) else {
            throw LoadError.unreadable(url)
        }
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        guard let values = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey]),
              values.isRegularFile == true else {
            throw LoadError.unreadable(url)
        }
        return (target.path, values.fileResourceIdentifier as? NSObject)
    }

    private nonisolated static func preview(_ url: URL, maxPixel: CGFloat) throws -> Frame {
        try Task.checkCancellation()
        let loader = ImageLoader.shared
        guard loader.info(for: url)?.isAnimated != true,
              let image = loader.cachedFull(for: url) ?? loader.preview(for: url, maxPixel: maxPixel)
                ?? loader.fullImage(for: url) else { throw LoadError.unreadable(url) }
        try Task.checkCancellation()
        let size = loader.info(for: url)?.pixelSize ?? .zero
        let logicalSize = size.width > 0 && size.height > 0 ? size : CGSize(width: image.width, height: image.height)
        return Frame(image: image, logicalSize: logicalSize)
    }

    private func display(before: Frame, after: Frame, id: UUID, loadID: UUID) -> Bool {
        guard let active = session, active.id == id, active.loadID == loadID else { return false }
        guard let window = active.window, active.overlay.window === window else {
            endSession(restoringViewer: false)
            return false
        }
        active.progress.stopAnimation(nil)
        let resetToFit = active.overlay.beforeView.unfilteredDisplayImage == nil
        if let index = active.pendingIndex {
            active.displayedIndex = index
            active.pendingIndex = nil
        }
        active.overlay.setImages(before: before.image, after: after.image,
                                 beforeLogicalSize: before.logicalSize, afterLogicalSize: after.logicalSize,
                                 resetToFit: resetToFit)
        return true
    }

    private func showLoadError(_ error: LoadError, id: UUID, loadID: UUID? = nil) {
        guard let active = session, active.id == id, loadID == nil || active.loadID == loadID else { return }
        active.progress.stopAnimation(nil)
        if active.displayedIndex != nil, let index = active.pendingIndex {
            active.skipped.insert(index)
            active.pendingIndex = nil
            inform(L10n.t("beforeAfter.skipPair", "无法打开此配对。再按方向键可跳过。"), in: active)
            return
        }
        active.pendingIndex = nil
        guard let window = active.window, active.overlay.window === window, window.attachedSheet == nil else {
            close()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("beforeAfter.loadErrorTitle", "无法对比照片")
        switch error {
        case .unreadable(let url):
            alert.informativeText = L10n.f("beforeAfter.unreadableImage",
                                           "无法打开“%@”。请确认文件仍可访问，或选择另一张照片。", url.lastPathComponent)
        case .sameImage:
            alert.informativeText = L10n.t("beforeAfter.sameImage", "请选择两张不同的照片。")
        }
        alert.addButton(withTitle: L10n.t("beforeAfter.chooseImages", "选择照片…"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1B}"
        active.sheet = alert.window
        alert.beginSheetModal(for: window) { [weak self, weak sheet = alert.window] response in
            guard let sheet else { return }
            self?.completed(sheet, id: id, next: response == .alertFirstButtonReturn
                            ? .choose(before: nil, after: nil, directory: nil) : .cancel)
        }
    }
}
