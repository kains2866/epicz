import AppKit

/// Keep number shortcuts local to the export accessory, including native save panels.
private final class ExportPresetButton: NSPopUpButton {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, isEnabled, let menu,
              event.modifierFlags.intersection(KeyCombo.relevantMods) == [.command, .option],
              let digit = event.charactersIgnoringModifiers, digit.count == 1, ("1"..."9").contains(digit)
        else { return super.performKeyEquivalent(with: event) }
        if event.isARepeat { return true }
        menu.delegate?.menuNeedsUpdate?(menu)
        for item in menu.items {
            guard let actions = item.submenu, let index = actions.items.firstIndex(where: { $0.keyEquivalent == digit }) else { continue }
            if actions.items[index].isEnabled { actions.performActionForItem(at: index) } else { NSSound.beep() }
            return true
        }
        return false
    }
}

final class EpiczExportPresetUI: NSObject, NSMenuDelegate {
    typealias LUTStoreProvider = @Sendable () throws -> EpiczLUTStore
    static var debugLUTStore: LUTStoreProvider?

    static func initialQuality(_ savedQuality: Double) -> Double {
        let range = EpiczExportPreset.qualityRange
        return savedQuality.isFinite ? min(max(savedQuality, range.lowerBound), range.upperBound) : 85
    }

    let view: NSStackView
    var onApply: ((_ formatIndex: Int, _ quality: Double) -> Void)?
    var onValidationChange: ((Bool) -> Void)?
    var confirmationError: ExportConfirmationError? {
        if validation != nil { return .pendingLUT }
        return requiresLUTSelection ? .interruptedLUT : nil
    }

    private let presetButton = ExportPresetButton(frame: .zero, pullsDown: true)
    private let lutButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let store: EpiczExportPresetStore
    private let lutStore: LUTStoreProvider
    private let formatPopup: NSPopUpButton
    private let slider: NSSlider
    private let options: ExportOptionsView
    private let formats: [EpiczExportPreset.Format?]
    private var validation: (id: UUID, lut: EpiczExportPreset.LUT, task: Task<Void, Never>, apply: () -> Void)?
    private var requiresLUTSelection = false
    private var lutToRetry: EpiczExportPreset.LUT?

    init(store: EpiczExportPresetStore, lutStore: @escaping LUTStoreProvider, popup: NSPopUpButton,
         slider: NSSlider, options: ExportOptionsView, formats: [EpiczExportPreset.Format?]) {
        self.store = store
        self.lutStore = Self.debugLUTStore ?? lutStore
        formatPopup = popup
        self.slider = slider
        self.options = options
        self.formats = formats
        view = NSStackView(views: [presetButton, lutButton])
        super.init()
        view.spacing = 8
        view.alignment = .centerY
        view.distribution = .fillEqually
        configure(presetButton, label: L10n.t("exp.preset.menu", "导出预设"))
        configure(lutButton, label: L10n.t("exp.preset.lut", "LUT"))
        options.onLUTChange = { [weak self] in self?.updateLUTTitle() }
        updateLUTTitle()
    }

    deinit { validation?.task.cancel() }

    func focusPresetMenu() {
        presetButton.window?.makeFirstResponder(presetButton)
    }

    func validateInheritedLUT(_ lut: EpiczExportPreset.LUT) {
        requiresLUTSelection = true
        lutToRetry = lut
        validateLUTSelection(lut)
    }

    func interruptValidationForEdit() {
        guard let validation else { return }
        requiresLUTSelection = true
        lutToRetry = validation.lut
        cancelPendingValidation()
    }

    private func cancelPendingValidation() {
        guard let validation else { return }
        self.validation = nil
        validation.task.cancel()
        updateValidationState()
    }

    private func applyValidatedSelection(_ apply: () -> Void) {
        requiresLUTSelection = false
        lutToRetry = nil
        apply()
        updateValidationState()
    }

    private func configure(_ button: NSPopUpButton, label: String) {
        button.addItem(withTitle: label)
        button.setAccessibilityLabel(label)
        button.menu?.delegate = self
        button.menu?.autoenablesItems = false
        button.cell?.lineBreakMode = .byTruncatingTail
    }

    private var noLUTTitle: String { L10n.t("wm.none", "无") }
    static var validatingLUTTitle: String { L10n.t("exp.preset.lutValidating", "正在验证 LUT…") }

    private func retryTitle(for lut: EpiczExportPreset.LUT) -> String {
        "\(L10n.t("pro.clip.retry", "重试")) \(lut.assetName)"
    }

    private func updateLUTTitle() {
        let value: String
        let title: String
        if validation != nil {
            value = Self.validatingLUTTitle
            title = value
        } else {
            value = requiresLUTSelection ? L10n.t("panel.choose", "选择") : options.selectedLUT?.assetName ?? noLUTTitle
            title = L10n.f("exp.preset.lutValue", "LUT：%@", value)
        }
        lutButton.item(at: 0)?.title = title
        if validation == nil, let lutToRetry {
            lutButton.toolTip = retryTitle(for: lutToRetry)
        } else {
            lutButton.toolTip = confirmationError?.errorDescription ?? title
        }
        lutButton.setAccessibilityValue(value)
    }

    private func updateValidationState() {
        updateLUTTitle()
        onValidationChange?(confirmationError != nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: menu.items.count - 1) }
        if menu === presetButton.menu {
            populatePresets(menu)
        } else if menu === lutButton.menu {
            populateLUTs(menu)
        }
    }

    private func populatePresets(_ menu: NSMenu) {
        let save = item(L10n.t("exp.preset.save", "保存当前设置…"), #selector(savePreset))
        save.isEnabled = inputError == nil && confirmationError == nil
        menu.addItem(save)
        menu.addItem(.separator())
        do {
            let presets = try store.list()
            if presets.isEmpty { appendStatus(L10n.t("exp.preset.empty", "没有已保存的导出预设"), to: menu) }
            for (index, preset) in presets.enumerated() {
                let entry = NSMenuItem(title: preset.name, action: nil, keyEquivalent: "")
                let actions = NSMenu(title: preset.name)
                actions.autoenablesItems = false
                let apply = item(L10n.t("exp.preset.apply", "应用"), #selector(applyPreset(_:)), preset.name)
                apply.isEnabled = formats.contains(preset.format)
                if index < 9 {
                    apply.keyEquivalent = String(index + 1)
                    apply.keyEquivalentModifierMask = [.command, .option]
                }
                actions.addItem(apply)
                actions.addItem(item(L10n.t("exp.preset.rename", "重命名…"), #selector(renamePreset(_:)), preset.name))
                actions.addItem(item(L10n.t("exp.preset.delete", "删除…"), #selector(deletePreset(_:)), preset.name))
                entry.submenu = actions
                menu.addItem(entry)
            }
        } catch {
            appendStatus(L10n.t("exp.preset.readError", "无法读取导出预设"), to: menu)
        }
    }

    private func populateLUTs(_ menu: NSMenu) {
        let none = item(noLUTTitle, #selector(chooseLUT(_:)))
        none.state = options.selectedLUT == nil && confirmationError == nil ? .on : .off
        menu.addItem(none)
        if validation == nil, let lutToRetry {
            menu.addItem(item(retryTitle(for: lutToRetry), #selector(chooseLUT(_:)), lutToRetry))
        }
        menu.addItem(.separator())
        do {
            let looks = try lutStore().loadPresets()
            if looks.isEmpty { appendStatus(L10n.t("exp.preset.lutEmpty", "没有已保存的 LUT 预设"), to: menu) }
            for look in looks {
                let lut = EpiczExportPreset.LUT(assetID: look.lut.id, assetName: look.lut.name, intensity: look.intensity)
                let entry = item(look.name, #selector(chooseLUT(_:)), lut)
                entry.state = options.selectedLUT == lut ? .on : .off
                menu.addItem(entry)
            }
        } catch {
            appendStatus(L10n.t("exp.preset.lutReadError", "无法读取 LUT 预设"), to: menu)
        }
    }

    private var currentFormat: EpiczExportPreset.Format? {
        let index = formatPopup.indexOfSelectedItem
        guard formats.indices.contains(index), let format = formats[index],
              BatchConvert.formats.contains(where: { $0.uti == format.rawValue && $0.name == formatPopup.titleOfSelectedItem }) else { return nil }
        return format
    }

    var inputError: ExportConfirmationError? {
        currentFormat == nil ? .invalidFormat : options.limitError
    }

    func validateInput() throws {
        if let confirmationError { throw confirmationError }
        guard currentFormat != nil else {
            formatPopup.window?.makeFirstResponder(formatPopup)
            throw ExportConfirmationError.invalidFormat
        }
        try options.validateLimits()
    }

    private func item(_ title: String, _ action: Selector, _ value: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        return item
    }

    private func appendStatus(_ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private var presentation: ExportPresentation { options.watermarkRow.presentation }

    @objc private func savePreset() {
        guard confirmationError == nil, inputError == nil, let format = currentFormat, !presentation.busy else { return }
        let quality = slider.doubleValue
        var snapshot = options.options
        let lut = options.selectedLUT
        if lut != nil { snapshot.effect = nil }
        do {
            try validateInput()
        } catch {
            presentation.present(NSAlert(error: error), from: presetButton)
            return
        }
        promptName(title: L10n.t("exp.preset.save", "保存当前设置…")) { [weak self] name in
            guard let self else { return }
            try self.validateInput()
            guard format == self.currentFormat else { throw ExportConfirmationError.invalidFormat }
            let preset = try EpiczExportPreset(name: name, format: format, quality: quality, options: snapshot, lut: lut)
            try self.store.save(preset)
        }
    }

    @objc private func applyPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        cancelPendingValidation()
        do {
            let preset = try store.preset(named: name)
            guard let index = formats.firstIndex(of: preset.format) else { return }
            let apply: () -> Void = { [weak self] in self?.apply(preset, formatIndex: index) }
            if let lut = preset.lut {
                validate(lut, apply: apply)
            } else {
                applyValidatedSelection(apply)
            }
        } catch {
            explain(error)
        }
    }

    private func apply(_ preset: EpiczExportPreset, formatIndex: Int) {
        guard let onApply else { return }
        options.isPNG = preset.format == .png
        onApply(formatIndex, preset.quality)
        options.apply(preset.options, lut: preset.lut)
    }

    @objc private func renamePreset(_ sender: NSMenuItem) {
        guard let oldName = sender.representedObject as? String else { return }
        promptName(title: L10n.t("exp.preset.rename", "重命名…"), initial: oldName) { [store] name in
            try store.rename(named: oldName, to: name)
        }
    }

    @objc private func deletePreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("preset.deleteConfirm", "删除预设“%@”？", name)
        alert.informativeText = L10n.t("preset.deleteInfo", "只删除预设，已导出的照片不受影响。")
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.addButton(withTitle: L10n.t("preset.delete", "删除"))
        presentation.present(alert, from: presetButton) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            do { try self.store.delete(named: name) } catch { self.explain(error) }
        }
    }

    @objc private func chooseLUT(_ sender: NSMenuItem) {
        cancelPendingValidation()
        guard let lut = sender.representedObject as? EpiczExportPreset.LUT else {
            applyValidatedSelection {
                if options.selectedLUT != nil {
                    options.selectLUT(nil)
                }
            }
            return
        }
        validateLUTSelection(lut)
    }

    private func validateLUTSelection(_ lut: EpiczExportPreset.LUT) {
        validate(lut) { [weak self] in
            self?.options.selectLUT(lut)
        }
    }

    private struct UnavailableLUT: Error {
        let name: String
    }

    private func validate(_ lut: EpiczExportPreset.LUT, apply: @escaping () -> Void) {
        if options.selectedLUT == nil { requiresLUTSelection = true }
        let asset = EpiczLUTAsset(id: lut.assetID, name: lut.assetName)
        let id = UUID()
        let lutStore = self.lutStore
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<Void, UnavailableLUT>
            do {
                try Task.checkCancellation()
                let store = try lutStore()
                try Task.checkCancellation()
                _ = try store.load(asset)
                result = .success(())
            } catch {
                result = .failure(UnavailableLUT(name: asset.name))
            }
            guard !Task.isCancelled else { return }
            await self?.finishValidation(id: id, result: result)
        }
        validation = (id, lut, task, apply)
        updateValidationState()
    }

    @MainActor private func finishValidation(id: UUID, result: Result<Void, UnavailableLUT>) {
        guard let validation, validation.id == id else { return }
        self.validation = nil
        switch result {
        case .success:
            applyValidatedSelection(validation.apply)
        case .failure(let error):
            updateValidationState()
            explain(error)
        }
    }

    private func promptName(title: String, initial: String = "", save: @escaping (String) throws -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        let label = L10n.t("exp.preset.name", "预设名称")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.t("exp.preset.saveName", "保存"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.window.initialFirstResponder = field
        presentation.present(alert, from: presetButton) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            do { try save(field.stringValue) } catch { self?.explain(error) }
        }
    }

    private func explain(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch error {
        case let lut as UnavailableLUT:
            alert.messageText = L10n.t("exp.preset.lutUnavailable", "LUT 无法使用")
            alert.informativeText = L10n.f("exp.preset.lutUnavailableInfo", "无法载入“%@”。当前导出设置未更改。", lut.name)
        default:
            alert.messageText = L10n.t("exp.preset.error", "无法完成导出预设操作")
            switch error {
            case EpiczExportPresetError.invalidName:
                alert.informativeText = L10n.t("exp.preset.invalidName", "请输入有效的预设名称。")
            case EpiczExportPresetError.duplicateName(let name):
                alert.informativeText = L10n.f("exp.preset.duplicateName", "已存在名为“%@”的预设。", name)
            case EpiczExportPresetError.missingName(let name):
                alert.informativeText = L10n.f("exp.preset.missingName", "找不到名为“%@”的预设。", name)
            default:
                alert.informativeText = L10n.t("exp.preset.errorInfo", "请检查预设设置和存储权限后重试。")
            }
        }
        alert.addButton(withTitle: L10n.t("bc.ok", "好"))
        presentation.present(alert, from: error is UnavailableLUT ? lutButton : presetButton)
    }
}
