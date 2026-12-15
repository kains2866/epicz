import AppKit
import UniformTypeIdentifiers

enum LibraryEditResult: Equatable {
    case discarded, saved, created(localIdentifier: String), reverted
}

/// One full-resolution draft belongs to one version of one library asset.
@MainActor
final class SystemPhotoLibraryEditView: NSView {
    let item: LibraryImageItem
    private let albumID: String?
    var checkAccess: () -> Bool = { false }
    var refreshAfterConflict: (() -> Void)?
    var canWriteContent: () -> Bool = { false }
    var onFinish: ((LibraryEditResult) -> Void)?
    enum LeaveDecision { case save, create, discard, continueEditing }
    var leaveDecision: (() -> LeaveDecision)?
    var confirmation: ((String) -> Bool)?
    var initialFilter: EpiczLUTPanel.Selection?
    var copyInScope = true
    private var panel: EpiczLUTPanel?
    private let preview = EpiczLUTRendering.Preview()
    private var filter: EpiczLUTPanel.Selection?
    private var loadingFilter = false
    private var filterFailed = false
    private var rendered: (recipe: LibraryEditRecipe, image: CGImage)?
    private var filterTask: Task<Void, Never>?
    private var afterSave: (() -> Void)?
    private var recipe: LibraryEditRecipe? {
        guard var value = editableInput?.recipe else { return nil }
        canvas.recordGeometry(in: &value)
        if !loadingFilter {
            value.lut = filter?.exportReference
            value.lutSHA256 = filter?.lut.sourceSHA256
        }
        return value
    }
    private var dirty: Bool { recipe != editableInput?.recipe || (loadingFilter && initialFilter != nil) }
    private var output: CGImage? {
        guard !loadingFilter, !filterFailed, panel?.exportBlockReason == nil,
              let geometry = canvas.completedEditImage else { return nil }
        return filter == nil ? geometry : (rendered?.recipe == recipe ? rendered?.image : nil)
    }
    var exportDirectory: URL?

    nonisolated static var saveTitle: String { L10n.t("photoLibrary.edit.save", "保存") }
    nonisolated static var createTitle: String { L10n.t("photoLibrary.edit.create", "另存为新照片") }
    nonisolated static var revertTitle: String { L10n.t("photoLibrary.edit.revert", "恢复图库原片") }
    nonisolated static var exportTitle: String { L10n.t("photoLibrary.edit.exportDraft", "导出到文件…") }

    private let provider: LibraryEditingProviding
    private let details: LibraryDetailsProviding
    private let canvas = ZoomableImageView()
    private let unsaved = NSTextField(labelWithString: L10n.t("photoLibrary.edit.unsaved", "未保存的编辑"))
    private let status = NSTextField(wrappingLabelWithString: "")
    private let statusBar = NSVisualEffectView()
    enum Intent { case edit, left, right, crop }
    private var pendingIntent: Intent?
    // A rotation shortcut from browsing has already supplied the draft's initial turn.
    var openingRotationKey: UInt16?
    private let bar = ViewerActionBar()
    private let tools = ViewerActionBar()
    private let rotationBar = RotationBar(allowsSplit: false)
    private let bottomControls = NSStackView()
    private(set) var draftExport: LibraryPhotoExport?
    private var cancelPrepare: (() -> Void)?
    private var generation = 0
    private var validating = false
    // A newer snapshot authorizes export of the draft pixels only. Never rebase a PhotoKit write.
    private var conflicted = false
    private var exportRevision: LibraryImageItem?
    private var invalidated: Bool { conflicted && exportRevision == nil }

    private enum Phase {
        case preparing, cloud, prepareFailed(network: Bool), editing(LibraryEditingInput), saving
        case saveFailed(LibraryEditingInput), unavailable, stopped
    }
    private var phase = Phase.preparing
    private var isSaving: Bool {
        if case .saving = phase { return true }
        return false
    }

    var busy: Bool { isSaving || draftExport != nil }
    var protectsDraft: Bool { busy || dirty || canvas.isCropping }

    private lazy var geometry = zip(
        ViewerBarAction.geometry(left: #selector(turnLeft), right: #selector(turnRight), crop: #selector(beginCrop)),
        ["menu.rotateCCW", "menu.rotateCW", "split.mode.crop"]
    ).map { $0.control(target: self, identifier: $1) }
    private lazy var cancel = control("alert.cancel", "取消", #selector(discard))
    private lazy var cancelExport: NSButton = {
        let button = control("alert.cancel", "取消", #selector(cancelDraftExport))
        button.identifier = NSUserInterfaceItemIdentifier("photoLibrary.edit.cancelExport")
        return button
    }()
    private lazy var retry = control("photoLibrary.retry", "重试", #selector(retryPreparation))
    private lazy var download = control("update.download", "下载", #selector(downloadOriginal))
    private lazy var dismiss = control("trashhelp.ok", "好", #selector(discard))
    private lazy var save = localizedControl("photoLibrary.edit.save", Self.saveTitle, #selector(saveEdit))
    private lazy var create = localizedControl("photoLibrary.edit.create", Self.createTitle, #selector(saveAsNew))
    private lazy var revert = localizedControl("photoLibrary.edit.revert", Self.revertTitle, #selector(revertOriginal))
    private lazy var filters = control("lut.panel.title", "LUT 滤镜", #selector(toggleFilters))
    private lazy var export = localizedControl("photoLibrary.edit.exportDraft", Self.exportTitle, #selector(exportDraftCopy))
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
        canvas.onKeyUp = { [weak self] in self?.handleOpeningRotationKey($0) ?? false }

        rotationBar.onDegrees = { [weak self] in self?.setAngle($0) }
        rotationBar.onReset = { [weak self] in self?.setAngle(0) }
        rotationBar.onCancel = { [weak self] in self?.finishCrop(apply: false) }
        rotationBar.onDone = { [weak self] in self?.finishCrop(apply: true) }
        rotationBar.onAspect = { [weak self] aspect in
            guard let self, self.canAdjust, self.checkAccess() else { return }
            self.canvas.setCropAspect(aspect, swapped: false)
        }
        rotationBar.onSwap = { [weak self] in
            guard let self, self.canAdjust, self.checkAccess() else { return }
            self.canvas.setCropAspect(self.canvas.cropAspect, swapped: !self.canvas.cropAspectSwapped)
        }
        canvas.onCropChange = { [weak self] in self?.syncCropBar() }
        save.bezelColor = .controlAccentColor
        save.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        save.toolTip = L10n.t("photoLibrary.edit.updateTip", "更新当前照片，可恢复原片")
        create.toolTip = L10n.t("photoLibrary.edit.createTip", "在图库新增一张，保留当前版本")
        for control in geometry.map(\.view) + [filters, revert] { tools.stack.addArrangedSubview(control) }
        for control in [cancelExport, download, retry, cancel, export, create, save, dismiss] {
            bar.stack.addArrangedSubview(control)
        }
        unsaved.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let statusLabels = NSStackView(views: [unsaved, status])
        statusLabels.orientation = .vertical
        statusLabels.alignment = .centerX
        statusLabels.spacing = 3
        statusLabels.translatesAutoresizingMaskIntoConstraints = false
        for label in [unsaved, status] {
            label.textColor = .labelColor
            label.alignment = .center
        }
        status.maximumNumberOfLines = 3
        statusBar.material = .hudWindow
        statusBar.blendingMode = .withinWindow
        statusBar.state = .active
        statusBar.wantsLayer = true
        statusBar.layer?.cornerRadius = 8
        status.translatesAutoresizingMaskIntoConstraints = false
        statusBar.addSubview(statusLabels)
        bottomControls.orientation = .vertical
        bottomControls.alignment = .centerX
        bottomControls.spacing = 6
        for row in [statusBar, rotationBar, tools, bar] { bottomControls.addArrangedSubview(row) }
        bottomControls.setCustomSpacing(10, after: rotationBar)
        for child in [canvas, bottomControls] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            bottomControls.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottomControls.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            bottomControls.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            statusBar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            statusLabels.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            statusLabels.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            statusLabels.topAnchor.constraint(equalTo: statusBar.topAnchor, constant: 4),
            statusLabels.bottomAnchor.constraint(equalTo: statusBar.bottomAnchor, constant: -4),
            canvas.topAnchor.constraint(equalTo: topAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomControls.topAnchor, constant: -4),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func control(_ key: String, _ fallback: String, _ action: Selector) -> NSButton {
        localizedControl(key, L10n.t(key, fallback), action)
    }

    private func localizedControl(_ key: String, _ title: String, _ action: Selector) -> NSButton {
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
    var canSubmitDraft: Bool { canAdjust && dirty && output != nil }
    var canSaveDraft: Bool { !conflicted && canSubmitDraft && editableInput?.canUpdate == true && canWriteContent() }
    var canCreateDraft: Bool { !conflicted && canSubmitDraft && editableInput?.canAdd == true }
    var canRevert: Bool { !conflicted && canStartCrop && editableInput?.canRevert == true && canWriteContent() }
    var canStartCrop: Bool { canAdjust && !canvas.isCropping }

    private func updateControls() {
        let ready = (editableInput != nil || isSaving) && !invalidated
        let cropping = canvas.isCropping
        canvas.isHidden = !ready || validating
        for control in geometry {
            control.button.isEnabled = canAdjust
            control.view.isHidden = !ready || (control.button.action == #selector(beginCrop) && cropping)
        }
        if ready && cropping && canAdjust {
            rotationBar.showStraighten(degrees: canvas.fineDegrees)
            syncCropBar()
        } else {
            rotationBar.showPending(false)
        }
        tools.isHidden = !ready
        filters.isEnabled = canAdjust && !loadingFilter
        revert.isHidden = !ready || cropping
        revert.isEnabled = canRevert
        for button in [save, export, create] {
            button.isHidden = !ready || cropping
        }
        save.isEnabled = canSaveDraft
        create.isEnabled = canCreateDraft
        export.isEnabled = canSubmitDraft
        unsaved.isHidden = !ready || validating || !(cropping || dirty)
        status.isHidden = status.stringValue.isEmpty
        statusBar.isHidden = unsaved.isHidden && status.isHidden
        if case .unavailable = phase {
            dismiss.isHidden = false
        } else {
            dismiss.isHidden = true
        }
        cancel.isHidden = !dismiss.isHidden || draftExport != nil
        cancel.isEnabled = !isSaving
        cancelExport.isHidden = draftExport == nil || invalidated
        if busy {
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
        if handleOpeningRotationKey(event) { return }
        if canLeavePreparation || canStartCrop, let action = Shortcuts.action(for: event) {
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

    override func keyUp(with event: NSEvent) {
        if !handleOpeningRotationKey(event) { super.keyUp(with: event) }
    }

    func handleOpeningRotationKey(_ event: NSEvent) -> Bool {
        guard openingRotationKey == event.keyCode else { return false }
        if event.type == .keyDown && event.isARepeat { return true }
        openingRotationKey = nil
        return event.type == .keyUp
    }

    override func cancelOperation(_ sender: Any?) {
        if draftExport != nil {
            cancelDraftExport()
        } else if canvas.isCropping && canAdjust {
            finishCrop(apply: false)
        } else if !busy {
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
        if current == (conflicted ? exportRevision : item) {
            setValidating(false)
            return true
        }
        guard protectsDraft || conflicted else { return false }
        conflicted = true
        exportRevision = current?.id == item.id ? current : nil
        cancelDraftExport()
        panel?.close()
        status.stringValue = LibraryEditingError.changed.localizedDescription
        setValidating(false)
        return true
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
                if input.requiresConfirmation && !self.acceptFlattened(input, network: network) { return }
                guard self.generation == token, self.checkAccess() else { return }
                self.phase = .editing(input)
                self.status.stringValue = ""
                self.canvas.set(image: input.image, resetToFit: true, isNew: true)
                if input.recipe.turns != 0 || input.recipe.degrees != 0 || input.recipe.crop != nil {
                    self.canvas.restoreGeometry(input.recipe)
                }
                self.loadFilter(input.recipe)
                self.applyPendingIntent()
                self.refreshFilter()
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

    private func acceptFlattened(_ input: LibraryEditingInput, network: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = input.missingLUTDigest == nil
            ? L10n.t("photoLibrary.edit.baked", "将从当前照片的已保存效果开始编辑。保存后，之前的调整可能无法再单独修改。")
            : L10n.t("photoLibrary.edit.flatten", "无法恢复原参数。请重新关联相同的 LUT，或基于当前成片开始新编辑。保存后可能无法继续调整旧参数。")
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.addButton(withTitle: L10n.t("menu.edit", "编辑"))
        if input.missingLUTDigest != nil { alert.addButton(withTitle: L10n.t("photoLibrary.edit.relink", "重新关联 LUT…")) }
        let response = alert.runModal()
        if response == .alertSecondButtonReturn { return true }
        guard response == .alertThirdButtonReturn, let digest = input.missingLUTDigest else { onFinish?(.discarded); return false }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        guard picker.runModal() == .OK, let url = picker.url else { onFinish?(.discarded); return false }
        let token = generation
        Task { [weak self] in
            let ok = await Task.detached(priority: .userInitiated) {
                (try? LibraryEditRecipe.relink(url, digest: digest, store: .applicationSupport())) != nil
            }.value
            guard let self, generation == token, checkAccess() else { return }
            if ok { prepare(network: network) }
            else {
                phase = .prepareFailed(network: network)
                status.stringValue = L10n.t("photoLibrary.edit.wrongLUT", "请选择与原滤镜内容相同的 .cube 文件。")
                updateControls()
            }
        }
        return false
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if handleOpeningRotationKey(event) { return true }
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
        case .exportAs: exportDraftCopy()
        case .lutPanel: toggleFilters()
        case .prev, .next, .first, .last:
            if canStartCrop { keyDown(with: event) }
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

    private func setAngle(_ value: Double) {
        guard canAdjust, canvas.isCropping, checkAccess() else { return }
        canvas.setStraighten(degrees: (value * 10).rounded() / 10)
    }

    private func syncCropBar() {
        rotationBar.setAspect(canvas.cropAspect, swapped: canvas.cropAspectSwapped)
        rotationBar.setOutputSize(canvas.pixelSize)
        rotationBar.setDegrees(canvas.fineDegrees)
    }

    @objc func beginCrop() {
        guard canStartCrop, window?.attachedSheet == nil, checkAccess() else { return }
        canvas.beginCrop(initialAspect: .free)
        refreshFilter()
        updateControls()
        layoutSubtreeIfNeeded()
        focus()
    }

    private func finishCrop(apply: Bool) {
        guard canAdjust, canvas.isCropping, checkAccess() else { return }
        canvas.endCrop(apply: apply)
        focus()
    }

    private func geometryChanged() {
        refreshFilter()
        let message = LibraryEditingError.encoding.localizedDescription
        if !canvas.isCropping, canvas.hasPendingRotation, canvas.completedEditImage == nil {
            status.stringValue = message
        } else if status.stringValue == message {
            status.stringValue = ""
        }
        updateControls()
    }

    private func loadFilter(_ saved: LibraryEditRecipe) {
        // Preparation can finish while a Photos snapshot is being revalidated. The
        // initial selection belongs to this draft even while its controls are locked.
        if let initialFilter { filter = initialFilter; return }
        guard let ref = saved.lut else { return }
        loadingFilter = true
        filterTask = Task { [weak self] in
            let asset = EpiczLUTAsset(id: ref.assetID, name: ref.assetName)
            let value = await Task.detached(priority: .userInitiated) {
                try? EpiczLUTStore.applicationSupport().load(asset)
            }.value
            guard let self, !Task.isCancelled else { return }
            loadingFilter = false
            guard let value, value.sourceSHA256 == saved.lutSHA256 else { failFilter(); return }
            filter = .init(asset: asset, lut: value, intensity: ref.intensity)
            refreshFilter()
        }
    }

    private func changeFilter(_ selection: EpiczLUTPanel.Selection?) {
        guard editableInput != nil, !invalidated, draftExport == nil else { return }
        filterTask?.cancel()
        loadingFilter = false
        filterFailed = false
        filter = selection
        refreshFilter()
    }

    private func failFilter() {
        rendered = nil
        filterFailed = true
        status.stringValue = L10n.t("exp.preset.lutUnavailable", "LUT 无法使用")
        updateControls()
    }

    private func refreshFilter() {
        preview.cancel()
        rendered = nil
        guard let source = canvas.unfilteredDisplayImage else { return }
        if filter == nil { canvas.setLUTPreview(nil, for: source) }
        if !filterFailed, status.stringValue == L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") { status.stringValue = "" }
        if let filter, let recipe, let input = editableInput {
            let cropping = canvas.isCropping
            let finish: @MainActor (Result<CGImage, Error>) -> Void = { [weak self] result in
                guard let self, self.canvas.unfilteredDisplayImage === source, self.editableInput != nil else { return }
                switch result {
                case .success(let image):
                    // A successfully retried render can recover a temporary failure. A
                    // different unresolved panel selection must still block submission.
                    if self.filterFailed, self.panel?.exportBlockReason == nil {
                        self.filterFailed = false
                        if self.status.stringValue == L10n.t("exp.preset.lutUnavailable", "LUT 无法使用") { self.status.stringValue = "" }
                    }
                    if !cropping { self.rendered = (recipe, image) }
                    self.canvas.setLUTPreview(image, for: source, intensity: filter.intensity)
                    self.updateControls()
                case .failure: self.failFilter()
                }
            }
            if cropping {
                preview.request(image: source, selection: filter, completion: finish)
            } else if let geometry = canvas.completedEditImage {
                preview.request(base: input.image, geometry: geometry, recipe: recipe, resolved: filter.lut, completion: finish)
            }
        }
        updateControls()
    }

    @objc func toggleFilters() {
        guard canAdjust, !loadingFilter, let window, window.attachedSheet == nil else { return }
        if let panel, panel.window?.isVisible == true { panel.close(); return }
        if panel == nil {
            let controls = EpiczLUTPanel()
            if let filter { controls.showSelection(filter) }
            controls.onChange = { [weak self] in self?.changeFilter($0) }
            controls.onSelectionFailure = { [weak self] in self?.failFilter() }
            panel = controls
        }
        panel?.show(attachedTo: window, sender: nil)
    }

    private func stopFilters() {
        preview.cancel()
        filterTask?.cancel()
        panel?.close()
        panel = nil
        filter = nil
        rendered = nil
        initialFilter = nil
    }

    private func confirm(_ message: String, action: String) -> Bool {
        if let confirmation { return confirmation(message) }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.addButton(withTitle: action)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func askToLeave() -> LeaveDecision {
        if let leaveDecision { return leaveDecision() }
        let alert = NSAlert()
        alert.messageText = L10n.t("photoLibrary.edit.leave", "要保存对这张照片的修改吗？")
        alert.addButton(withTitle: Self.saveTitle).isEnabled = canSaveDraft
        alert.addButton(withTitle: Self.createTitle).isEnabled = canCreateDraft
        alert.addButton(withTitle: L10n.t("photoLibrary.edit.discard", "放弃修改")).hasDestructiveAction = true
        alert.addButton(withTitle: L10n.t("photoLibrary.edit.stay", "继续编辑")).keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .create
        case .alertThirdButtonReturn: return .discard
        default: return .continueEditing
        }
    }

    @objc private func discard() { requestLeave() }

    private(set) var navigationID: String?
    func requestLeave(target: String? = nil, then action: (() -> Void)? = nil) {
        guard !busy, window?.attachedSheet == nil else { return }
        navigationID = target
        defer { if !isSaving { navigationID = nil } }
        switch protectsDraft ? askToLeave() : .discard {
        case .continueEditing: focus()
        case .discard: onFinish?(.discarded); action?()
        case .save: submit(createNew: false, then: action)
        case .create: submit(createNew: true, then: action)
        }
    }

    @objc func saveEdit() { submit(createNew: false) }
    @objc func saveAsNew() { submit(createNew: true) }

    @objc func revertOriginal() {
        guard canRevert, let input = editableInput, checkAccess(), window?.attachedSheet == nil else { return }
        if dirty {
            switch askToLeave() {
            case .save: saveEdit(); return
            case .create: saveAsNew(); return
            case .continueEditing: return
            case .discard: break
            }
        }
        guard confirm(L10n.t("photoLibrary.edit.revertWarning", "将移除这张照片的所有已保存编辑，包括其他应用的修改，恢复到图库原片。"), action: Self.revertTitle), canRevert, checkAccess() else { return }
        beginSave(input) { finish in
            provider.revert(item: item, albumID: albumID) { finish($0.map { .reverted }) }
        }
    }

    private func submit(createNew: Bool, then action: (() -> Void)? = nil) {
        guard createNew ? canCreateDraft : canSaveDraft, let input = editableInput, let output, let recipe,
              window?.attachedSheet == nil, checkAccess() else { return }
        if createNew {
            var message = L10n.t("photoLibrary.edit.flatCopy", "新照片将以当前效果作为原片，之前的调整无法单独撤销。")
            if !copyInScope { message += "\n" + L10n.t("photoLibrary.edit.location", "新照片将保存到系统图库，可能不会出现在当前列表中。") }
            guard confirm(message, action: Self.createTitle), canCreateDraft, checkAccess() else { return }
        }
        afterSave = action
        beginSave(input) { finish in
            if createNew {
                provider.saveAsNew(input: input, image: output, recipe: recipe, albumID: albumID) {
                    finish($0.map { .created(localIdentifier: $0) })
                }
            } else {
                provider.save(input: input, image: output, recipe: recipe, albumID: albumID) { finish($0.map { .saved }) }
            }
        }
    }

    private func beginSave(_ input: LibraryEditingInput, perform: (@escaping (Result<LibraryEditResult, Error>) -> Void) -> Void) {
        panel?.close()
        phase = .saving
        generation += 1
        let token = generation
        status.stringValue = L10n.t("msg.rotSaving", "保存中…")
        updateControls()
        perform { [weak self] result in
            guard let self, self.generation == token, self.isSaving, self.checkAccess() else { return }
            let action = self.afterSave
            self.afterSave = nil
            switch result {
            case .success(let outcome):
                self.onFinish?(outcome)
                action?()
            case let .failure(error):
                self.navigationID = nil
                self.phase = .saveFailed(input)
                self.status.stringValue = L10n.f("msg.rotFailed", "保存失败： %@", error.localizedDescription)
                if let reason = error as? LibraryEditingError, reason == .changed || reason == .permission {
                    self.conflicted = true
                    self.refreshAfterConflict?()
                }
                self.updateControls()
            }
        }
    }

    @objc func exportDraftCopy() {
        guard canSubmitDraft, let input = editableInput, let output,
              let window, window.attachedSheet == nil, checkAccess() else { return }
        let operation = LibraryPhotoExport()
        panel?.close()
        draftExport = operation
        status.stringValue = L10n.t("msg.exporting", "导出中…")
        updateControls()
        focus()
        let pixels = conflicted ? LibraryEditingInput(image: input.image) : input
        operation.beginDraft(item: exportRevision ?? item, albumID: conflicted ? nil : albumID, input: pixels, image: output, provider: details, in: window,
                             directory: exportDirectory, isCurrent: { [weak self, weak operation] in
            guard let self, let operation else { return false }
            return self.draftExport === operation && self.checkAccess()
        }) { [weak self] result in
            guard let self else { return }
            self.draftExport = nil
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
        stopFilters()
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
