import PhotosUI

private final class ExposureSlider: NSSlider {
    var endTracking: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        endTracking?()
    }
}

private final class LiveEditorPanel: NSPanel {
    var closeEditor: (() -> Void)?
    @objc func closePhotosOrWindow(_ sender: Any?) { closeEditor?() }
    override func performClose(_ sender: Any?) { closeEditor?() }
}

@MainActor
final class LiveEditSheet: NSObject {
    nonisolated static var title: String { L10n.t("live.edit", "Edit Live Photo…") }
    let draft: LiveDraft
    private var downloadApproved = false
    private var pendingLeave: (() -> Void)?
    private var decision: NSWindow?
    private var outcome: Bool?
    private let panel = LiveEditorPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 460),
                                styleMask: [.titled], backing: .buffered, defer: true)
    private let player = PHLivePhotoView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let value = NSTextField(labelWithString: "0 EV")
    private let slider = ExposureSlider(value: 0, minValue: -2, maxValue: 2, target: nil, action: nil)
    private lazy var preview = button(L10n.t("wm.preview", "Preview"), #selector(replay))
    private lazy var cancel = button(L10n.t("alert.cancel", "Cancel"), #selector(discard))
    private lazy var save = button(L10n.t("exp.preset.saveName", "Save"), #selector(submit))
    private lazy var revert = button(L10n.t("rot.bar.revert", "Revert"), #selector(confirmRevert))
    private lazy var retry = button(L10n.t("photoLibrary.retry", "Retry"), #selector(prepare))

    init(target: LiveEditTarget, current: @escaping () -> Bool) {
        draft = LiveDraft(target: target, current: current)
        super.init()
        panel.closeEditor = { [weak self] in self?.discard() }
        panel.title = Self.title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let exposure = L10n.t("live.exposure", "Exposure")
        slider.setAccessibilityLabel(exposure)
        slider.isContinuous = true
        slider.endTracking = { [weak self] in self?.draft.flushPreview() }
        slider.target = self
        slider.action = #selector(adjust)
        cancel.keyEquivalent = "\u{1b}"
        save.keyEquivalent = "\r"
        save.toolTip = SystemPhotoLibraryEditView.saveTitle
        revert.isHidden = !target.item.hasAdjustments
        message.alignment = .center
        message.maximumNumberOfLines = 2
        value.alignment = .right
        let controls = NSStackView(views: [NSTextField(labelWithString: exposure), slider, value, preview])
        let actions = NSStackView(views: [revert, retry, NSView(), cancel, save])
        let stack = NSStackView(views: [player, message, controls, actions])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = panel.contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            value.widthAnchor.constraint(equalToConstant: 68),
            message.heightAnchor.constraint(equalToConstant: 36)
        ] + [player, message, controls, actions].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        draft.didChange = { [weak self] phase, error in self?.update(phase, error: error) }
        draft.play = { [weak self] show in if let self { show(self.player) } }
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    func present(in window: NSWindow, completion: @escaping (Bool) -> Void) {
        let owner = window.contentViewController
        draft.finish = { [weak self] saved in
            self?.outcome = saved
            self?.endPanel()
        }
        window.beginSheet(panel) { [weak self, weak window, weak owner] _ in
            DispatchQueue.main.async {
                guard let self, let window, let saved = self.outcome,
                      window.contentViewController === owner, self.panel.sheetParent == nil else { return }
                self.outcome = nil
                let resume = self.pendingLeave
                self.pendingLeave = nil
                completion(saved)
                if window.contentViewController === owner, window.attachedSheet == nil { resume?() }
            }
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = player.convertToBacking(player.bounds).size
        if size.width > 0 && size.height > 0 { draft.size = size }
        draft.prepare()
    }

    func dismiss() {
        pendingLeave = nil
        outcome = nil
        draft.finish = { _ in }
        draft.cancel()
        endPanel()
    }

    func pause() { player.stopPlayback(animated: false) }

    private func endPanel() {
        player.stopPlayback(animated: false)
        player.livePhoto = nil
        if let child = panel.attachedSheet { panel.endSheet(child, returnCode: .cancel) }
        panel.sheetParent?.endSheet(panel)
    }

    func requestQuit(_ proceed: @escaping () -> Void) {
        requestLeave(then: proceed)
    }

    private func requestLeave(then proceed: (() -> Void)?) {
        if let child = decision ?? panel.attachedSheet { child.makeKeyAndOrderFront(nil); return }
        guard pendingLeave == nil else { return }
        if draft.phase == .rendering || draft.phase == .committing || outcome != nil {
            pendingLeave = proceed
            return
        }
        guard draft.phase != .closed else { return }
        guard draft.exposure.ev != 0 || draft.phase == .failed else {
            pendingLeave = proceed
            draft.cancel()
            return
        }
        guard panel.sheetParent != nil else { return }
        let failed = draft.phase == .failed
        let alert = NSAlert()
        alert.messageText = failed ? message.stringValue : L10n.t("photoLibrary.edit.leave", "要保存对这张照片的修改吗？")
        if failed {
            alert.addButton(withTitle: retry.title)
        } else {
            alert.addButton(withTitle: save.title).isEnabled = draft.canSave
            if !draft.canSave { alert.informativeText = message.stringValue }
        }
        let leave = failed && draft.exposure.ev == 0 ? L10n.t("dp.close", "关闭") : L10n.t("photoLibrary.edit.discard", "放弃修改")
        alert.addButton(withTitle: leave).hasDestructiveAction = true
        alert.addButton(withTitle: L10n.t("photoLibrary.edit.stay", "继续编辑")).keyEquivalent = "\u{1b}"
        decision = alert.window
        alert.beginSheetModal(for: panel) { [weak self] response in
            DispatchQueue.main.async {
                guard let self, self.decision === alert.window, self.panel.sheetParent != nil else { return }
                self.decision = nil
                if response == .alertFirstButtonReturn, failed {
                    self.prepare()
                } else if response == .alertFirstButtonReturn, self.draft.canSave {
                    self.pendingLeave = proceed
                    self.draft.save()
                } else if response == .alertSecondButtonReturn {
                    self.pendingLeave = proceed
                    self.draft.cancel()
                }
            }
        }
    }

    private func update(_ phase: LiveDraft.Phase, error: Error?) {
        if phase == .failed { pendingLeave = nil }
        if phase != .ready {
            pause()
            if phase == .closed || draft.displayedExposure == nil { player.livePhoto = nil }
        }
        if phase == .failed, let child = panel.attachedSheet { panel.endSheet(child, returnCode: .cancel) }
        slider.isEnabled = phase == .ready || phase == .previewing
        preview.isEnabled = phase == .ready
        save.isEnabled = draft.canSave
        cancel.isEnabled = phase != .committing && phase != .rendering
        revert.isEnabled = phase == .ready
        retry.isHidden = phase != .failed && phase != .cloud
        retry.title = phase == .cloud ? L10n.t("update.download", "Download") : L10n.t("photoLibrary.retry", "Retry")
        switch phase {
        case .loading, .previewing: message.stringValue = L10n.t("photoLibrary.liveLoading", "Preparing Live Photo…")
        case .cloud: message.stringValue = LibraryEditingError.cloud.localizedDescription
        case .rendering, .committing: message.stringValue = L10n.t("msg.rotSaving", "Saving…")
        case .failed:
            message.stringValue = error?.localizedDescription ?? LibraryEditingError.invalidInput.localizedDescription
            if let previous = draft.displayedExposure, previous != draft.exposure {
                message.stringValue += "\n" + L10n.t("live.previousPreview", "仍显示上次预览") + String(format: " %+.1f EV", previous.ev)
            }
        case .ready: message.stringValue = draft.canSave ? L10n.t("rot.bar.pending", "Changes not saved") : ""
        default: message.stringValue = ""
        }
    }

    @objc func prepare() {
        if draft.canRetryRevert { confirmRevert(); return }
        if draft.phase == .cloud { downloadApproved = true }
        draft.prepare(network: downloadApproved)
    }
    @objc private func discard() { requestLeave(then: nil) }
    @objc private func submit() { draft.save() }
    @objc private func replay() { if draft.phase == .ready, draft.revalidate() { player.startPlayback(with: .full) } }
    @objc private func adjust() {
        let ev = (slider.doubleValue * 10).rounded() / 10
        slider.doubleValue = ev
        value.stringValue = String(format: "%+.1f EV", ev)
        draft.preview(ev, coalescing: NSApp.currentEvent?.type == .leftMouseDragged)
    }
    @objc private func confirmRevert() {
        guard draft.revalidate() else { return }
        let alert = NSAlert()
        alert.messageText = L10n.t("live.revert", "Remove all edits and restore the original Live Photo?")
        alert.addButton(withTitle: cancel.title).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: revert.title).hasDestructiveAction = true
        alert.beginSheetModal(for: panel) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.draft.revert() }
        }
    }
}
