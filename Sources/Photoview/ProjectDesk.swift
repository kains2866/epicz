#if !FLIPIC_PRO
import AppKit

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
    private var selections: [UUID: DeskSelection] = [:]
    private var actions: [NSButton] = []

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
        let editTitle = [L10n.t("wb.moveToGroup", "移至分组"), L10n.t("wb.color", "颜色"), L10n.t("wb.status", "状态")].joined(separator: " · ")
        actions = [button("pencil", editTitle, #selector(editProject)),
                   button("folder", L10n.t("wb.relocate", "定位文件夹…"), #selector(relocate)),
                   button("minus", L10n.t("wb.remove", "从工作台移除"), #selector(removeProject))]
        heading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        heading.lineBreakMode = .byTruncatingTail
        let help = button("questionmark.circle", ContextHelp.title, #selector(AppDelegate.showContextHelp(_:)))
        help.target = NSApp.delegate
        help.toolTip = ContextHelp.desk.tooltip
        let toolsDivider = ThemeHairline(horizontal: false)
        toolsDivider.heightAnchor.constraint(equalToConstant: 12).isActive = true
        let tools = NSStackView(views: [add] + actions + [toolsDivider, help])
        tools.alignment = .centerY
        tools.spacing = 3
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
            tools.leadingAnchor.constraint(greaterThanOrEqualTo: sidebarHeader.leadingAnchor, constant: 78),
            tools.trailingAnchor.constraint(equalTo: sidebarHeader.trailingAnchor, constant: -10),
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

    func windowWillClose(_ notification: Notification) {
        scan?.cancel()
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
            return order == .orderedSame ? a.folder.lastPathComponent.localizedStandardCompare(b.folder.lastPathComponent) == .orderedAscending : order == .orderedAscending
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
        let iconImage = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: colorName(project.color))?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        let icon = NSImageView()
        icon.image = iconImage
        icon.contentTintColor = colors[project.color] ?? .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: project.folder.lastPathComponent)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = .labelColor
        let group = project.group.isEmpty ? L10n.t("wb.ungrouped", "未分组") : project.group
        let detail = NSTextField(labelWithString: group + " · " + statusName(project.status))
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
        cell.toolTip = project.folder.path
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

    private func selectProject() {
        scan?.cancel()
        rememberSelection()
        current = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
        actions.forEach { $0.isEnabled = current != nil }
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
                summary.stringValue = L10n.t("wb.card.missing", "找不到文件夹")
                browser.display([], selection: .init(), message: current.folder.path + "\n" + error.localizedDescription + "\n" + L10n.t("wb.relocate", "定位文件夹…"))
            case .success(let photos):
                let reviewed = photos.filter { $0.marked || $0.stars > 0 }.count
                progress.doubleValue = Double(reviewed) / Double(max(1, photos.count))
                summary.stringValue = "✓ / ★   \(reviewed) / \(photos.count)   ·   \(Int(100 * progress.doubleValue))%"
                browser.display(photos, selection: selections[current.id] ?? .init(), message: L10n.t("wb.emptyFolder", "文件夹中没有照片"))
            }
        }
    }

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
            for folder in folders where !projects.contains(where: { $0.folder == folder }) { projects.append(try DeskProject(folder: folder)) }
        } catch { NSApp.presentError(error); return }
        save(projects, preferred: projects.first { $0.folder == first }?.id)
    }

    @objc private func removeProject() {
        guard let current else { return }
        let alert = NSAlert()
        alert.messageText = L10n.f("wb.removeTitle", "从工作台移除“%@”？", current.folder.lastPathComponent)
        alert.informativeText = L10n.t("wb.removeInfo", "只移除引用，不删除照片。")
        alert.addButton(withTitle: L10n.t("wb.removeButton", "移除"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        if alert.runModal() == .alertFirstButtonReturn { save(rows.filter { $0.id != current.id }, preferred: nil) }
    }

    @objc private func relocate() {
        guard var project = current, let folder = choose(multiple: false).first else { return }
        guard !rows.contains(where: { $0.folder == folder && $0.id != project.id }) else {
            NSAlert(error: CocoaError(.fileWriteFileExists)).runModal(); return
        }
        do { try project.relocate(to: folder) } catch { NSApp.presentError(error); return }
        replace(project)
    }

    private func replace(_ project: DeskProject) {
        save(rows.map { $0.id == project.id ? project : $0 }, preferred: project.id)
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
        alert.messageText = project.folder.lastPathComponent
        alert.informativeText = project.folder.path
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
