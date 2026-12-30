#if !FLIPIC_PRO
import AppKit
import EpiczWorkflowCore
import Photos

extension AppDelegate {
    @MainActor @objc func showProjectDesk(_ sender: Any?) {
        ProjectDesk.shared.present()
    }
}

@MainActor
final class ProjectDesk: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let shared = ProjectDesk()
    private let table = NSTableView()
    private let browser = DeskBrowser()
    private let summary = NSTextField(labelWithString: "")
    private let progress = CleanupProgressRail()
    private var catalog: ProjectCatalog?
    private var rows: [DeskProject] = []
    private var current: DeskProject?
    private var scan: Task<Void, Never>?
    private var workflowTask: Task<Void, Never>?
    private var selections: [UUID: DeskSelection] = [:]
    private var actions: [NSButton] = []
    private var relocateButton: NSButton?
    private var pendingWorkflowIDToRun: UUID?

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.t("wb.title", "工作台")
        Theme.styleWindow(window)
        window.minSize = NSSize(width: 880, height: 510)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        let content = window.contentView!
        let sidebar = ThemeCardView(background: Theme.sidebarSurface, border: nil, cornerRadius: 0)
        let sidebarHeader = NSView()
        let sidebarHeaderLine = ThemeHairline()
        let divider = ThemeHairline(horizontal: false)
        let footerLine = ThemeHairline()
        let heading = NSTextField(labelWithString: L10n.t("wb.projects", "项目"))
        heading.font = .systemFont(ofSize: 11.5, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        let add = button("plus", L10n.t("wb.addFolder", "添加文件夹…"), #selector(addFolders))
        let addAlbum = button("photo.on.rectangle.angled", L10n.t("wb.addAlbum", "添加系统图库相簿…"), #selector(addPhotosAlbum))
        let editTitle = [L10n.t("wb.moveToGroup", "移至分组"), L10n.t("wb.color", "颜色"), L10n.t("wb.status", "状态")].joined(separator: " · ")
        let editBtn = button("pencil", editTitle, #selector(editProject))
        let relocBtn = button("folder", L10n.t("wb.relocate", "定位文件夹…"), #selector(relocate))
        let removeBtn = button("minus", L10n.t("wb.remove", "从工作台移除"), #selector(removeProject))
        relocateButton = relocBtn
        actions = [editBtn, relocBtn, removeBtn]
        heading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heading.lineBreakMode = .byTruncatingTail
        let help = button("questionmark.circle", ContextHelp.title, #selector(AppDelegate.showContextHelp(_:)))
        help.target = NSApp.delegate
        help.toolTip = ContextHelp.desk.tooltip
        let toolsDivider = ThemeHairline(horizontal: false)
        toolsDivider.heightAnchor.constraint(equalToConstant: 12).isActive = true
        let tools = NSStackView(views: [add, addAlbum] + actions + [toolsDivider, help])
        tools.alignment = .centerY
        tools.spacing = 2
        let column = NSTableColumn(identifier: .init("project"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.rowHeight = 50
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(editProject)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = table
        progress.isIndeterminate = false
        progress.maxValue = 1
        summary.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byTruncatingTail
        let retry = button("arrow.clockwise", L10n.t("guide.refresh", "刷新进度"), #selector(refresh))
        for view in [sidebar, divider, browser] as [NSView] { content.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false }
        for view in [tools, sidebarHeaderLine] as [NSView] { sidebarHeader.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false }
        for view in [sidebarHeader, heading, scroll, footerLine, progress, summary, retry] as [NSView] { sidebar.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor), sidebar.widthAnchor.constraint(equalToConstant: 248),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor), sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: content.topAnchor), divider.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebarHeader.topAnchor.constraint(equalTo: sidebar.topAnchor),
            sidebarHeader.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            sidebarHeader.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            sidebarHeader.heightAnchor.constraint(equalToConstant: DeskBrowser.headerHeight),
            tools.leadingAnchor.constraint(greaterThanOrEqualTo: sidebarHeader.leadingAnchor, constant: 74),
            tools.trailingAnchor.constraint(equalTo: sidebarHeader.trailingAnchor, constant: -8),
            tools.centerYAnchor.constraint(equalTo: sidebarHeader.centerYAnchor),
            sidebarHeaderLine.leadingAnchor.constraint(equalTo: sidebarHeader.leadingAnchor),
            sidebarHeaderLine.trailingAnchor.constraint(equalTo: sidebarHeader.trailingAnchor),
            sidebarHeaderLine.bottomAnchor.constraint(equalTo: sidebarHeader.bottomAnchor),
            heading.topAnchor.constraint(equalTo: sidebarHeader.bottomAnchor, constant: 10),
            heading.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            heading.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -16),
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6), scroll.bottomAnchor.constraint(equalTo: footerLine.topAnchor, constant: -4),
            footerLine.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), footerLine.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            footerLine.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -DeskBrowser.footerHeight),
            progress.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor), progress.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            progress.topAnchor.constraint(equalTo: footerLine.topAnchor), progress.heightAnchor.constraint(equalToConstant: 2),
            summary.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18), summary.trailingAnchor.constraint(equalTo: retry.leadingAnchor, constant: -6),
            summary.centerYAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -DeskBrowser.footerHeight / 2),
            retry.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10), retry.centerYAnchor.constraint(equalTo: summary.centerYAnchor),
            browser.topAnchor.constraint(equalTo: content.topAnchor), browser.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            browser.leadingAnchor.constraint(equalTo: divider.trailingAnchor), browser.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])

        browser.onPhotosChanged = { [weak self] photos in
            self?.updateProgressSummary(for: photos)
        }
        browser.onOpenWorkflowMenu = { [weak self] anchor in
            self?.showWorkflowMenu(from: anchor)
        }
        browser.onRunWorkflow = { [weak self] in
            self?.runBoundWorkflow()
        }
    }

    required init?(coder: NSCoder) { nil }

    private func button(_ icon: String, _ title: String, _ action: Selector) -> NSButton {
        let button = ToolbarButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .secondaryLabelColor
        button.layer?.cornerRadius = 6
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))
        button.target = self
        button.action = action
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.stripInternalSizeConstraints()
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    func present() {
        let visible = window?.isVisible == true
        showWindow(nil)
        if !visible { refresh() }
    }

    func presentAndRunWorkflow(id: UUID) {
        present()
        if !browser.photos.isEmpty, current != nil {
            runWorkflow(id: id)
        } else {
            pendingWorkflowIDToRun = id
        }
    }

    func addImportedFolder(_ folder: URL) {
        present()
        guard let normalized = try? DeskProject.reference(folder) else { return }
        if catalog == nil { refresh() }
        var projects = rows
        if let existing = projects.first(where: { !$0.isPhotosAlbum && $0.folder == normalized }) {
            reload(preferred: existing.id)
            return
        }
        guard let project = try? DeskProject(folder: normalized, group: L10n.t("wb.importedGroup", "导入")) else { return }
        projects.append(project)
        save(projects, preferred: project.id)
    }

    func windowWillClose(_ notification: Notification) {
        scan?.cancel()
        workflowTask?.cancel()
        pendingWorkflowIDToRun = nil
        rememberSelection()
        browser.display([], selection: .init(), message: "")
    }

    @objc private func refresh() {
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let file = root.appendingPathComponent(AppInfo.dataFolderName).appendingPathComponent("projects.json")
            catalog = try ProjectCatalog(file: file)
            reload(preferred: current?.id)
        } catch {
            catalog = nil
            reload(preferred: nil)
            NSAlert(error: error).runModal()
        }
    }

    private func save(_ projects: [DeskProject], preferred: UUID?) {
        do {
            guard catalog != nil else { throw CocoaError(.fileReadUnknown) }
            try catalog?.save(projects)
            reload(preferred: preferred)
        } catch { NSAlert(error: error).runModal() }
    }

    #if DEBUG
    func loadFixture(_ fixture: ProjectCatalog) async {
        catalog = fixture
        reload(preferred: nil)
        await scan?.value
    }
    #endif

    private func reload(preferred: UUID?) {
        table.delegate = nil
        rows = (catalog?.projects ?? []).sorted { a, b in
            let order = a.group.localizedStandardCompare(b.group)
            return order == .orderedSame ? a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending : order == .orderedAscending
        }
        table.reloadData()
        if !rows.isEmpty {
            let index = rows.firstIndex { $0.id == preferred } ?? 0
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        table.delegate = self
        selectProject()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeNeutralRowView(horizontalInset: 8, cornerRadius: 8)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let project = rows[row]
        let colors: [DeskProject.Color: NSColor] = [.red: .systemRed, .orange: .systemOrange, .yellow: .systemYellow,
            .green: .systemGreen, .blue: .systemBlue, .purple: .systemPurple, .gray: .systemGray]
        let cell = NSTableCellView()
        let symbol = project.isPhotosAlbum ? "photo.on.rectangle.angled" : "folder.fill"
        let iconImage = NSImage(systemSymbolName: symbol, accessibilityDescription: colorName(project.color))?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        let icon = NSImageView()
        icon.image = iconImage
        icon.contentTintColor = colors[project.color] ?? .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: project.displayName)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = .labelColor
        let group = project.group.isEmpty ? L10n.t("wb.ungrouped", "未分组") : project.group
        var detailParts = [group, statusName(project.status)]
        if let delivery = project.lastDeliverySummary, !delivery.isEmpty {
            detailParts.append(delivery)
        }
        let detail = NSTextField(labelWithString: detailParts.joined(separator: " · "))
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 11)
        for field in [title, detail] {
            field.lineBreakMode = .byTruncatingMiddle
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(icon)
        cell.addSubview(labels)
        cell.imageView = icon
        cell.textField = title
        cell.toolTip = project.displayPath
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            labels.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -16),
            labels.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { selectProject() }

    private func rememberSelection() {
        if let current, browser.selection.focus != nil { selections[current.id] = browser.selection }
    }

    private func updateProgressSummary(for photos: [DeskPhoto]) {
        let reviewed = photos.filter { $0.marked || $0.favorite || $0.stars > 0 }.count
        progress.doubleValue = Double(reviewed) / Double(max(1, photos.count))
        summary.stringValue = "✓ / ★   \(reviewed) / \(photos.count)   ·   \(Int(100 * progress.doubleValue))%"
    }

    private func refreshWorkflowButtonTitle() {
        guard let current else {
            browser.setWorkflowTitle(nil)
            return
        }
        let presets = (try? DeskWorkflowStore.shared.list()) ?? WorkflowPresetStore.builtInDefaults
        let bound = current.workflowPresetID.flatMap { id in presets.first(where: { $0.id == id }) } ?? presets.first
        browser.setWorkflowTitle(bound?.name)
    }

    private func selectProject() {
        scan?.cancel()
        rememberSelection()
        current = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
        actions.forEach { $0.isEnabled = current != nil }
        relocateButton?.isEnabled = current != nil && current?.isPhotosAlbum == false
        refreshWorkflowButtonTitle()
        summary.stringValue = ""
        progress.doubleValue = 0
        guard let current else {
            browser.display([], selection: .init(), message: rows.isEmpty ? L10n.t("wb.addMessage", "选择一个或多个文件夹，每个文件夹对应一个项目。") : L10n.t("wb.noSelection", "请选择项目"))
            return
        }
        browser.display([], selection: .init(), message: L10n.t("wb.loading", "载入中…"))
        scan = Task {
            let worker = Task.detached(priority: .utility) { try current.scan() }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            switch result {
            case .failure(let error):
                summary.stringValue = current.isPhotosAlbum
                    ? L10n.t("wb.albumUnavailable", "无法访问相簿")
                    : L10n.t("wb.card.missing", "找不到文件夹")
                let hint = current.isPhotosAlbum
                    ? L10n.t("wb.albumPermissionHint", "请确认已在「系统设置 → 隐私与安全性 → 照片」中授予完整访问权限。")
                    : L10n.t("wb.relocate", "定位文件夹…")
                browser.display([], selection: .init(), message: current.displayPath + "\n" + error.localizedDescription + "\n" + hint)
            case .success(let photos):
                updateProgressSummary(for: photos)
                browser.display(photos, selection: selections[current.id] ?? .init(), message: L10n.t("wb.emptyFolder", "文件夹中没有照片"))
                if let pendingID = pendingWorkflowIDToRun {
                    pendingWorkflowIDToRun = nil
                    runWorkflow(id: pendingID)
                }
            }
        }
    }

    // MARK: - Project Sources (Folders & Photos Library Albums)

    private func choose(multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = multiple
        panel.prompt = multiple ? L10n.t("wb.addPrompt", "添加到工作台") : L10n.t("wb.relocatePrompt", "使用此文件夹")
        if multiple { panel.message = L10n.t("wb.addMessage", "选择一个或多个文件夹，每个文件夹对应一个项目。") }
        guard panel.runModal() == .OK else { return [] }
        do { return try panel.urls.map(DeskProject.reference) }
        catch { NSAlert(error: error).runModal(); return [] }
    }

    @objc private func addFolders() {
        guard catalog != nil else { refresh(); return }
        let folders = choose(multiple: true)
        guard let first = folders.first else { return }
        var projects = rows
        do {
            for folder in folders where !projects.contains(where: { !$0.isPhotosAlbum && $0.folder == folder }) {
                projects.append(try DeskProject(folder: folder))
            }
        } catch { NSApp.presentError(error); return }
        save(projects, preferred: projects.first { !$0.isPhotosAlbum && $0.folder == first }?.id)
    }

    @objc private func addPhotosAlbum() {
        guard catalog != nil else { refresh(); return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] newStatus in
                DispatchQueue.main.async {
                    if newStatus == .authorized || newStatus == .limited {
                        self?.presentAlbumPicker()
                    }
                }
            }
            return
        }
        guard status == .authorized || status == .limited else {
            let alert = NSAlert()
            alert.messageText = L10n.t("wb.albumUnavailable", "无法访问相簿")
            alert.informativeText = L10n.t("wb.albumPermissionHint", "请确认已在「系统设置 → 隐私与安全性 → 照片」中授予完整访问权限。")
            alert.runModal()
            return
        }
        presentAlbumPicker()
    }

    private func presentAlbumPicker() {
        let choices = DeskPhoto.photosAlbumChoices()
        guard !choices.isEmpty else {
            let alert = NSAlert()
            alert.messageText = L10n.t("wb.noAlbums", "没有可添加的系统图库相簿")
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.t("wb.addAlbum", "添加系统图库相簿…")
        let popup = NSPopUpButton()
        popup.widthAnchor.constraint(equalToConstant: 260).isActive = true
        for choice in choices {
            popup.addItem(withTitle: "\(choice.title) (\(choice.count))")
        }
        alert.accessoryView = popup
        alert.addButton(withTitle: L10n.t("wb.addPrompt", "添加到工作台"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let idx = popup.indexOfSelectedItem
        guard choices.indices.contains(idx) else { return }
        let picked = choices[idx]
        var projects = rows
        if let existing = projects.first(where: { $0.isPhotosAlbum && $0.albumIdentifier == picked.id }) {
            reload(preferred: existing.id)
            return
        }
        let project = DeskProject(photosAlbumIdentifier: picked.id, title: picked.title, group: L10n.t("wb.photosSource", "系统照片图库"))
        projects.append(project)
        save(projects, preferred: project.id)
    }

    @objc private func removeProject() {
        guard let current else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("wb.removeTitle", "从工作台移除“%@”？", current.displayName)
        alert.informativeText = L10n.t("wb.removeInfo", "只移除引用，不删除照片。")
        alert.addButton(withTitle: L10n.t("wb.removeButton", "移除"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        if alert.runModal() == .alertFirstButtonReturn { save(rows.filter { $0.id != current.id }, preferred: nil) }
    }

    @objc private func relocate() {
        guard var project = current, !project.isPhotosAlbum, let folder = choose(multiple: false).first else { return }
        guard !rows.contains(where: { !$0.isPhotosAlbum && $0.folder == folder && $0.id != project.id }) else {
            NSAlert(error: CocoaError(.fileWriteFileExists)).runModal(); return
        }
        do { try project.relocate(to: folder) } catch { NSApp.presentError(error); return }
        replace(project)
    }

    private func replace(_ project: DeskProject) {
        save(rows.map { $0.id == project.id ? project : $0 }, preferred: project.id)
    }

    // MARK: - Desk Workflow Presets

    private func showWorkflowMenu(from anchor: NSView) {
        let menu = NSMenu()
        let presets = (try? DeskWorkflowStore.shared.list()) ?? WorkflowPresetStore.builtInDefaults
        let activeID = current?.workflowPresetID ?? presets.first?.id

        for preset in presets {
            let item = NSMenuItem(title: preset.name, action: #selector(selectWorkflowPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.id
            item.state = preset.id == activeID ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let runItem = NSMenuItem(title: L10n.t("wf.runNow", "立即运行当前工作流"), action: #selector(runBoundWorkflowAction(_:)), keyEquivalent: "")
        runItem.target = self
        menu.addItem(runItem)

        menu.addItem(.separator())
        let newItem = NSMenuItem(title: L10n.t("wf.menuNew", "新建工作流预设…"), action: #selector(createWorkflowPreset(_:)), keyEquivalent: "")
        newItem.target = self
        menu.addItem(newItem)

        if let activeID, presets.contains(where: { $0.id == activeID }) {
            let editItem = NSMenuItem(title: L10n.t("wf.menuEdit", "编辑当前工作流预设…"), action: #selector(editBoundWorkflowPreset(_:)), keyEquivalent: "")
            editItem.target = self
            editItem.representedObject = activeID
            menu.addItem(editItem)

            let delItem = NSMenuItem(title: L10n.t("wf.menuDelete", "删除当前工作流预设"), action: #selector(deleteBoundWorkflowPreset(_:)), keyEquivalent: "")
            delItem.target = self
            delItem.representedObject = activeID
            menu.addItem(delItem)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }

    @objc private func selectWorkflowPreset(_ sender: NSMenuItem) {
        guard var project = current, let id = sender.representedObject as? UUID else { return }
        project.workflowPresetID = id
        replace(project)
    }

    @objc private func runBoundWorkflowAction(_ sender: Any?) {
        runBoundWorkflow()
    }

    @objc private func createWorkflowPreset(_ sender: Any?) {
        guard let created = DeskWorkflowEditor.presentNewOrEdit() else { return }
        do {
            try DeskWorkflowStore.shared.save(created)
            if var project = current {
                project.workflowPresetID = created.id
                replace(project)
            } else {
                refreshWorkflowButtonTitle()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func editBoundWorkflowPreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let existing = try? DeskWorkflowStore.shared.preset(id: id),
              let updated = DeskWorkflowEditor.presentNewOrEdit(existing: existing) else { return }
        do {
            try DeskWorkflowStore.shared.save(updated)
            refreshWorkflowButtonTitle()
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func deleteBoundWorkflowPreset(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        do {
            try DeskWorkflowStore.shared.delete(id: id)
            if var project = current, project.workflowPresetID == id {
                project.workflowPresetID = nil
                replace(project)
            } else {
                refreshWorkflowButtonTitle()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func runBoundWorkflow() {
        let presets = (try? DeskWorkflowStore.shared.list()) ?? WorkflowPresetStore.builtInDefaults
        let id = current?.workflowPresetID ?? presets.first?.id
        guard let id else { return }
        runWorkflow(id: id)
    }

    private func runWorkflow(id: UUID) {
        guard let project = current else { return }
        let presets = (try? DeskWorkflowStore.shared.list()) ?? WorkflowPresetStore.builtInDefaults
        guard let preset = presets.first(where: { $0.id == id }) else { return }
        let photos = browser.photos
        let selectedURLs = browser.selection.selected

        workflowTask?.cancel()
        summary.stringValue = L10n.f("wf.running", "正在运行：%@", preset.name)
        progress.doubleValue = 0

        let cancelledFlag = AtomicFlag()
        let projectID = project.id
        let reportProgress: @Sendable (DeskWorkflowRunProgress) -> Void = { [weak self] prog in
            Task { @MainActor [weak self] in
                guard let self, self.current?.id == projectID else { return }
                self.progress.doubleValue = Double(prog.completed) / Double(max(1, prog.total))
                self.summary.stringValue = L10n.f("wf.progress", "交付 %1$d / %2$d · %3$@", prog.completed, prog.total, prog.currentName)
            }
        }
        workflowTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                DeskWorkflowRunner.run(
                    preset: preset,
                    project: project,
                    photos: photos,
                    selectedURLs: selectedURLs,
                    isCancelled: { cancelledFlag.isSet || Task.isCancelled },
                    onProgress: reportProgress
                )
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: {
                cancelledFlag.set()
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.finishWorkflowRun(result: result, preset: preset, project: project)
        }
    }

    private func finishWorkflowRun(result: DeskWorkflowRunResult, preset: WorkflowPreset, project: DeskProject) {
        if current?.id == project.id {
            updateProgressSummary(for: browser.photos)
        }
        guard result.matchedCount > 0 else {
            let alert = NSAlert()
            alert.messageText = L10n.t("wf.noMatchesTitle", "没有符合工作流条件的照片")
            alert.informativeText = L10n.f("wf.noMatchesInfo", "请先在工作台中标记、收藏或评星照片后再运行“%@”。", preset.name)
            alert.runModal()
            return
        }

        if !result.cancelled && result.exportedCount > 0 {
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            let time = fmt.string(from: Date())
            if var updated = rows.first(where: { $0.id == project.id }) {
                updated.lastDeliverySummary = L10n.f("wf.lastDelivery", "交付 %1$d 张 · %2$@", result.exportedCount, time)
                if preset.markDelivered { updated.status = .delivered }
                updated.workflowPresetID = preset.id
                let keepSelection = current?.id ?? project.id
                save(rows.map { $0.id == updated.id ? updated : $0 }, preferred: keepSelection)
            }
        }

        let alert = NSAlert()
        alert.messageText = L10n.f("wf.doneTitle", "工作流“%@”已完成", preset.name)
        alert.informativeText = L10n.f(
            "wf.doneInfo",
            "输出 %1$d 张，XMP 同步 %2$d 张，失败 %3$d 张。\n目标位置：%4$@",
            result.exportedCount, result.xmpSyncedCount, result.failedCount, result.outputFolder.path
        )
        alert.addButton(withTitle: L10n.t("menu.reveal", "在 Finder 中显示"))
        alert.addButton(withTitle: L10n.t("alert.ok", "好"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([result.outputFolder])
        }
    }

    private func statusName(_ value: DeskProject.Status) -> String {
        switch value {
        case .todo: return L10n.t("wb.status.todo", "待选片")
        case .culling: return L10n.t("wb.status.culling", "选片中")
        case .delivered: return L10n.t("wb.status.delivered", "已交付")
        }
    }

    private func colorName(_ value: DeskProject.Color) -> String {
        switch value {
        case .none: return L10n.t("wb.color.none", "无")
        case .red: return L10n.t("wb.color.red", "红色")
        case .orange: return L10n.t("wb.color.orange", "橙色")
        case .yellow: return L10n.t("wb.color.yellow", "黄色")
        case .green: return L10n.t("wb.color.green", "绿色")
        case .blue: return L10n.t("wb.color.blue", "蓝色")
        case .purple: return L10n.t("wb.color.purple", "紫色")
        case .gray: return L10n.t("wb.color.gray", "灰色")
        }
    }

    @objc private func editProject() {
        guard var project = current else { return }
        let alert = NSAlert()
        alert.messageText = project.displayName
        alert.informativeText = project.displayPath
        let group = NSComboBox()
        group.addItems(withObjectValues: Set(rows.map(\.group)).subtracting([""]).sorted())
        group.stringValue = project.group
        group.placeholderString = L10n.t("wb.ungrouped", "未分组")
        let status = NSPopUpButton()
        status.addItems(withTitles: DeskProject.Status.allCases.map(statusName))
        status.selectItem(withTitle: statusName(project.status))
        let color = NSPopUpButton()
        color.addItems(withTitles: DeskProject.Color.allCases.map(colorName))
        color.selectItem(withTitle: colorName(project.color))
        let grid = NSGridView(views: [[NSTextField(labelWithString: L10n.t("wb.moveToGroup", "移至分组")), group],
                                     [NSTextField(labelWithString: L10n.t("wb.color", "颜色")), color],
                                     [NSTextField(labelWithString: L10n.t("wb.status", "状态")), status]])
        grid.column(at: 1).width = 190
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: L10n.t("rot.bar.done", "完成"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        project.group = group.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        project.color = DeskProject.Color.allCases[color.indexOfSelectedItem]
        project.status = DeskProject.Status.allCases[status.indexOfSelectedItem]
        replace(project)
    }
}
#endif
