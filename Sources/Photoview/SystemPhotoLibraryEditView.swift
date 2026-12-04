import AppKit

/// One full-resolution draft belongs to one version of one library asset.
@MainActor
final class SystemPhotoLibraryEditView: NSView {
    let item: LibraryImageItem
    private let albumID: String?
    var checkAccess: () -> Bool = { false }
    var canWriteContent: () -> Bool = { false }
    var onFinish: (() -> Void)?
    var exportDirectory: URL?

    private let provider: LibraryEditingProviding
    private let details: LibraryDetailsProviding
    private let canvas = ZoomableImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let statusBar = NSVisualEffectView()
    enum Intent { case edit, left, right, crop }
    private var pendingIntent: Intent?
    private let bar = LibraryActionBar()
    private var tools: NSStackView { bar.stack }
    private(set) var draftExport: LibraryPhotoExport?
    private var cancelPrepare: (() -> Void)?
    private var generation = 0
    private var validating = false
    private var invalidated = false

    private enum Phase {
        case preparing, cloud, prepareFailed(network: Bool), editing(LibraryEditingInput), saving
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
    private lazy var retry = control("photoLibrary.retry", "重试", #selector(retryPreparation))
    private lazy var download = control("update.download", "下载", #selector(downloadOriginal))
    private lazy var dismiss = control("trashhelp.ok", "好", #selector(discard))
    private lazy var save = control("photoLibrary.edit.save", "保存到照片", #selector(saveEdit))
    private lazy var export = control("photoLibrary.edit.exportDraft", "导出草稿副本…", #selector(exportDraftCopy))
    private weak var lockedCloseButton: NSButton?
    private var previousCloseEnabled = false

    init(item: LibraryImageItem, albumID: String?, provider: LibraryEditingProviding, details: LibraryDetailsProviding, intent: Intent) {
        pendingIntent = intent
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
        for control in [cancelExport, left, right, crop, angle, angleValue, cancelCrop, done, download, retry, cancel, export, save, dismiss] {
            tools.addArrangedSubview(control)
        }
        status.textColor = .labelColor
        status.alignment = .center
        status.maximumNumberOfLines = 3
        statusBar.material = .hudWindow
        statusBar.blendingMode = .withinWindow
        statusBar.state = .active
        statusBar.wantsLayer = true
        statusBar.layer?.cornerRadius = 8
        status.translatesAutoresizingMaskIntoConstraints = false
        statusBar.addSubview(status)
        for child in [canvas, statusBar, bar] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            statusBar.centerXAnchor.constraint(equalTo: centerXAnchor),
            statusBar.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -6),
            statusBar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            status.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            status.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            status.topAnchor.constraint(equalTo: statusBar.topAnchor, constant: 4),
            status.bottomAnchor.constraint(equalTo: statusBar.bottomAnchor, constant: -4),
            canvas.topAnchor.constraint(equalTo: topAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func control(_ key: String, _ fallback: String, _ action: Selector, symbol: String? = nil) -> NSButton {
        let title = L10n.t(key, fallback)
        if let symbol { return LibraryActionBar.icon(symbol, title: title, identifier: key, target: self, action: action) }
        let button = NSButton(title: title, target: self, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.bezelStyle = .rounded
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
    var canSaveDraft: Bool { canSubmitDraft && canWriteContent() }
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
        }
        save.isEnabled = canSaveDraft
        export.isEnabled = canSubmitDraft
        statusBar.isHidden = status.stringValue.isEmpty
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
        if case .cloud = phase { download.isHidden = false } else { download.isHidden = true }
        download.isEnabled = !validating
        retry.isEnabled = !validating
    }

    override var acceptsFirstResponder: Bool { true }

    func focus() {
        guard let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(canAdjust ? canvas : self)
    }

    override func keyDown(with event: NSEvent) {
        if canLeavePreparation, let action = Shortcuts.action(for: event) {
            let selector: Selector
            switch action {
            case .prev: selector = #selector(SystemPhotoLibraryViewController.navigateBackward(_:))
            case .next: selector = #selector(SystemPhotoLibraryViewController.navigateForward(_:))
            case .first: selector = #selector(SystemPhotoLibraryViewController.goFirst(_:))
            case .last: selector = #selector(SystemPhotoLibraryViewController.goLast(_:))
            default: super.keyDown(with: event); return
            }
            _ = nextResponder?.tryToPerform(selector, with: self)
            return
        }
        super.keyDown(with: event)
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
        applyPendingIntent()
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

    var canLeavePreparation: Bool { pendingIntent != nil && !validating && !invalidated }

    private func applyPendingIntent() {
        guard canAdjust, let intent = pendingIntent else { return }
        pendingIntent = nil
        switch intent {
        case .edit: break
        case .left: turnLeft()
        case .right: turnRight()
        case .crop: beginCrop()
        }
    }

    @objc private func retryPreparation() {
        guard case let .prepareFailed(network) = phase else { return }
        prepare(network: network)
    }

    @objc private func downloadOriginal() {
        guard case .cloud = phase else { return }
        prepare(network: true)
    }

    func prepare(network: Bool = false) {
        guard !validating, !invalidated, checkAccess() else { return }
        generation += 1
        let token = generation
        phase = .preparing
        status.stringValue = network ? L10n.f("photoLibrary.downloading", "正在下载… %d%%", 0) : L10n.t("photoLibrary.loading", "正在载入…")
        updateControls()
        focus()
        let cancel = provider.prepare(item: item, network: network, progress: { [weak self] value in
            guard let self, self.generation == token, case .preparing = self.phase,
                  network, value.isFinite, self.checkAccess() else { return }
            self.status.stringValue = L10n.f("photoLibrary.downloading", "正在下载… %d%%", Int(100 * min(1, max(0, value))))
        }, completion: { [weak self] result in
            guard let self, self.generation == token, case .preparing = self.phase, self.checkAccess() else { return }
            self.cancelPrepare = nil
            switch result {
            case let .success(input):
                self.phase = .editing(input)
                self.status.stringValue = ""
                self.canvas.set(image: input.image, resetToFit: true, isNew: true)
                self.applyPendingIntent()
            case let .failure(error):
                switch error as? LibraryEditingError {
                case .notEditable, .livePhotoUnsupported:
                    self.pendingIntent = nil
                    self.phase = .unavailable
                case .cloud where !network:
                    self.phase = .cloud
                default:
                    self.phase = .prepareFailed(network: network)
                }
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

    private func updateCropInset() {
        let surface = statusBar.isHidden ? bar : statusBar
        let top = canvas.convert(surface.bounds, from: surface).minY
        canvas.cropBottomInset = max(0, canvas.bounds.maxY - top)
    }

    override func layout() {
        super.layout()
        if canvas.isCropping { updateCropInset() }
    }

    func beginCrop() {
        guard canStartCrop, window?.attachedSheet == nil, checkAccess() else { return }
        layoutSubtreeIfNeeded()
        updateCropInset()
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
        guard canSaveDraft, let input = editableInput, let output = canvas.completedEditImage,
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
