import AppKit
import UniformTypeIdentifiers

@MainActor
final class EpiczLUTPanel: NSWindowController {
    private final class FilterWindow: NSWindow {
        override func sendEvent(_ event: NSEvent) {
            guard attachedSheet == nil, let combo = KeyCombo(event: event) else {
                super.sendEvent(event)
                return
            }
            let escape = combo.keyCode == 53 && combo.modifiers.isEmpty
            let editing = firstResponder is NSText || (firstResponder as? NSControl)?.currentEditor() != nil
                || (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            if escape && event.isARepeat { return }
            if escape, let editor = firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText(),
               let field = editor.delegate as? NSTextField, field.currentEditor() === editor {
                if field.abortEditing() { makeFirstResponder(initialFirstResponder) }
                return
            }
            guard (escape && !editing) || (!escape && Shortcuts.owner(of: combo) == .lutPanel && (combo.isMenuCombo || !editing)) else {
                super.sendEvent(event)
                return
            }
            guard !event.isARepeat else { return }
            let viewerWindow = parent
            close()
            viewerWindow?.makeKey()
        }
    }

    struct Selection: Sendable {
        let asset: EpiczLUTAsset
        let lut: EpiczLUT
        let intensity: Double

        var exportReference: EpiczLUTReference {
            .init(assetID: asset.id, assetName: asset.name, intensity: intensity)
        }

        /// Renders off the main actor. Cancel the previous render when the selection or image changes.
        func render(_ image: CGImage) async throws -> CGImage {
            try await Renderer.shared.render(image, with: self)
        }
    }

    /// Delivers an already parsed LUT and its live intensity on the main actor, or nil when disabled.
    /// Starts disabled. Closing the panel leaves the current selection active.
    /// A preview host should cancel its previous render and check cancellation before displaying a result.
    var onChange: (@MainActor (Selection?) -> Void)?
    var onSelectionFailure: (@MainActor () -> Void)?
    var canApplyToPhoto = true {
        didSet { if oldValue != canApplyToPhoto { refreshControls() } }
    }
    var onApplyToPhoto: (() -> Void)? {
        didSet {
            applyPhoto.isHidden = onApplyToPhoto == nil
            window?.contentMinSize.height = onApplyToPhoto == nil ? 336 : 386
        }
    }
    private lazy var applyPhoto = NSButton(title: L10n.t("photoLibrary.edit.apply", "应用到当前照片"), target: self, action: #selector(applyToPhoto))

    @objc private func applyToPhoto() {
        guard canApplyToPhoto, activeSelection != nil, exportBlockReason == nil else { return }
        onApplyToPhoto?()
    }

    func showSelection(_ selection: Selection) {
        invalidateSelection()
        if !assets.contains(where: { $0.id == selection.asset.id }) { assets.append(selection.asset) }
        rebuildMenu(selecting: .asset(selection.asset.id))
        apply(selection, choice: .asset(selection.asset.id))
    }

    private enum Choice: Equatable {
        case off
        case asset(UUID)
        case preset(UUID)
    }

    private enum PresetEdit: Sendable {
        case save(String, EpiczLUTAsset, Double)
        case rename(UUID, String)
        case delete(UUID)
    }

    private enum PanelError: Error {
        case duplicateName
        case missingPreset
        case referenced([String])
    }

    private struct Library: Sendable {
        let assets: [EpiczLUTAsset]
        let archived: [EpiczLUTAsset]
        let presets: [EpiczLUTPreset]?
    }

    private static let panels = NSHashTable<EpiczLUTPanel>.weakObjects()
    private static var changingAssets: Set<UUID> = []
    private let store: EpiczLUTStore?
    private var assets: [EpiczLUTAsset] = []
    private var archived: [EpiczLUTAsset] = []
    private var needsRefresh = false
    private var loadingAssetID: UUID?
    private var presets: [EpiczLUTPreset] = []
    private var activeSelection: Selection?
    private var activeChoice: Choice = .off
    private var selectionTask: Task<Void, Never>?
    private var selectionRevision = UUID()
    private var importingSelectionRevision: UUID?
    private var selectionFailure: String?
    private var isUpdatingLibrary = false
    private var isEditingPreset = false
    private var errorMessage: String?

    private var isResolvingSelection: Bool {
        selectionTask != nil || importingSelectionRevision == selectionRevision
    }

    var exportBlockReason: String? {
        if isResolvingSelection { return L10n.t("lut.panel.working", "正在处理 LUT…") }
        return selectionFailure
    }

    private let popup = NSPopUpButton()
    private let slider: GallerySlider = {
        let control = GallerySlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
        control.configureTrack()
        return control
    }()
    private let percentage = NSTextField(labelWithString: "")
    private let presetName = NSTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var importButton = pillButton(L10n.t("lut.panel.import", "导入 .cube…"), self, #selector(openImporter))
    private let manage = NSPopUpButton(frame: .zero, pullsDown: true)
    private lazy var saveButton = NSButton(title: L10n.t("lut.panel.save", "保存预设"), target: self,
                                           action: #selector(savePreset))
    private lazy var renameButton = NSButton(title: L10n.t("lut.panel.rename", "重命名"), target: self,
                                             action: #selector(renamePreset))
    private lazy var deleteButton = NSButton(title: L10n.t("lut.panel.delete", "删除预设"), target: self,
                                             action: #selector(deletePreset))

    init(store: EpiczLUTStore? = nil) {
        self.store = store
        let window = FilterWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 392),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.contentMinSize = NSSize(width: 440, height: 372)
        window.title = L10n.t("lut.panel.title", "LUT 滤镜")
        Theme.styleWindow(window)
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        Self.panels.add(self)
        build(in: window)
        rebuildMenu()
        window.center()
        refreshLibrary()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        selectionTask?.cancel()
    }

    func show(attachedTo parent: NSWindow, sender: Any?) {
        if let window, window.parent !== parent { parent.addChildWindow(window, ordered: .above) }
        showWindow(sender)
    }

    override func showWindow(_ sender: Any?) {
        if window?.isVisible == false && !isUpdatingLibrary { refreshLibrary() }
        super.showWindow(sender)
    }

    private func build(in window: NSWindow) {
        guard let content = window.contentView else { return }

        let heading = NSTextField(labelWithString: window.title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .labelColor
        let headerBar = NSView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        heading.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(heading)
        let headerLine = ThemeHairline()
        headerBar.addSubview(headerLine)
        NSLayoutConstraint.activate([
            headerBar.heightAnchor.constraint(equalToConstant: 40),
            heading.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 72),
            heading.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerLine.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            headerLine.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
        ])

        let sourceLabel = NSTextField(labelWithString: L10n.t("lut.panel.source", "滤镜"))
        sourceLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        sourceLabel.textColor = .secondaryLabelColor
        popup.setAccessibilityLabel(sourceLabel.stringValue)
        popup.target = self
        popup.action = #selector(selectChoice)
        popup.menu?.autoenablesItems = false
        popup.cell?.lineBreakMode = .byTruncatingTail

        let intensityLabel = NSTextField(labelWithString: L10n.t("lut.panel.intensity", "强度"))
        intensityLabel.font = .systemFont(ofSize: 12, weight: .medium)
        intensityLabel.textColor = .secondaryLabelColor
        slider.target = self
        slider.action = #selector(changeIntensity)
        slider.isContinuous = true
        slider.setAccessibilityLabel(intensityLabel.stringValue)
        percentage.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        percentage.textColor = .labelColor
        percentage.alignment = .right
        percentage.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        let intensity = NSStackView(views: [intensityLabel, slider, percentage])
        intensity.alignment = .centerY
        intensity.spacing = 10

        let imports = NSStackView(views: [importButton, manage, NSView()])
        imports.spacing = 8
        manage.setAccessibilityLabel(L10n.t("lut.panel.manage", "管理 LUT"))

        let filterDivider = ThemeHairline()
        let filterCard = ThemeCardView()
        let filterStack = NSStackView(views: [sourceLabel, popup, imports, filterDivider, intensity])
        filterStack.orientation = .vertical
        filterStack.alignment = .leading
        filterStack.spacing = 9
        filterStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        filterStack.translatesAutoresizingMaskIntoConstraints = false
        filterCard.addSubview(filterStack)
        NSLayoutConstraint.activate([
            filterStack.leadingAnchor.constraint(equalTo: filterCard.leadingAnchor),
            filterStack.trailingAnchor.constraint(equalTo: filterCard.trailingAnchor),
            filterStack.topAnchor.constraint(equalTo: filterCard.topAnchor),
            filterStack.bottomAnchor.constraint(equalTo: filterCard.bottomAnchor),
            popup.widthAnchor.constraint(equalTo: filterStack.widthAnchor, constant: -28),
            imports.widthAnchor.constraint(equalTo: filterStack.widthAnchor, constant: -28),
            filterDivider.widthAnchor.constraint(equalTo: filterStack.widthAnchor, constant: -28),
            intensity.widthAnchor.constraint(equalTo: filterStack.widthAnchor, constant: -28),
        ])

        let nameLabel = L10n.t("lut.panel.presetName", "预设名称")
        presetName.placeholderString = nameLabel
        presetName.setAccessibilityLabel(nameLabel)
        presetName.isEditable = true
        presetName.usesSingleLineMode = true
        let actions = NSStackView(views: [saveButton, renameButton, deleteButton, NSView()])
        actions.spacing = 8
        let presetCard = ThemeCardView()
        let presetStack = NSStackView(views: [presetName, actions])
        presetStack.orientation = .vertical
        presetStack.alignment = .leading
        presetStack.spacing = 9
        presetStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        presetStack.translatesAutoresizingMaskIntoConstraints = false
        presetCard.addSubview(presetStack)
        NSLayoutConstraint.activate([
            presetStack.leadingAnchor.constraint(equalTo: presetCard.leadingAnchor),
            presetStack.trailingAnchor.constraint(equalTo: presetCard.trailingAnchor),
            presetStack.topAnchor.constraint(equalTo: presetCard.topAnchor),
            presetStack.bottomAnchor.constraint(equalTo: presetCard.bottomAnchor),
            presetName.widthAnchor.constraint(equalTo: presetStack.widthAnchor, constant: -28),
            actions.widthAnchor.constraint(equalTo: presetStack.widthAnchor, constant: -28),
        ])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 0
        let statusRow = NSStackView(views: [spinner, status])
        statusRow.alignment = .top
        statusRow.spacing = 8
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        spinner.setContentCompressionResistancePriority(.required, for: .horizontal)

        applyPhoto.isHidden = true
        applyPhoto.bezelStyle = .rounded
        applyPhoto.keyEquivalent = "\r"

        let stack = NSStackView(views: [filterCard, presetCard, applyPhoto, statusRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(headerBar)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: content.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14),
            filterCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            presetCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.initialFirstResponder = popup
        window.recalculateKeyViewLoop()
    }

    private func rebuildMenu(selecting choice: Choice? = nil) {
        let choice = choice ?? (popup.selectedItem?.representedObject as? Choice) ?? activeChoice
        popup.removeAllItems()
        addItem(L10n.t("lut.panel.off", "关闭"), choice: .off)
        if !assets.isEmpty {
            addHeading(L10n.t("lut.panel.imported", "已导入的 LUT"))
            let counts = Dictionary(grouping: assets, by: \.name)
            for asset in assets.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                let suffix = (counts[asset.name]?.count ?? 0) > 1 ? " · \(asset.id.uuidString.prefix(8))" : ""
                addItem(asset.name + suffix, choice: .asset(asset.id))
            }
        }
        if !presets.isEmpty {
            addHeading(L10n.t("lut.panel.presets", "预设"))
            for preset in presets.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                addItem(preset.name, choice: .preset(preset.id))
            }
        }
        restoreMenuSelection(choice)
        manage.removeAllItems()
        manage.addItem(withTitle: L10n.t("lut.panel.manage", "管理 LUT"))
        for (items, action, title) in [(assets, #selector(removeAsset(_:)), L10n.t("lut.panel.remove", "移除已导入的 LUT")),
                                      (archived, #selector(restoreAsset(_:)), L10n.t("lut.panel.restore", "恢复 LUT"))] where !items.isEmpty {
            let group = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu()
            for asset in items.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                let item = menu.addItem(withTitle: "\(asset.name) · \(asset.id.uuidString.prefix(8))", action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = asset
            }
            group.submenu = menu
            manage.menu?.addItem(group)
        }
    }

    private func addItem(_ title: String, choice: Choice) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = choice
        popup.menu?.addItem(item)
    }

    private func addHeading(_ title: String) {
        popup.menu?.addItem(.separator())
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        popup.menu?.addItem(item)
    }

    private func restoreMenuSelection(_ choice: Choice) {
        let items = popup.itemArray
        let item = items.first { ($0.representedObject as? Choice) == choice }
            ?? items.first { ($0.representedObject as? Choice) == activeChoice }
        popup.select(item ?? items.first)
    }

    private func refreshControls() {
        let isSelecting = isResolvingSelection
        let hasConfirmedSelection = activeSelection != nil && !isSelecting && selectionFailure == nil
        let canEdit = hasConfirmedSelection && !isUpdatingLibrary
        popup.isEnabled = !isEditingPreset
        importButton.isEnabled = !isUpdatingLibrary
        manage.isEnabled = !isUpdatingLibrary && !isSelecting && (!assets.isEmpty || !archived.isEmpty)
        slider.isEnabled = hasConfirmedSelection
        applyPhoto.isEnabled = hasConfirmedSelection && canApplyToPhoto
        if !hasConfirmedSelection {
            applyPhoto.toolTip = exportBlockReason ?? L10n.t("lut.panel.choose", "请先选择或导入 LUT。")
        } else {
            applyPhoto.toolTip = canApplyToPhoto ? nil : L10n.t("lut.panel.needStill", "请先完成当前操作，再选择一张可编辑的静态照片。")
        }
        presetName.isEnabled = canEdit
        saveButton.isEnabled = canEdit
        if case .preset = activeChoice {
            renameButton.isEnabled = canEdit
            deleteButton.isEnabled = canEdit
        } else {
            renameButton.isEnabled = false
            deleteButton.isEnabled = false
        }
        percentage.stringValue = activeSelection == nil ? "" : slider.doubleValue.formatted(.percent.precision(.fractionLength(0)))

        if isUpdatingLibrary || isSelecting { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let message = errorMessage ?? selectionFailure
        status.textColor = message == nil ? .secondaryLabelColor : .systemRed
        status.stringValue = message ?? (isUpdatingLibrary || isSelecting
            ? L10n.t("lut.panel.working", "正在处理 LUT…") : "")
    }

    private func showError(_ message: String) {
        errorMessage = message
        refreshControls()
        if let window, window.isVisible {
            NSAccessibility.post(element: status, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func failSelection(_ message: String) {
        selectionFailure = message
        showError(message)
        onSelectionFailure?()
    }

    private static func notifyPeers(of store: EpiczLUTStore?, except sender: EpiczLUTPanel?) {
        for panel in panels.allObjects where panel !== sender && panel.store?.rootDirectory == store?.rootDirectory {
            panel.refreshLibrary()
        }
    }

    private func finishLibraryUpdate() {
        if needsRefresh { refreshLibrary() } else { refreshControls() }
    }

    private func refreshLibrary() {
        guard !isUpdatingLibrary else { needsRefresh = true; return }
        needsRefresh = false
        isUpdatingLibrary = true
        refreshControls()
        Task { [weak self, store] in
            let result = await Self.capture { try await StoreAccess.shared.readLibrary(store) }
            guard let self else { return }
            isUpdatingLibrary = false
            switch result {
            case .success(let library):
                errorMessage = nil
                assets = library.assets
                archived = library.archived
                let oldPresets = presets
                if let storedPresets = library.presets { presets = storedPresets }
                if let activeSelection {
                    if !assets.contains(where: { $0.id == activeSelection.asset.id }) && !archived.contains(activeSelection.asset) {
                        assets.append(activeSelection.asset)
                    }
                    if case .preset(let id) = activeChoice, presetName.currentEditor() == nil,
                       presetName.stringValue == oldPresets.first(where: { $0.id == id })?.name,
                       let renamed = presets.first(where: { $0.id == id }) { presetName.stringValue = renamed.name }
                    if case .preset(let id) = activeChoice, !presets.contains(where: { $0.id == id }) {
                        activeChoice = .asset(activeSelection.asset.id)
                        if selectionTask == nil { presetName.stringValue = "" }
                    }
                }
                rebuildMenu()
                if library.presets == nil {
                    showError(L10n.t("lut.panel.error.library", "无法读取 LUT 预设。请检查应用支持目录中的预设文件，然后重新打开此面板。"))
                }
            case .failure:
                showError(L10n.t("lut.panel.error.storage", "无法访问 LUT 存储。请检查应用支持目录的权限，然后重新打开此面板。"))
            }
            finishLibraryUpdate()
        }
    }

    @objc private func openImporter() {
        guard let window, !isUpdatingLibrary, window.attachedSheet == nil,
              let cubeType = UTType(filenameExtension: "cube") else { return }
        let panel = NSOpenPanel()
        panel.title = L10n.t("lut.panel.import", "导入 .cube…")
        panel.allowedContentTypes = [cubeType]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        let revision = selectionRevision
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            if response == .OK, self?.selectionRevision == revision, let url = panel?.url { self?.importCube(from: url) }
        }
    }

    func importCube(from url: URL) {
        guard !isUpdatingLibrary else { return }
        isUpdatingLibrary = true
        invalidateSelection()
        let revision = selectionRevision
        importingSelectionRevision = revision
        refreshControls()
        Task { [weak self, store] in
            let result = await Self.capture { try await StoreAccess.shared.importCube(from: url, store: store) }
            if case .success = result { Self.notifyPeers(of: store, except: self) }
            guard let self else { return }
            isUpdatingLibrary = false
            if importingSelectionRevision == revision { importingSelectionRevision = nil }
            switch result {
            case .success(let imported):
                archived.removeAll { $0.id == imported.asset.id }
                if !assets.contains(where: { $0.id == imported.asset.id }) { assets.append(imported.asset) }
                if selectionRevision == revision {
                    rebuildMenu(selecting: .asset(imported.asset.id))
                    apply(Selection(asset: imported.asset, lut: imported.lut, intensity: 1),
                          choice: .asset(imported.asset.id))
                } else {
                    rebuildMenu()
                }
            case .failure(let error):
                if selectionRevision == revision { failSelection(Self.importError(error, fileName: url.lastPathComponent)) }
            }
            finishLibraryUpdate()
        }
    }

    func clearSelection() { select(.off) }

    @objc private func selectChoice() {
        guard !isEditingPreset, let choice = popup.selectedItem?.representedObject as? Choice else { return }
        select(choice)
    }

    private func invalidateSelection() {
        selectionRevision = UUID()
        selectionTask?.cancel()
        selectionTask = nil
        loadingAssetID = nil
        errorMessage = nil
        selectionFailure = nil
    }

    private func select(_ choice: Choice) {
        invalidateSelection()
        let asset: EpiczLUTAsset?
        let intensity: Double
        switch choice {
        case .off:
            apply(nil, choice: .off)
            return
        case .asset(let id):
            asset = assets.first { $0.id == id }
            intensity = 1
        case .preset(let id):
            let preset = presets.first { $0.id == id }
            asset = preset?.lut
            intensity = preset?.intensity ?? 1
        }
        guard let asset else {
            failSelection(L10n.t("lut.panel.error.missingPreset", "此预设已不存在。请重新打开面板以更新列表。"))
            return
        }
        guard !Self.changingAssets.contains(asset.id) else { restoreMenuSelection(activeChoice); refreshControls(); return }
        if let selected = activeSelection, selected.asset.id == asset.id {
            apply(Selection(asset: asset, lut: selected.lut, intensity: intensity), choice: choice)
            return
        }
        let revision = selectionRevision
        loadingAssetID = asset.id
        selectionTask = Task { [weak self, store] in
            let result = await Self.capture { try await StoreAccess.shared.load(asset, store: store) }
            guard !Task.isCancelled, let self, selectionRevision == revision else { return }
            selectionTask = nil
            loadingAssetID = nil
            switch result {
            case .success(let lut):
                apply(Selection(asset: asset, lut: lut, intensity: intensity), choice: choice)
            case .failure:
                failSelection(L10n.f("lut.panel.error.load", "无法载入“%@”。请重新导入原始 .cube 文件，并重新保存相关预设。", asset.name))
            }
        }
        refreshControls()
    }

    private func apply(_ selection: Selection?, choice: Choice) {
        selectionFailure = nil
        activeSelection = selection
        activeChoice = choice
        restoreMenuSelection(choice)
        if case .preset(let id) = choice {
            presetName.stringValue = presets.first { $0.id == id }?.name ?? ""
        } else {
            presetName.stringValue = ""
        }
        slider.doubleValue = selection?.intensity ?? 1
        refreshControls()
        onChange?(selection)
    }

    @objc private func changeIntensity() {
        guard let activeSelection, exportBlockReason == nil else { return }
        let updated = Selection(asset: activeSelection.asset, lut: activeSelection.lut, intensity: slider.doubleValue)
        self.activeSelection = updated
        refreshControls()
        onChange?(updated)
    }

    private func editedName() -> String? {
        let name = presetName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            showError(L10n.t("lut.panel.error.name", "请输入预设名称。"))
            window?.makeFirstResponder(presetName)
            return nil
        }
        return name
    }

    @objc private func savePreset() {
        guard let selection = activeSelection, let name = editedName() else { return }
        editPreset(.save(name, selection.asset, selection.intensity))
    }

    @objc private func renamePreset() {
        guard case .preset(let id) = activeChoice, let name = editedName() else { return }
        editPreset(.rename(id, name))
    }

    private static func isInUse(_ id: UUID) -> Bool {
        if panels.allObjects.contains(where: { $0.activeSelection?.asset.id == id || $0.loadingAssetID == id }) { return true }
        func usesAsset(_ view: NSView) -> Bool {
            if let edit = view as? SystemPhotoLibraryEditView, edit.usesLUT(id) { return true }
            if let export = view as? ExportOptionsView, export.selectedLUT?.assetID == id { return true }
            return view.subviews.contains(where: usesAsset)
        }
        return NSApp.windows.contains { $0.contentView.map(usesAsset) == true }
    }

    @objc private func removeAsset(_ sender: NSMenuItem) {
        guard let asset = sender.representedObject as? EpiczLUTAsset, assets.contains(asset),
              let window, window.isVisible, window.attachedSheet == nil, manage.isEnabled else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("lut.panel.removeConfirm", "从列表移除“%@”？", asset.name)
        alert.informativeText = L10n.t("lut.panel.removeInfo", "原始文件和图库编辑会保留。可在“管理 LUT”中恢复此滤镜。")
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L10n.t("lut.panel.remove", "移除已导入的 LUT")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .alertSecondButtonReturn, window?.isVisible == true else { return }
            self?.setArchived(true, asset: asset)
        }
    }

    @objc private func restoreAsset(_ sender: NSMenuItem) {
        guard let asset = sender.representedObject as? EpiczLUTAsset else { return }
        setArchived(false, asset: asset)
    }

    func setArchived(_ remove: Bool, asset: EpiczLUTAsset) {
        guard !isUpdatingLibrary, (remove ? assets : archived).contains(asset),
              Self.changingAssets.insert(asset.id).inserted else { return }
        isUpdatingLibrary = true
        errorMessage = nil
        refreshControls()
        let inUse = remove && Self.isInUse(asset.id)
        Task { [weak self, store] in
            let result = await Self.capture {
                try await StoreAccess.shared.setArchived(remove, asset: asset, inUse: inUse, store: store)
            }
            Self.changingAssets.remove(asset.id)
            if case .success = result { Self.notifyPeers(of: store, except: self) }
            guard let self else { return }
            isUpdatingLibrary = false
            switch result {
            case .success: refreshLibrary()
            case .failure(PanelError.referenced(let names)):
                let alert = NSAlert()
                alert.messageText = L10n.f("lut.panel.inUse", "“%@”仍在使用中", asset.name)
                var lines = names
                if inUse { lines.insert(L10n.t("lut.panel.release", "在各窗口关闭滤镜，完成编辑或导出。"), at: 0) }
                if !names.isEmpty { lines.insert(L10n.t("lut.panel.unlink", "请先更改或删除以下预设。"), at: inUse ? 1 : 0) }
                alert.informativeText = lines.joined(separator: "\n")
                if let window, window.isVisible, window.attachedSheet == nil { alert.beginSheetModal(for: window, completionHandler: nil) }
                else { showError(alert.messageText) }
                finishLibraryUpdate()
            case .failure:
                showError(L10n.t("lut.panel.archiveError", "无法核实滤镜或预设。请检查存储权限及受管文件后重试。"))
                finishLibraryUpdate()
            }
        }
    }

    @objc private func deletePreset() {
        guard let window, window.attachedSheet == nil, deleteButton.isEnabled,
              case .preset(let id) = activeChoice, let preset = presets.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("lut.panel.confirmDelete", "删除预设“%@”？", preset.name)
        let cancel = alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        cancel.keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: deleteButton.title).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self, self.activeChoice == .preset(id) else { return }
            self.editPreset(.delete(id))
        }
    }

    private func editPreset(_ edit: PresetEdit) {
        guard !isUpdatingLibrary, selectionTask == nil, let asset = activeSelection?.asset else { return }
        isUpdatingLibrary = true
        isEditingPreset = true
        errorMessage = nil
        refreshControls()
        let revision = selectionRevision
        Task { [weak self, store] in
            let result = await Self.capture { try await StoreAccess.shared.editPreset(edit, store: store) }
            if case .success = result { Self.notifyPeers(of: store, except: self) }
            guard let self else { return }
            isUpdatingLibrary = false
            isEditingPreset = false
            guard selectionRevision == revision else {
                if case .success(let update) = result { presets = update.presets; rebuildMenu() }
                finishLibraryUpdate()
                return
            }
            switch result {
            case .success(let update):
                presets = update.presets
                if activeSelection != nil {
                    activeChoice = update.selected.map { .preset($0.id) } ?? .asset(asset.id)
                    presetName.stringValue = update.selected?.name ?? ""
                }
                rebuildMenu(selecting: activeChoice)
            case .failure(PanelError.duplicateName):
                showError(L10n.t("lut.panel.error.duplicate", "该名称已存在。请输入其他名称。"))
                window?.makeFirstResponder(presetName)
            case .failure(PanelError.missingPreset):
                showError(L10n.t("lut.panel.error.missingPreset", "此预设已不存在。请重新打开面板以更新列表。"))
            case .failure:
                showError(L10n.t("lut.panel.error.write", "无法更新 LUT 预设。请检查应用支持目录的权限和可用空间，然后重试。"))
            }
            finishLibraryUpdate()
        }
    }

    private static func importError(_ error: Error, fileName: String) -> String {
        switch error {
        case EpiczLUTError.unsupportedDimension:
            return L10n.f("lut.panel.error.dimension", "“%@”的 LUT 尺寸不受支持。请使用 17、33、64 或 65 点的 3D LUT。", fileName)
        case EpiczLUTError.fileTooLarge:
            return L10n.f("lut.panel.error.size", "“%@”超过大小限制。请导出较小的 .cube 文件后重试。", fileName)
        case EpiczLUTError.invalidLine(let line, _):
            return L10n.f("lut.panel.error.line", "“%1$@”的第 %2$ld 行无效。请修正该行或重新导出 3D LUT。", fileName, line)
        case EpiczLUTError.invalidEncoding, EpiczLUTError.missingDimension, EpiczLUTError.invalidDomain,
             EpiczLUTError.sampleCount:
            return L10n.f("lut.panel.error.format", "无法解析“%@”。请重新导出有效的 UTF-8 3D .cube 文件。", fileName)
        default:
            return L10n.f("lut.panel.error.import", "无法导入“%@”。请选择可读的本地 .cube 文件，并检查可用空间后重试。", fileName)
        }
    }

    private static func capture<Value>(_ work: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private actor Renderer {
        static let shared = Renderer()

        func render(_ image: CGImage, with selection: Selection) throws -> CGImage {
            try Task.checkCancellation()
            let output = try selection.lut.render(image, intensity: selection.intensity)
            try Task.checkCancellation()
            return output
        }
    }

    private actor StoreAccess {
        static let shared = StoreAccess()

        func readLibrary(_ injected: EpiczLUTStore?) throws -> Library {
            let store = try resolvedStore(injected)
            let presets = try? store.loadPresets()
            let preferences = try importedNames(in: store)
            let archived = try store.archivedAssets()
            let hidden = Set(archived.map(\.id))
            var assets = preferences.compactMap { id, name in
                UUID(uuidString: id).map { EpiczLUTAsset(id: $0, name: name) }
            }
            var knownIDs = Set(assets.map(\.id))
            for preset in presets ?? [] where knownIDs.insert(preset.lut.id).inserted {
                assets.append(preset.lut)
            }
            return Library(assets: assets.filter { !hidden.contains($0.id) }, archived: archived, presets: presets)
        }

        func importCube(from url: URL, store injected: EpiczLUTStore?) throws -> (asset: EpiczLUTAsset, lut: EpiczLUT) {
            let store = try resolvedStore(injected)
            let library = try readLibrary(store)
            guard library.presets != nil else { throw EpiczLUTError.invalidPresetStore }
            let imported = try store.importCube(from: url, reusing: library.assets + library.archived)
            if library.archived.contains(imported.asset) { try store.setArchived(false, asset: imported.asset) }
            try remember(imported.asset, in: store)
            return imported
        }

        func setArchived(_ remove: Bool, asset: EpiczLUTAsset, inUse: Bool, store injected: EpiczLUTStore?) throws {
            let store = try resolvedStore(injected)
            let library = try readLibrary(store)
            guard let presets = library.presets, (remove ? library.assets : library.archived).contains(asset) else {
                throw EpiczLUTError.invalidPresetStore
            }
            guard remove else { return try store.setArchived(false, asset: asset) }
            let exports = EpiczExportPresetStore(directory: store.rootDirectory.deletingLastPathComponent(), lutStore: store)
            try exports.archiveLUT(asset) { references in
                let names = presets.filter { $0.lut.id == asset.id }.map { "LUT · " + $0.name }
                    + references.map { L10n.t("exp.preset.menu", "导出预设") + " · " + $0 }
                guard names.isEmpty && !inUse else { throw PanelError.referenced(names) }
            }
        }

        func load(_ asset: EpiczLUTAsset, store injected: EpiczLUTStore?) throws -> EpiczLUT {
            try Task.checkCancellation()
            return try resolvedStore(injected).load(asset)
        }

        func editPreset(_ edit: PresetEdit, store injected: EpiczLUTStore?) throws
            -> (presets: [EpiczLUTPreset], selected: EpiczLUTPreset?) {
            let store = try resolvedStore(injected)
            let presets = try store.loadPresets()
            switch edit {
            case .save(let name, let asset, let intensity):
                guard !presets.contains(where: { $0.name == name }) else { throw PanelError.duplicateName }
                let saved = try store.savePreset(named: name, lut: asset, intensity: intensity)
                return (presets + [saved], saved)
            case .rename(let id, let name):
                guard let original = presets.first(where: { $0.id == id }) else { throw PanelError.missingPreset }
                if original.name == name { return (presets, original) }
                guard !presets.contains(where: { $0.name == name }) else { throw PanelError.duplicateName }
                let renamed = try store.renamePreset(id: original.id, to: name)
                return (presets.map { $0.id == original.id ? renamed : $0 }, renamed)
            case .delete(let id):
                guard let removed = presets.first(where: { $0.id == id }) else { throw PanelError.missingPreset }
                try remember(removed.lut, in: store)
                try store.removePreset(id: id)
                return (presets.filter { $0.id != id }, nil)
            }
        }

        private func resolvedStore(_ injected: EpiczLUTStore?) throws -> EpiczLUTStore {
            try injected ?? EpiczLUTStore.applicationSupport()
        }

        private func preferencesKey(for store: EpiczLUTStore) -> String {
            "epicz.lutPanel.importedAssets.\(store.rootDirectory.standardizedFileURL.path)"
        }

        private func importedNames(in store: EpiczLUTStore) throws -> [String: String] {
            guard let value = UserDefaults.standard.object(forKey: preferencesKey(for: store)) else { return [:] }
            guard let names = value as? [String: String], names.allSatisfy({ UUID(uuidString: $0.key) != nil && !$0.value.isEmpty })
            else { throw EpiczLUTError.invalidPresetStore }
            return names
        }

        private func remember(_ asset: EpiczLUTAsset, in store: EpiczLUTStore) throws {
            let updated = try importedNames(in: store).merging([asset.id.uuidString: asset.name]) { existing, _ in existing }
            UserDefaults.standard.set(updated, forKey: preferencesKey(for: store))
        }
    }
}
