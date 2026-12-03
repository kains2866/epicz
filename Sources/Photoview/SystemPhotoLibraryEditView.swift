import AppKit

/// One full-resolution draft belongs to one version of one library asset.
@MainActor
final class SystemPhotoLibraryEditView: NSView {
    let item: LibraryImageItem
    var checkAccess: () -> Bool = { false }
    var onFinish: (() -> Void)?

    private let provider: LibraryEditingProviding
    private let canvas = ZoomableImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let tools = NSStackView()
    private var cancelPrepare: (() -> Void)?
    private var generation = 0
    private var validating = false
    private var invalidated = false

    private enum Phase {
        case preparing, prepareFailed, editing(LibraryEditingInput), saving
        case saveFailed(LibraryEditingInput), unavailableAfterSaveFailure, stopped
    }
    private var phase = Phase.preparing
    private var isSaving: Bool {
        if case .saving = phase { return true }
        return false
    }

    var protectsDraft: Bool { isSaving || canvas.hasPendingRotation || canvas.isCropping }

    private lazy var left = control("menu.rotateCCW", "向左旋转 90°", #selector(turnLeft), symbol: "rotate.left")
    private lazy var right = control("menu.rotateCW", "向右旋转 90°", #selector(turnRight), symbol: "rotate.right")
    private lazy var crop = control("split.mode.crop", "裁剪", #selector(toggleCrop), symbol: "crop")
    private lazy var done = control("rot.bar.done", "完成", #selector(toggleCrop))
    private lazy var cancel = control("alert.cancel", "取消", #selector(discard))
    private lazy var retry = control("photoLibrary.retry", "重试", #selector(prepare))
    private lazy var dismiss = control("trashhelp.ok", "好", #selector(discard))
    private lazy var save = control("exp.preset.saveName", "保存", #selector(saveEdit))
    private weak var lockedCloseButton: NSButton?
    private var previousCloseEnabled = false

    init(item: LibraryImageItem, provider: LibraryEditingProviding) {
        self.item = item
        self.provider = provider
        super.init(frame: .zero)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        canvas.onCropApply = { [weak self] in self?.toggleCrop() }
        canvas.onEscape = { [weak self] in self?.cancelOperation(nil) }
        canvas.onMouseDown = { [weak self] in self?.focus() }
        canvas.onRotate = { [weak self] in self?.updateControls() }
        canvas.onKeyIntercept = { [weak self] event in
            guard let self, let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .rotateCW, .rotateCCW:
                if self.canAdjust { self.canvas.rotate(clockwise: action == .rotateCW ? 1 : -1) }
                return true
            case .zoomIn, .zoomOut, .zoomAtPointer, .actualSize: return false
            default: return true
            }
        }
        for button in [left, right, crop, done, retry, cancel, save, dismiss] { tools.addArrangedSubview(button) }
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.lineBreakMode = .byTruncatingTail
        for child in [tools, status, canvas] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            tools.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            tools.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: tools.leadingAnchor, constant: -8),
            status.centerYAnchor.constraint(equalTo: tools.centerYAnchor),
            status.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            canvas.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 6),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        // Keep localized controls at their intrinsic width while a long error wraps.
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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

    private var canAdjust: Bool { editableInput != nil && !validating && !invalidated }

    private func updateControls() {
        let ready = editableInput != nil || isSaving
        canvas.isHidden = !ready || validating || invalidated
        for button in [left, right, crop, done, save] {
            button.isHidden = !ready
            button.isEnabled = canAdjust
        }
        done.isHidden = !ready || !canvas.isCropping
        crop.isHidden = !ready || canvas.isCropping
        save.isEnabled = canAdjust && canvas.hasPendingRotation && !canvas.isCropping
        if case .unavailableAfterSaveFailure = phase {
            dismiss.isHidden = false
        } else {
            dismiss.isHidden = true
        }
        cancel.isHidden = !dismiss.isHidden
        cancel.isEnabled = !isSaving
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
        window?.makeFirstResponder(canAdjust ? canvas : self)
    }

    override func cancelOperation(_ sender: Any?) {
        if canvas.isCropping && canAdjust {
            canvas.endCrop(apply: false)
            focus()
        } else if !protectsDraft {
            discard()
        }
    }

    func setValidating(_ value: Bool) {
        validating = value
        updateControls()
        focus()
    }

    /// Keep a submitted save's outcome available even if Photos removes or replaces its asset.
    func canContinue(with current: LibraryImageItem?) -> Bool {
        if current == item {
            setValidating(false)
            return true
        }
        switch phase {
        case .saveFailed: phase = .unavailableAfterSaveFailure
        case .saving, .unavailableAfterSaveFailure: break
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

    @objc private func turnLeft() { if canAdjust { canvas.rotate(clockwise: -1) } }
    @objc private func turnRight() { if canAdjust { canvas.rotate(clockwise: 1) } }

    @objc private func toggleCrop() {
        guard canAdjust else { return }
        if canvas.isCropping {
            canvas.endCrop(apply: true)
        } else {
            canvas.beginCrop()
            canvas.setCropAspect(.free, swapped: false)
        }
        updateControls()
        focus()
    }

    @objc private func discard() {
        if !isSaving { onFinish?() }
    }

    @objc private func saveEdit() {
        guard canAdjust, let input = editableInput, !canvas.isCropping, canvas.hasPendingRotation,
              let output = canvas.unfilteredDisplayImage, checkAccess() else { return }
        phase = .saving
        generation += 1
        let token = generation
        status.stringValue = L10n.t("msg.rotSaving", "保存中…")
        updateControls()
        provider.save(input: input, image: output) { [weak self] result in
            guard let self, self.generation == token, self.isSaving, self.checkAccess() else { return }
            switch result {
            case .success:
                self.onFinish?()
            case let .failure(error):
                switch error as? LibraryEditingError {
                case .changed, .permission, .notEditable, .livePhotoUnsupported, .invalidInput:
                    self.clearInaccessibleImage()
                default: break
                }
                self.phase = self.invalidated ? .unavailableAfterSaveFailure : .saveFailed(input)
                self.status.stringValue = L10n.f("msg.rotFailed", "保存失败： %@", error.localizedDescription)
                self.updateControls()
            }
        }
    }

    private func unlockClose() {
        lockedCloseButton?.isEnabled = previousCloseEnabled
        lockedCloseButton = nil
    }

    func stop() {
        generation += 1
        phase = .stopped
        let cancel = cancelPrepare
        cancelPrepare = nil
        cancel?()
        unlockClose()
        canvas.set(image: nil, resetToFit: true, isNew: true)
    }
}
