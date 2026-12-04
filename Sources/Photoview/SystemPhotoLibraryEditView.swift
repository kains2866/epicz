import AppKit

/// One full-resolution draft belongs to one version of one library asset.
@MainActor
final class SystemPhotoLibraryEditView: NSView {
    let item: LibraryImageItem
    private let albumID: String?
    var checkAccess: () -> Bool = { false }
    var onFinish: (() -> Void)?
    var exportDirectory: URL?

    private let provider: LibraryEditingProviding
    private let details: LibraryDetailsProviding
    private let canvas = ZoomableImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tools = NSStackView()
    private(set) var draftExport: LibraryPhotoExport?
    private var cancelPrepare: (() -> Void)?
    private var generation = 0
    private var validating = false
    private var invalidated = false

    private enum Phase {
        case preparing, prepareFailed, editing(LibraryEditingInput), saving
        case saveFailed(LibraryEditingInput), unavailable, stopped
    }
    private var phase = Phase.preparing
    private var isSaving: Bool {
        if case .saving = phase { return true }
        return false
    }

    var protectsDraft: Bool { isSaving || draftExport != nil || canvas.hasPendingRotation || canvas.isCropping }

    private lazy var left = control("menu.rotateCCW", "向左旋转 90°", #selector(turnLeft), symbol: "rotate.left")
    private lazy var right = control("menu.rotateCW", "向右旋转 90°", #selector(turnRight), symbol: "rotate.right")
    private lazy var crop = control("split.mode.crop", "裁剪", #selector(toggleCrop), symbol: "crop")
    private let angle = NSSlider(value: 0, minValue: -Straighten.maxDegrees, maxValue: Straighten.maxDegrees, target: nil, action: nil)
    private let angleValue = NSTextField(labelWithString: "")
    private lazy var done = control("rot.bar.done", "完成", #selector(toggleCrop))
    private lazy var cancelCrop = control("rot.bar.cancel", "取消", #selector(cancelOperation(_:)))
    private lazy var cancel = control("alert.cancel", "取消", #selector(discard))
    private lazy var cancelExport: NSButton = {
        let button = control("alert.cancel", "取消", #selector(cancelDraftExport))
        button.identifier = NSUserInterfaceItemIdentifier("photoLibrary.edit.cancelExport")
        return button
    }()
    private lazy var retry = control("photoLibrary.retry", "重试", #selector(prepare))
    private lazy var dismiss = control("trashhelp.ok", "好", #selector(discard))
    private lazy var save = control("photoLibrary.edit.save", "保存到照片", #selector(saveEdit))
    private lazy var export = control("photoLibrary.edit.exportDraft", "导出草稿副本…", #selector(exportDraftCopy))
    private weak var lockedCloseButton: NSButton?
    private var previousCloseEnabled = false

    init(item: LibraryImageItem, albumID: String?, provider: LibraryEditingProviding, details: LibraryDetailsProviding) {
        self.item = item
        self.albumID = albumID
        self.provider = provider
        self.details = details
        super.init(frame: .zero)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        canvas.onCropApply = { [weak self] in self?.finishCrop(apply: true) }
        canvas.onEscape = { [weak self] in self?.cancelOperation(nil) }
        canvas.onMouseDown = { [weak self] in self?.focus() }
        canvas.onRotate = { [weak self] in self?.geometryChanged() }
        canvas.onKeyIntercept = { [weak self] in self?.handleKey($0) ?? false }

        angle.identifier = NSUserInterfaceItemIdentifier("rot.bar.straighten")
        angle.setAccessibilityLabel(L10n.t("rot.bar.straighten", "拉直"))
        angle.toolTip = L10n.t("rot.bar.hint", "← → 微调 0.1°，按住 ⇧ 每次 1°")
        angle.target = self
        angle.action = #selector(angleMoved)
        angle.isContinuous = true
        angle.widthAnchor.constraint(equalToConstant: 140).isActive = true
        angleValue.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        angleValue.alignment = .center
        angleValue.widthAnchor.constraint(equalToConstant: 56).isActive = true
        for control in [cancelExport, left, right, crop, angle, angleValue, cancelCrop, done, retry, cancel, export, save, dismiss] {
            tools.addArrangedSubview(control)
        }
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.lineBreakMode = .byTruncatingTail
        let header = NSStackView(views: [tools, status])
        header.orientation = .vertical
        header.alignment = .trailing
        header.spacing = 4
        for child in [header, canvas] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            status.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor),
            canvas.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func control(_ key: String, _ fallback: String, _ action: Selector, symbol: String? = nil) -> NSButton {
        let title = L10n.t(key, fallback)
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.bezelStyle = .rounded
        if let symbol, let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            button.image = icon
            button.imagePosition = .imageOnly
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        return button
    }

    private var editableInput: LibraryEditingInput? {
        switch phase {
        case let .editing(input), let .saveFailed(input): return input
        default: return nil
        }
    }

    var canAdjust: Bool { editableInput != nil && !validating && !invalidated && draftExport == nil }
    var canSubmitDraft: Bool { canAdjust && canvas.hasPendingRotation && canvas.completedEditImage != nil }
    var canStartCrop: Bool { canAdjust && !canvas.isCropping }

    private func updateControls() {
        let ready = (editableInput != nil || isSaving) && !invalidated
        let cropping = canvas.isCropping
        canvas.isHidden = !ready || validating
        for button in [left, right, crop, done, cancelCrop] { button.isEnabled = canAdjust }
        for button in [left, right] { button.isHidden = !ready }
        for control in [angle, angleValue, done, cancelCrop] { control.isHidden = !ready || !cropping }
        angle.isEnabled = canAdjust
        crop.isHidden = !ready || cropping
        for button in [save, export] {
            button.isHidden = !ready || cropping
            button.isEnabled = canSubmitDraft
        }
        status.isHidden = status.stringValue.isEmpty
        if case .unavailable = phase {
            dismiss.isHidden = false
        } else {
            dismiss.isHidden = true
        }
        cancel.isHidden = !dismiss.isHidden || draftExport != nil
        cancel.isEnabled = !isSaving
        cancelExport.isHidden = draftExport == nil || invalidated
        if protectsDraft {
            if lockedCloseButton == nil, let button = window?.standardWindowButton(.closeButton) {
                lockedCloseButton = button
                previousCloseEnabled = button.isEnabled
                button.isEnabled = false
            }
        } else {
            unlockClose()
        }
        if case .prepareFailed = phase { retry.isHidden = false } else { retry.isHidden = true }
        retry.isEnabled = !validating
    }

    override var acceptsFirstResponder: Bool { true }

    func focus() {
        guard let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(canAdjust ? canvas : self)
    }

    override func cancelOperation(_ sender: Any?) {
        if draftExport != nil {
            cancelDraftExport()
        } else if canvas.isCropping && canAdjust {
            finishCrop(apply: false)
        } else if !protectsDraft {
            discard()
        }
    }

    func setValidating(_ value: Bool) {
        validating = value
        draftExport?.setSuspended(value)
        updateControls()
        focus()
    }

    /// Keep the outcome of work that has reached publication when Photos removes or replaces its asset.
    func canContinue(with current: LibraryImageItem?) -> Bool {
        if current == item {
            setValidating(false)
            return true
        }
        cancelDraftExport()
        if draftExport != nil {
            clearInaccessibleImage()
            updateControls()
            return true
        }
        switch phase {
        case .saveFailed: phase = .unavailable
        case .saving, .unavailable: break
        default: return false
        }
        clearInaccessibleImage()
        updateControls()
        return true
    }

    private func clearInaccessibleImage() {
        guard !invalidated else { return }
        invalidated = true
        canvas.set(image: nil, resetToFit: true, isNew: true)
    }

    @objc func prepare() {
        guard !validating, !invalidated, checkAccess() else { return }
        generation += 1
        let token = generation
        phase = .preparing
        status.stringValue = L10n.t("photoLibrary.loading", "正在载入…")
        updateControls()
        focus()
        let cancel = provider.prepare(item: item, progress: { [weak self] value in
            guard let self, self.generation == token, case .preparing = self.phase,
                  value.isFinite, self.checkAccess() else { return }
            self.status.stringValue = L10n.f("photoLibrary.downloading", "正在下载… %d%%", Int(100 * min(1, max(0, value))))
        }, completion: { [weak self] result in
            guard let self, self.generation == token, case .preparing = self.phase, self.checkAccess() else { return }
            self.cancelPrepare = nil
            switch result {
            case let .success(input):
                self.phase = .editing(input)
                self.status.stringValue = ""
                self.canvas.set(image: input.image, resetToFit: true, isNew: true)
            case let .failure(error):
                self.phase = .prepareFailed
                self.status.stringValue = error.localizedDescription
            }
            self.updateControls()
            self.focus()
        })
        if generation == token, case .preparing = phase { cancelPrepare = cancel }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(KeyCombo.relevantMods)
        if canvas.isCropping, modifiers.isEmpty || modifiers == .shift {
            switch event.keyCode {
            case 123, 124:
                let step = modifiers == .shift ? 1.0 : 0.1
                setAngle(canvas.fineDegrees + (event.keyCode == 123 ? -step : step))
                return true
            case 36, 76: finishCrop(apply: true); return true
            default: break
            }
        }
        guard let action = Shortcuts.action(for: event) else { return false }
        switch action {
        case .rotateCW: turnRight()
        case .rotateCCW: turnLeft()
        case .straighten: beginCrop()
        case .saveRotation: saveEdit()
        case .zoomIn, .zoomOut, .zoomAtPointer, .actualSize: return false
        default: break
        }
        return true
    }

    @objc func turnLeft() { rotate(-1) }
    @objc func turnRight() { rotate(1) }

    private func rotate(_ turns: Int) {
        guard canAdjust, window?.attachedSheet == nil, checkAccess() else { return }
        canvas.rotate(clockwise: turns)
        focus()
    }

    @objc private func angleMoved() { setAngle(angle.doubleValue) }

    private func setAngle(_ value: Double) {
        guard canAdjust, canvas.isCropping, checkAccess() else { return }
        canvas.setStraighten(degrees: (value * 10).rounded() / 10)
        syncAngle()
    }

    private func syncAngle() {
        angle.doubleValue = canvas.fineDegrees
        angleValue.stringValue = String(format: "%.1f°", locale: Locale.current, canvas.fineDegrees)
    }

    func beginCrop() {
        guard canStartCrop, window?.attachedSheet == nil, checkAccess() else { return }
        canvas.beginCrop(initialAspect: .free)
        syncAngle()
        updateControls()
        focus()
    }

    @objc private func toggleCrop() {
        if canvas.isCropping { finishCrop(apply: true) } else { beginCrop() }
    }

    private func finishCrop(apply: Bool) {
        guard canAdjust, canvas.isCropping, checkAccess() else { return }
        canvas.endCrop(apply: apply)
        focus()
    }

    private func geometryChanged() {
        let message = LibraryEditingError.encoding.localizedDescription
        if !canvas.isCropping, canvas.hasPendingRotation, canvas.completedEditImage == nil {
            status.stringValue = message
        } else if status.stringValue == message {
            status.stringValue = ""
        }
        updateControls()
    }

    @objc private func discard() {
        if draftExport == nil && !isSaving { onFinish?() }
    }

    @objc func saveEdit() {
        guard canSubmitDraft, let input = editableInput, let output = canvas.completedEditImage,
              window?.attachedSheet == nil, checkAccess() else { return }
        phase = .saving
        generation += 1
        let token = generation
        status.stringValue = L10n.t("msg.rotSaving", "保存中…")
        updateControls()
        provider.save(input: input, image: output, albumID: albumID) { [weak self] result in
            guard let self, self.generation == token, self.isSaving, self.checkAccess() else { return }
            switch result {
            case .success:
                self.onFinish?()
            case let .failure(error):
                switch error as? LibraryEditingError {
                case .changed, .permission:
                    self.clearInaccessibleImage()
                default: break
                }
                self.phase = self.invalidated ? .unavailable : .saveFailed(input)
                self.status.stringValue = L10n.f("msg.rotFailed", "保存失败： %@", error.localizedDescription)
                self.updateControls()
            }
        }
    }

    @objc func exportDraftCopy() {
        guard canSubmitDraft, let input = editableInput, let output = canvas.completedEditImage,
              let window, window.attachedSheet == nil, checkAccess() else { return }
        let operation = LibraryPhotoExport()
        draftExport = operation
        status.stringValue = L10n.t("msg.exporting", "导出中…")
        updateControls()
        focus()
        operation.beginDraft(item: item, albumID: albumID, input: input, image: output, provider: details, in: window,
                             directory: exportDirectory, isCurrent: { [weak self, weak operation] in
            guard let self, let operation else { return false }
            return self.draftExport === operation && self.checkAccess()
        }) { [weak self] result in
            guard let self else { return }
            self.draftExport = nil
            if self.invalidated { self.phase = .unavailable }
            do { self.status.stringValue = try result.get() ?? "" }
            catch { self.status.stringValue = L10n.f("msg.exportFailed", "导出失败： %@", error.localizedDescription) }
            self.updateControls()
            self.focus()
        }
    }

    @objc private func cancelDraftExport() {
        guard let operation = draftExport, operation.cancel() else { return }
        draftExport = nil
        status.stringValue = ""
        updateControls()
        focus()
    }

    private func unlockClose() {
        lockedCloseButton?.isEnabled = previousCloseEnabled
        lockedCloseButton = nil
    }

    func stop() {
        generation += 1
        phase = .stopped
        cancelDraftExport()
        let cancel = cancelPrepare
        cancelPrepare = nil
        cancel?()
        unlockClose()
        canvas.set(image: nil, resetToFit: true, isNew: true)
    }
}
