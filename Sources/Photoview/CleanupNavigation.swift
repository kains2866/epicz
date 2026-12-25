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

/// Hair-thin neutral progress rail pinned along the bottom edge of the status strip.
/// Subclasses NSProgressIndicator so existing progress state and tests stay intact.
final class CleanupProgressRail: NSProgressIndicator {
    private var animating = false
    private var phase: CGFloat = 0
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .bar
        controlSize = .small
        isDisplayedWhenStopped = true
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 2) }

    override var doubleValue: Double { didSet { needsDisplay = true } }
    override var maxValue: Double { didSet { needsDisplay = true } }
    override var minValue: Double { didSet { needsDisplay = true } }
    override var isIndeterminate: Bool { didSet { needsDisplay = true } }

    override func startAnimation(_ sender: Any?) {
        animating = true
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.animating, !self.isHidden, self.isIndeterminate else { return }
                    self.phase = (self.phase + 0.025).truncatingRemainder(dividingBy: 1)
                    self.needsDisplay = true
                }
            }
        }
        needsDisplay = true
    }

    override func stopAnimation(_ sender: Any?) {
        animating = false
        timer?.invalidate()
        timer = nil
        needsDisplay = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopAnimation(nil) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: 0, width: bounds.width, height: min(2, bounds.height))
        Theme.overlay(0.08).setFill()
        track.fill()
        let fill = Theme.color(dark: NSColor.white.withAlphaComponent(0.55),
                               light: NSColor(calibratedWhite: 0.12, alpha: 0.48))
        fill.setFill()
        if isIndeterminate {
            let segment = max(48, track.width * 0.24)
            let x = -segment + (track.width + segment) * phase
            NSBezierPath(roundedRect: NSRect(x: x, y: track.minY, width: segment, height: track.height),
                         xRadius: 1, yRadius: 1).fill()
        } else {
            let span = max(0.0001, maxValue - minValue)
            let fraction = CGFloat(min(1, max(0, (doubleValue - minValue) / span)))
            let width = track.width * fraction
            if width > 0 {
                let rtl = userInterfaceLayoutDirection == .rightToLeft
                let rect = NSRect(x: rtl ? track.maxX - width : 0, y: track.minY, width: width, height: track.height)
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}

/// Translucent neutral pill track hosting the four review section tabs in the top bar.
final class CleanupSectionTrack: NSView {
    let stack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        Theme.paint(self, background: Theme.overlay(0.068))
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

/// Subtle tinted status strip backing the slim progress and context-action row.
final class CleanupStatusStrip: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        Theme.paint(self, background: Theme.overlay(0.032))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Theme.overlay(0.08).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}

/// Tiny 6pt dot summarizing live sync/scan state beside the status label.
final class CleanupStatusDot: NSView {
    enum State { case active, done, paused }
    var state: State = .active { didSet { if state != oldValue { needsDisplay = true } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 6),
            heightAnchor.constraint(equalToConstant: 6),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor
        switch state {
        case .active: color = Theme.color(dark: .white.withAlphaComponent(0.65), light: NSColor(calibratedWhite: 0.2, alpha: 0.65))
        case .done: color = .systemGreen.withAlphaComponent(0.85)
        case .paused: color = .systemOrange.withAlphaComponent(0.85)
        }
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// A compact top-bar navigation pill, separate from the selection state of photos.
final class CleanupSectionButton: NSButton {
    enum Style { case segment, trailing }

    private let countLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: "")
    private let glyph = NSImageView()
    private let style: Style
    private var current = false
    private var count = 0
    private var hovered = false
    private var tracking: NSTrackingArea?
    private let pending: Bool

    private var cornerRadius: CGFloat { style == .segment ? 5 : 7 }
    private var pillHeight: CGFloat { style == .segment ? 20 : 24 }

    init(section: CleanupSection, symbol: String, index: Int, style: Style = .segment) {
        pending = section == .pending
        self.style = style
        super.init(frame: .zero)
        tag = index
        isBordered = false
        title = ""
        wantsLayer = true
        setButtonType(.momentaryPushIn)
        setAccessibilityRole(.radioButton)
        nameLabel.stringValue = section.title
        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.usesSingleLineMode = true
        nameLabel.lineBreakMode = .byTruncatingTail
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.usesSingleLineMode = true
        countLabel.alignment = .center
        if style == .trailing {
            glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            glyph.setAccessibilityElement(false)
            addSubview(glyph)
        }
        for view in [nameLabel, countLabel] as [NSView] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: pillHeight).isActive = true
        identifier = NSUserInterfaceItemIdentifier("cleanup.section." + section.rawValue)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let nameWidth = ceil(nameLabel.intrinsicContentSize.width) + 4
        let countWidth = ceil(countLabel.intrinsicContentSize.width) + 2
        let iconWidth: CGFloat = style == .trailing ? 17 : 0
        let horizontalPadding: CGFloat = 14
        let gap: CGFloat = countWidth > 0 ? 4 : 0
        return NSSize(width: horizontalPadding + iconWidth + nameWidth + gap + countWidth,
                      height: pillHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        needsDisplay = true
    }

    private func dangerColor() -> NSColor {
        Theme.color(dark: NSColor(calibratedRed: 1, green: 0.48, blue: 0.46, alpha: 1),
                    light: NSColor(calibratedRed: 0.78, green: 0.16, blue: 0.16, alpha: 1))
    }

    private func applyColors() {
        if pending && (count > 0 || current) {
            let tint = dangerColor()
            nameLabel.textColor = tint
            glyph.contentTintColor = tint
            countLabel.textColor = tint.withAlphaComponent(0.9)
        } else {
            nameLabel.textColor = current ? .labelColor : .secondaryLabelColor
            glyph.contentTintColor = current ? .labelColor : .secondaryLabelColor
            countLabel.textColor = current ? .secondaryLabelColor : .tertiaryLabelColor
        }
    }

    func update(current: Bool, count: Int, awaiting: Bool = false) {
        self.current = current
        self.count = count
        let next = awaiting ? "—" : String(count)
        let changed = countLabel.stringValue != next
        countLabel.stringValue = next
        toolTip = "\(nameLabel.stringValue) (\(next))"
        setAccessibilityLabel(toolTip)
        setAccessibilityValue(current ? 1 : 0)
        applyColors()
        if changed { invalidateIntrinsicContentSize() }
        needsLayout = true
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }

    override func keyDown(with event: NSEvent) {
        if isEnabled, [36, 49, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat { performClick(nil) }
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = cornerRadius
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        if pending && current {
            let tint = dangerColor()
            tint.withAlphaComponent(0.14).setFill()
            path.fill()
            tint.withAlphaComponent(0.32).setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke()
        } else if current {
            Theme.color(dark: NSColor.white.withAlphaComponent(0.16), light: .white).setFill()
            path.fill()
            Theme.overlay(0.10).setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke()
        } else if isHighlighted || hovered {
            let fill = pending && count > 0 ? dangerColor().withAlphaComponent(isHighlighted ? 0.18 : 0.11)
                : Theme.overlay(isHighlighted ? 0.14 : 0.075)
            fill.setFill()
            path.fill()
        }
    }

    override func layout() {
        super.layout()
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let padding: CGFloat = 7
        let nameSize = nameLabel.intrinsicContentSize
        let countSize = countLabel.intrinsicContentSize
        let countW = ceil(countSize.width) + 2, countH = ceil(countSize.height)
        let iconSpace: CGFloat = style == .trailing ? 17 : 0
        let maxNameW = max(0, bounds.width - padding * 2 - iconSpace - 4 - countW)
        let nameW = min(ceil(nameSize.width) + 4, maxNameW), nameH = ceil(nameSize.height)
        let nameY = floor((bounds.height - nameH) / 2)
        let countY = floor((bounds.height - countH) / 2)
        if style == .trailing {
            let iconSize: CGFloat = 14
            let iconY = floor((bounds.height - iconSize) / 2)
            if rtl {
                glyph.frame = NSRect(x: bounds.width - padding - iconSize, y: iconY, width: iconSize, height: iconSize)
                nameLabel.frame = NSRect(x: glyph.frame.minX - 3 - nameW, y: nameY, width: nameW, height: nameH)
                countLabel.frame = NSRect(x: nameLabel.frame.minX - 4 - countW, y: countY, width: countW, height: countH)
            } else {
                glyph.frame = NSRect(x: padding, y: iconY, width: iconSize, height: iconSize)
                nameLabel.frame = NSRect(x: glyph.frame.maxX + 3, y: nameY, width: nameW, height: nameH)
                countLabel.frame = NSRect(x: nameLabel.frame.maxX + 4, y: countY, width: countW, height: countH)
            }
        } else if rtl {
            nameLabel.frame = NSRect(x: bounds.width - padding - nameW, y: nameY, width: nameW, height: nameH)
            countLabel.frame = NSRect(x: nameLabel.frame.minX - 4 - countW, y: countY, width: countW, height: countH)
        } else {
            nameLabel.frame = NSRect(x: padding, y: nameY, width: nameW, height: nameH)
            countLabel.frame = NSRect(x: nameLabel.frame.maxX + 4, y: countY, width: countW, height: countH)
        }
    }
}

/// Clean key-value popover presenting full scan/sync telemetry without cluttering the status strip.
final class CleanupDetailsPopover: NSViewController {
    private let stack = NSStackView()

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 10))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
        ])
        view = root
    }

    func update(rows: [(String, String)]) {
        _ = view
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for (title, value) in rows {
            let left = NSTextField(labelWithString: title)
            left.font = .systemFont(ofSize: 12)
            left.textColor = .secondaryLabelColor
            let right = NSTextField(labelWithString: value)
            right.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            right.textColor = .labelColor
            right.alignment = .right
            let row = NSStackView(views: [left, NSView(), right])
            row.orientation = .horizontal
            row.alignment = .centerY
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: max(260, ceil(stack.fittingSize.width) + 28),
                                      height: ceil(stack.fittingSize.height) + 24)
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
        let maintenance = actionKeys.filter { ["full", "stop", "undo", "staleDrafts"].contains($0) }
        if menu.numberOfItems > 1 && !maintenance.isEmpty { menu.addItem(.separator()) }
        addCommands(maintenance, to: menu, ids: selected)
    }

    func reviewMenu(ids: Set<String>) -> NSMenu? {
        guard !ids.isEmpty, !checking, !mutation.isBusy else { return nil }
        let keys = availableActions(for: ids).filter { !["stop", "full", "undo", "suggested", "deleteAll", "remove", "staleDrafts"].contains($0) }
        let menu = NSMenu()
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
        if !action.versions.isEmpty {
            guard action.versions.count == focused?.ids.count,
                  action.versions == focused?.ids.compactMap({ scan.photoForReview($0)?.key }) else { return }
        }
        performReviewAction(action.key, targets: action.ids)
    }
}
