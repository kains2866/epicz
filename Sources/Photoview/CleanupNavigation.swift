import AppKit
import CleanupCore

/// Native rounded bezels have transparent insets. Draw all comparison backgrounds
/// in the same bounds, leaving labels, symbols, keyboard focus and tracking to AppKit.
final class CleanupActionButton: NSButton {
    var fill: NSColor? {
        didSet {
            guard fill != oldValue else { return }
            isBordered = fill == nil
            imageHugsTitle = true
            updateTint()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { updateTint() } }
    }

    private func updateTint() {
        contentTintColor = fill != nil && isEnabled ? .white : nil
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if !isBordered {
            if imagePosition != .imageOnly { size.width += 18 }
            size.height = controlSize == .small ? 20 : 24
        }
        return size
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isBordered else { super.draw(dirtyRect); return }
        let radius = bounds.height / 3
        let background = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        if let fill, isEnabled {
            // Cap brightness for white text, including yellow and green system accents.
            let brightness = fill.usingColorSpace(.genericGray)?.whiteComponent ?? 0.5
            let shade = max(0.26, 1 - 0.32 / max(0.32, brightness)) + (isHighlighted ? 0.12 : 0)
            (fill.blended(withFraction: shade, of: .black) ?? fill).setFill()
        } else {
            (isEnabled ? NSColor.controlColor : Theme.overlay(0.10)).setFill()
        }
        background.fill()
        if fill == nil && isEnabled {
            if isHighlighted {
                Theme.overlay(0.14).setFill()
                background.fill()
            }
            NSColor.separatorColor.setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke()
        }
        super.draw(dirtyRect)
    }
}

func cleanupToolTip(_ title: String, shortcut: String?) -> String {
    shortcut.map { "\(title) (\($0))" } ?? title
}

func cleanupPairChoice(side: Int, compact: Bool) -> String {
    let kept = side == 0 ? "A" : "B", queued = side == 0 ? "B" : "A"
    if compact { return L10n.f("cleanup.ui.keepPairShort", "留 %1$@，%2$@ 待删", kept, queued) }
    return L10n.f("cleanup.ui.keepPair", "保留 %1$@，将 %2$@ 加入待删除…", kept, queued).trimmingCharacters(in: CharacterSet(charactersIn: "…"))
}

func cleanupKeepTitle(_ count: Int, compact: Bool = true) -> String {
    // One eligible photo can belong to a larger group with protected copies.
    return compact ? L10n.f("cleanup.ui.keepQueueShort", "保留（待删 %d）", count)
                   : L10n.f("cleanup.ui.keepQueue", "保留这张（%d 张待删）", count)
}

/// The comparison keeps a row even between messages. Its empty area must pass clicks through.
final class CleanupFeedbackRow: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

final class CleanupFeedbackBar: NSStackView {
    var visibilityChanged: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var timeout: Task<Void, Never>?
    private var started: ContinuousClock.Instant?
    private var remaining: Duration = .zero
    private var hovered = false

    func show(for duration: Duration = .seconds(6)) {
        timeout?.cancel()
        isHidden = false
        visibilityChanged?()
        remaining = duration
        resume()
    }

    func dismiss() {
        timeout?.cancel()
        timeout = nil
        started = nil
        hovered = false
        isHidden = true
        visibilityChanged?()
    }

    private func resume() {
        guard !hovered, !isHidden else { return }
        started = .now
        timeout = Task { [weak self, remaining] in
            do { try await Task.sleep(for: remaining) } catch { return }
            self?.dismiss()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHidden, !hovered else { return }
        hovered = true
        if let started { remaining -= started.duration(to: .now) }
        timeout?.cancel()
        started = nil
    }

    override func mouseExited(with event: NSEvent) {
        guard hovered else { return }
        hovered = false
        resume()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

/// A navigation choice, separate from the checkboxes used to select photos.
final class CleanupSectionButton: NSButton {
    private let countLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let glyph = NSImageView()
    private var current = false
    private let pending: Bool

    init(section: CleanupSection, symbol: String, index: Int) {
        pending = section == .pending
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
        countLabel.alignment = userInterfaceLayoutDirection == .rightToLeft ? .left : .right
        for view in [glyph, nameLabel, countLabel] as [NSView] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        widthAnchor.constraint(equalToConstant: 196).isActive = true
        heightAnchor.constraint(equalToConstant: 29).isActive = true
        identifier = NSUserInterfaceItemIdentifier("cleanup.section." + section.rawValue)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(current: Bool, count: Int, awaiting: Bool = false) {
        self.current = current
        countLabel.stringValue = awaiting ? "—" : String(count)
        toolTip = "\(nameLabel.stringValue) (\(countLabel.stringValue))"
        setAccessibilityLabel(toolTip)
        setAccessibilityValue(current ? 1 : 0)
        nameLabel.textColor = current ? .alternateSelectedControlTextColor : .labelColor
        let tint: NSColor = pending && count > 0 ? Theme.color(dark: .systemRed, light: .systemRed.blended(withFraction: 0.25, of: .black) ?? .systemRed) : .secondaryLabelColor
        glyph.contentTintColor = current ? .alternateSelectedControlTextColor : tint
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
        let w = ceil(countLabel.intrinsicContentSize.width) + 6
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
        var versions = [CleanupKey]()
        var source: CleanupKeptSource?
        var keptKey: CleanupKey?
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Keep the pull-down's title item. Never mutate a tracking menu on scan updates.
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        menu.autoenablesItems = false
        if let focused, usesPairActions {
            for id in focused.ids {
                addCommands(["stage"], to: menu, ids: [id])
                if !availableActions(for: [id]).contains("stage") {
                    menu.items.last?.isEnabled = false
                    menu.items.last?.toolTip = reviewRestriction("stage", selection: [id])
                }
            }
        }
        if let focused, focused.record == nil {
            for id in focused.ids { addKeptSources(id, to: menu) }
        }
        let maintenance = actionKeys.filter { ["full", "stop", "undo", "staleDrafts"].contains($0) }
        if menu.numberOfItems > 1 && !maintenance.isEmpty { menu.addItem(.separator()) }
        addCommands(maintenance, to: menu, ids: selected)
    }

    func showKeptMenu(_ id: String, at badge: NSView) {
        let menu = NSMenu()
        addKeptSources(id, to: menu)
        if menu.numberOfItems > 0 { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: badge.bounds.maxY), in: badge) }
    }

    private func addKeptSources(_ id: String, to menu: NSMenu) {
        guard !stale, !checking, !mutation.isBusy, let run, run.valid, run.historyCurrent,
              let photo = run.photos[id], decisions?.isKept(photo.key) == true else { return }
        let sources = keptSources(for: photo.key)
        guard !sources.isEmpty else { return }
        let side = comparisonSide(id).map { $0 == 0 ? "A · " : "B · " } ?? ""
        let label = cleanupText("keptSources") + " · " + side + photo.name
        let target: NSMenu
        if sources.count > 1 {
            target = NSMenu()
            menu.addItem(withTitle: label, action: nil, keyEquivalent: "").submenu = target
        } else { target = menu }
        for source in sources {
            var detail = cleanupText(source.canRemove ? "removeKeep" : "noSource")
            if let row = source.row {
                let others = row.ids.filter { $0 != id }.compactMap { run.photos[$0]?.name }
                detail = others.prefix(2).joined(separator: ", ") + (others.count > 2 ? "…" : "")
            }
            if let date = source.records.first?.date { detail += " · " + date.formatted(date: .numeric, time: .standard) }
            let title = sources.count > 1 ? detail : label + " · " + detail
            let item = target.addItem(withTitle: title, action: #selector(performAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Command(key: "keptSources", ids: [id], rowID: row?.id, section: section,
                                             run: run, source: source, keptKey: photo.key)
        }
    }

    func reviewMenu(ids: Set<String>) -> NSMenu? {
        guard !ids.isEmpty, !checking, !mutation.isBusy else { return nil }
        let keys = availableActions(for: ids).filter { !["stop", "full", "undo", "suggested", "deleteAll", "remove", "staleDrafts"].contains($0) }
        let menu = NSMenu()
        if ids.count == 1, let id = ids.first { addKeptSources(id, to: menu) }
        addCommands(keys, to: menu, ids: ids)
        return menu.numberOfItems == 0 ? nil : menu
    }

    func actionTitle(_ key: String, ids: Set<String>) -> String {
        switch key {
        case "staleDrafts": return L10n.f("cleanup.ui.staleDrafts", "移除无法匹配的待删除标记 (%d)", obsoleteDrafts.count)
        case "keep":
            if row != nil, let id = ids.first, ids.count == 1 {
                if usesPairActions, let side = comparisonSide(id) { return cleanupPairChoice(side: side, compact: false) }
                return cleanupKeepTitle(keepImpact(for: id), compact: false)
            }
            let queued = L10n.f("cleanup.ui.pendingCount", "%d 张待删除", keepImpact(excluding: ids))
            return "\(cleanupText("keep")) (\(ids.count)) · \(queued)"
        case "stage", "unstage":
            if usesPairActions, let id = ids.first, ids.count == 1, let side = comparisonSide(id) {
                return cleanupText(key) + " (\(side == 0 ? "A" : "B"))"
            }
            let count = key == "stage" ? stageImpact(for: ids) : ids.count
            return cleanupText(key) + " (\(count))"
        case "remove", "delete", "trash":
            let title = key == "trash" ? L10n.t("cleanup.trash", "移到废纸篓") : cleanupText(key)
            let count = rows.count > 1 ? L10n.f("cleanup.ui.allCount", "全部 %d 张", rows.count) : String(rows.count)
            return "\(title) (\(count))…"
        default: return cleanupText(key)
        }
    }

    private func addCommands(_ keys: [String], to menu: NSMenu, ids: Set<String>) {
        for key in keys {
            let item = NSMenuItem(title: actionTitle(key, ids: ids), action: #selector(performAction(_:)), keyEquivalent: "")
            item.target = self
            let versions = focused?.ids.compactMap { run?.photoForReview($0)?.key } ?? []
            if let focused, versions.count != focused.ids.count, !["full", "stop"].contains(key) { item.isEnabled = false }
            item.representedObject = Command(key: key, ids: ids, rowID: row?.id, section: section, run: run, versions: versions)
            if key == "full" { item.toolTip = cleanupText("fullHint") }
            menu.addItem(item)
        }
    }

    @objc private func performAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? Command, let scan = action.run, scan === run,
              action.section == section, action.rowID == row?.id else { return }
        if let key = action.keptKey, let source = action.source { showKeptSource(source, key: key); return }
        if !action.versions.isEmpty {
            guard action.versions.count == focused?.ids.count,
                  action.versions == focused?.ids.compactMap({ scan.photoForReview($0)?.key }) else { return }
        }
        performReviewAction(action.key, targets: action.ids)
    }
}
