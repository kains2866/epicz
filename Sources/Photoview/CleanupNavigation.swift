import AppKit

/// A navigation choice, separate from the checkboxes used to select photos.
final class CleanupSectionButton: NSButton {
    private let countLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let glyph = NSImageView()
    private var current = false

    init(section: CleanupSection, symbol: String, index: Int) {
        super.init(frame: .zero)
        tag = index
        isBordered = false
        title = ""
        setButtonType(.momentaryPushIn)
        setAccessibilityRole(.radioButton)
        nameLabel.stringValue = section.title
        nameLabel.lineBreakMode = .byTruncatingTail
        glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        for view in [glyph, nameLabel, countLabel] as [NSView] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        widthAnchor.constraint(equalToConstant: 196).isActive = true
        heightAnchor.constraint(equalToConstant: 29).isActive = true
        identifier = NSUserInterfaceItemIdentifier("cleanup.section." + section.rawValue)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(current: Bool, count: Int) {
        self.current = current
        countLabel.stringValue = String(count)
        toolTip = "\(nameLabel.stringValue) (\(count))"
        setAccessibilityLabel(toolTip)
        setAccessibilityValue(current ? 1 : 0)
        nameLabel.textColor = current ? .alternateSelectedControlTextColor : .labelColor
        glyph.contentTintColor = current ? .alternateSelectedControlTextColor : .secondaryLabelColor
        countLabel.textColor = glyph.contentTintColor
        needsLayout = true
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func draw(_ dirtyRect: NSRect) {
        if current || isHighlighted {
            (current ? NSColor.selectedContentBackgroundColor : .quaternaryLabelColor).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }

    override func layout() {
        super.layout()
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let w = ceil(countLabel.intrinsicContentSize.width)
        glyph.frame = NSRect(x: rtl ? bounds.width - 26 : 8, y: 6, width: 18, height: 17)
        countLabel.frame = NSRect(x: rtl ? 8 : bounds.width - w - 8, y: 6, width: w, height: 17)
        nameLabel.frame = NSRect(x: rtl ? w + 16 : 32, y: 6, width: max(0, bounds.width - 48 - w), height: 17)
    }
}

extension CleanupWindowController: NSMenuDelegate {
    private struct Command {
        let key: String
        let ids: Set<String>
        let rowID: String?
        let section: CleanupSection
        weak var run: CleanupRun?
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Keep the pull-down's title item. Never mutate a tracking menu on scan updates.
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        let maintenance = actionKeys.filter { ["full", "stop", "undo", "staleDrafts"].contains($0) }
        addCommands(maintenance, to: menu, ids: selected)
    }

    func reviewMenu(ids: Set<String>) -> NSMenu? {
        guard !ids.isEmpty, !checking, !mutation.isBusy else { return nil }
        let keys = availableActions(for: ids).filter { !["stop", "full", "undo", "suggested", "remove", "staleDrafts"].contains($0) }
        guard !keys.isEmpty else { return nil }
        let menu = NSMenu()
        addCommands(keys, to: menu, ids: ids)
        return menu
    }

    func actionTitle(_ key: String, ids: Set<String>) -> String {
        switch key {
        case "staleDrafts": return L10n.f("cleanup.ui.staleDrafts", "移除已变更照片的草稿 (%d)", obsoleteDrafts.count)
        case "keep":
            if let row, row.ids.count == 2, let id = ids.first, ids.count == 1 {
                return cleanupText("keepOnly") + " (\(row.ids.first == id ? "A" : "B"))"
            }
            return cleanupText("keepRest") + " (\(ids.count))"
        case "stage", "unstage":
            if let focused, focused.ids.count == 2, let id = ids.first, ids.count == 1 {
                return cleanupText(key) + " (\(focused.ids.first == id ? "A" : "B"))"
            }
            return cleanupText(key) + " (\(ids.count))"
        case "remove": return cleanupText(key) + " (\(rows.count))…"
        default: return cleanupText(key)
        }
    }

    private func addCommands(_ keys: [String], to menu: NSMenu, ids: Set<String>) {
        for key in keys {
            let item = NSMenuItem(title: actionTitle(key, ids: ids), action: #selector(performAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Command(key: key, ids: ids, rowID: row?.id, section: section, run: run)
            if key == "full" { item.toolTip = cleanupText("fullHint") }
            menu.addItem(item)
        }
    }

    @objc private func performAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? Command, let scan = action.run, scan === run,
              action.section == section, action.rowID == row?.id else { return }
        performReviewAction(action.key, targets: action.ids)
    }
}
