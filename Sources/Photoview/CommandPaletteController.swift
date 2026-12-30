import AppKit
import EpiczCommandCore
import EpiczWorkflowCore
import Foundation

extension AppDelegate {
    @MainActor @objc func showCommandPalette(_ sender: Any?) {
        CommandPaletteController.shared.toggle()
    }
}

private final class CommandPalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class CommandPaletteController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = CommandPaletteController()

    private struct ActionEntry {
        let descriptor: CommandDescriptor
        let execute: @MainActor () -> Void
    }

    private static let recentsKey = "commandPalette.recentIDs"

    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private weak var previousKeyWindow: NSWindow?

    private var allEntries: [ActionEntry] = []
    private var entryByID: [String: ActionEntry] = [:]
    private var filtered: [CommandDescriptor] = []

    private init() {
        let panel = CommandPalettePanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 390),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        super.init(window: panel)
        panel.delegate = self
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func toggle() {
        if window?.isVisible == true {
            dismiss(restorePrevious: true)
        } else {
            present()
        }
    }

    func present() {
        guard let panel = window else { return }
        if NSApp.keyWindow !== panel {
            previousKeyWindow = NSApp.keyWindow ?? NSApp.mainWindow
        }
        rebuildCatalog()
        searchField.stringValue = ""
        applyFilter()
        positionPanel(panel)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
    }

    func dismiss(restorePrevious: Bool) {
        window?.orderOut(nil)
        if restorePrevious {
            previousKeyWindow?.makeKey()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        window?.orderOut(nil)
    }

    private func positionPanel(_ panel: NSWindow) {
        let anchorFrame = previousKeyWindow?.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = panel.frame.size
        let x = anchorFrame.midX - size.width / 2
        let y = anchorFrame.maxY - size.height - max(60, anchorFrame.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    private func setupUI() {
        guard let content = window?.contentView else { return }
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        effect.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(effect)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 16, weight: .regular)
        searchField.placeholderString = L10n.t("palette.placeholder", "搜索命令、导出预设、工作流或最近文件夹…")
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.rowHeight = 42
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked(_:))
        tableView.doubleAction = #selector(rowClicked(_:))

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = tableView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.stringValue = L10n.t("palette.empty", "没有匹配的命令")
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        effect.addSubview(icon)
        effect.addSubview(searchField)
        effect.addSubview(divider)
        effect.addSubview(scroll)
        effect.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            effect.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            effect.topAnchor.constraint(equalTo: content.topAnchor),
            effect.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            icon.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),

            searchField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -16),
            searchField.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            searchField.heightAnchor.constraint(equalToConstant: 26),

            divider.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            divider.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),

            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    // MARK: - Catalog Collection

    private func rebuildCatalog() {
        var entries: [ActionEntry] = []
        var seenIDs = Set<String>()

        func append(_ entry: ActionEntry) {
            guard seenIDs.insert(entry.descriptor.id).inserted else { return }
            entries.append(entry)
        }

        // 1. Live validated menu items from NSApp.mainMenu
        if let mainMenu = NSApp.mainMenu {
            collectMenuItems(from: mainMenu, breadcrumb: [], into: append)
        }

        // 2. Saved Export Presets (only when a viewer target can handle them)
        if resolveTarget(for: #selector(ViewerViewController.showExportPresets(_:)), explicitTarget: nil) != nil,
           let presets = try? EpiczExportPresetStore.shared.list() {
            for preset in presets {
                let id = "exportPreset:\(preset.name)"
                let desc = CommandDescriptor(
                    id: id,
                    title: preset.name,
                    subtitle: L10n.t("palette.cat.exportPreset", "导出预设"),
                    keywords: ["export", "preset", "导出", "预设"]
                )
                append(ActionEntry(descriptor: desc) {
                    NSApp.sendAction(#selector(ViewerViewController.showExportPresets(_:)), to: nil, from: nil)
                })
            }
        }

        // 3. Desk Workflow Presets
        #if !FLIPIC_PRO
        if let workflows = try? DeskWorkflowStore.shared.list() {
            for workflow in workflows {
                let id = "workflow:\(workflow.id.uuidString)"
                let desc = CommandDescriptor(
                    id: id,
                    title: workflow.name,
                    subtitle: L10n.t("palette.cat.workflow", "工作台工作流预设"),
                    keywords: ["workflow", "desk", "工作流", "工作台", "交付"]
                )
                append(ActionEntry(descriptor: desc) {
                    ProjectDesk.shared.presentAndRunWorkflow(id: workflow.id)
                })
            }
        }
        #endif

        // 4. Recent folders
        for url in Recents.folders.prefix(10) {
            let id = "recent:\(url.path)"
            let desc = CommandDescriptor(
                id: id,
                title: url.lastPathComponent,
                subtitle: L10n.t("palette.cat.recent", "最近打开") + " · " + (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath,
                keywords: ["recent", "folder", "最近", "文件夹", url.path]
            )
            append(ActionEntry(descriptor: desc) {
                (NSApp.delegate as? AppDelegate)?.application(NSApp, open: [url])
            })
        }

        allEntries = entries
        entryByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.descriptor.id, $0) })
    }

    private func collectMenuItems(from menu: NSMenu, breadcrumb: [String], into add: (ActionEntry) -> Void) {
        for item in menu.items {
            if item.isSeparatorItem || item.isHidden { continue }
            let cleanTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let submenu = item.submenu {
                let nextPath = cleanTitle.isEmpty ? breadcrumb : breadcrumb + [cleanTitle]
                collectMenuItems(from: submenu, breadcrumb: nextPath, into: add)
                continue
            }
            guard !cleanTitle.isEmpty, let action = item.action else { continue }
            if action == #selector(AppDelegate.showCommandPalette(_:)) { continue }
            guard isMenuItemExecutable(item, action: action) else { continue }

            let shortcut = Self.formatShortcut(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)
            let subtitle = breadcrumb.joined(separator: " › ")
            let id = "menu:\(subtitle):\(cleanTitle):\(NSStringFromSelector(action)):\(item.tag)"
            let desc = CommandDescriptor(
                id: id,
                title: cleanTitle,
                subtitle: subtitle,
                shortcut: shortcut,
                keywords: [NSStringFromSelector(action), subtitle]
            )
            let capturedTarget = item.target
            add(ActionEntry(descriptor: desc) {
                NSApp.sendAction(action, to: capturedTarget, from: item)
            })
        }
    }

    private func isMenuItemExecutable(_ item: NSMenuItem, action: Selector) -> Bool {
        guard item.isEnabled else { return false }
        guard let target = resolveTarget(for: action, explicitTarget: item.target) else { return false }
        if let validator = target as? NSMenuItemValidation {
            return validator.validateMenuItem(item)
        }
        if let uiValidator = target as? NSUserInterfaceValidations {
            return uiValidator.validateUserInterfaceItem(item)
        }
        return true
    }

    private func resolveTarget(for action: Selector, explicitTarget: AnyObject?) -> AnyObject? {
        if let explicitTarget {
            return explicitTarget.responds(to: action) ? explicitTarget : nil
        }
        var responder: NSResponder? = previousKeyWindow?.firstResponder ?? previousKeyWindow
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        if let wc = previousKeyWindow?.windowController, wc.responds(to: action) { return wc }
        if let delegate = NSApp.delegate, delegate.responds(to: action) { return delegate }
        if NSApp.responds(to: action) { return NSApp }
        return nil
    }

    private static func formatShortcut(key: String, modifiers: NSEvent.ModifierFlags) -> String {
        guard !key.isEmpty else { return "" }
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        let display: String
        switch key {
        case "\r": display = "↩"
        case "\u{1b}": display = "⎋"
        case "\u{8}", "\u{7f}": display = "⌫"
        case " ": display = "Space"
        case String(UnicodeScalar(NSLeftArrowFunctionKey)!): display = "←"
        case String(UnicodeScalar(NSRightArrowFunctionKey)!): display = "→"
        case String(UnicodeScalar(NSUpArrowFunctionKey)!): display = "↑"
        case String(UnicodeScalar(NSDownArrowFunctionKey)!): display = "↓"
        default: display = key.uppercased()
        }
        return out + display
    }

    // MARK: - Filter & Execution

    private var recentIDs: [String] {
        UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
    }

    private func applyFilter() {
        filtered = CommandMatcher.rank(
            allEntries.map(\.descriptor),
            query: searchField.stringValue,
            recentIDs: recentIDs
        )
        tableView.reloadData()
        emptyLabel.isHidden = !filtered.isEmpty
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
    }

    private func executeSelected() {
        let row = tableView.selectedRow
        guard filtered.indices.contains(row) else { return }
        let descriptor = filtered[row]
        guard let entry = entryByID[descriptor.id] else { return }
        let updatedRecents = CommandMatcher.recordRecent(descriptor.id, in: recentIDs)
        UserDefaults.standard.set(updatedRecents, forKey: Self.recentsKey)
        dismiss(restorePrevious: true)
        DispatchQueue.main.async {
            entry.execute()
        }
    }

    @objc private func rowClicked(_ sender: Any?) {
        let clicked = tableView.clickedRow
        guard filtered.indices.contains(clicked) else { return }
        tableView.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        executeSelected()
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard !filtered.isEmpty else { return true }
            let next = min(filtered.count - 1, max(0, tableView.selectedRow + 1))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            guard !filtered.isEmpty else { return true }
            let prev = max(0, tableView.selectedRow - 1)
            tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            tableView.scrollRowToVisible(prev)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            executeSelected()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss(restorePrevious: true)
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeNeutralRowView(horizontalInset: 6, cornerRadius: 7)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = filtered[row]
        let cell = NSTableCellView()

        let title = NSTextField(labelWithString: item.title)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subtitle = NSTextField(labelWithString: item.subtitle)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingMiddle
        subtitle.isHidden = item.subtitle.isEmpty
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: subtitle.isHidden ? [title] : [title, subtitle])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let shortcut = NSTextField(labelWithString: item.shortcut)
        shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        shortcut.textColor = .secondaryLabelColor
        shortcut.alignment = .right
        shortcut.isHidden = item.shortcut.isEmpty
        shortcut.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(textStack)
        cell.addSubview(shortcut)
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: shortcut.leadingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            shortcut.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            shortcut.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
