import AppKit

@MainActor
enum ViewerTitleLayout {
    static func leadingPosition(in view: NSView) -> (inset: CGFloat, centerY: CGFloat) {
        guard let window = view.window, window.styleMask.contains(.fullSizeContentView),
              !window.styleMask.contains(.fullScreen), let zoom = window.standardWindowButton(.zoomButton),
              zoom.superview != nil, !zoom.isHiddenOrHasHiddenAncestor, view.bounds.height > 0 else { return (16, 14) }
        let light = view.convert(zoom.bounds, from: zoom)
        let inset = view.userInterfaceLayoutDirection == .rightToLeft ? view.bounds.maxX - light.minX : light.maxX
        return ((inset + 12).rounded(), (view.bounds.maxY - light.midY).rounded())
    }

    static let trailingInset: CGFloat = 10

    static func cornerConstraints(for corner: NSView, in row: NSView) -> [NSLayoutConstraint] {
        [corner.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),
         corner.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -trailingInset)]
    }
}

final class ViewerFilenameHUD: NSVisualEffectView {
    let label = NSTextField(labelWithString: "")
    static let padding: CGFloat = 8
    private lazy var labelWidth = label.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * Self.padding)

    func setDisplayedName(_ name: String?) {
        label.stringValue = name ?? ""
        isHidden = label.stringValue.isEmpty
        label.isHidden = isHidden
        label.toolTip = isHidden ? nil : name
        labelWidth.constant = isHidden ? 0 : -2 * Self.padding
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            labelWidth,
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class ViewerCornerBar: NSVisualEffectView {
    private let stack = NSStackView()
    let sort: ToolbarButton
    let info: ToolbarButton
    let pin: ToolbarButton
    let share: ToolbarButton

    init(target: AnyObject) {
        func control(_ symbol: String, _ tip: String, _ key: String, _ action: Selector) -> (NSView, ToolbarButton) {
            let (container, button) = ToolbarButton.iconButton(target: target, symbol: symbol, tip: tip, action: action,
                                                               size: NSSize(width: 32, height: 28), cornerRadius: 7)
            button.identifier = NSUserInterfaceItemIdentifier(key)
            button.setAccessibilityLabel(tip)
            return (container, button)
        }
        let sortItem = control("arrow.up.arrow.down", L10n.t("menu.sort", "排序方式"), "menu.sort", #selector(ViewerViewController.showSortMenu(_:)))
        let infoItem = control("info.circle", ShortcutAction.info.title, "menu.info", #selector(ViewerViewController.toggleInfoPanel(_:)))
        let pinItem = control("pin", L10n.t("tip.pin", "窗口置顶：浮在其他软件上面"), "menu.pin", #selector(ViewerViewController.togglePinned(_:)))
        let shareItem = control("square.and.arrow.up", L10n.t("tip.share", "分享"), "menu.share", #selector(ViewerViewController.shareCurrent(_:)))
        (sort, info, pin, share) = (sortItem.1, infoItem.1, pinItem.1, shareItem.1)
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for item in [sortItem, infoItem, pinItem, shareItem] { stack.addArrangedSubview(item.0) }
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalTo: infoItem.0.heightAnchor, constant: stack.edgeInsets.top + stack.edgeInsets.bottom),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refreshInfoTooltip()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshInfoTooltip), name: Shortcuts.didChange, object: nil)
    }

    @objc private func refreshInfoTooltip() {
        info.toolTip = Shortcuts.tooltip(ShortcutAction.info.title, .info)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if FLIPIC_PRO
    func insertFilmControl(target: ViewerViewController, tip: String, action: Selector) -> ToolbarButton {
        let (container, button) = ToolbarButton.iconButton(target: target, symbol: "film", tip: tip, action: action,
                                                          size: NSSize(width: 32, height: 28), cornerRadius: 7)
        stack.insertArrangedSubview(container, at: 1)
        return button
    }
    #endif

    func showInfo(_ visible: Bool) { update(info, symbol: "info.circle", active: visible) }
    func showPinned(_ pinned: Bool) { update(pin, symbol: "pin", active: pinned) }

    private func update(_ button: ToolbarButton, symbol: String, active: Bool) {
        button.state = active ? .on : .off
        button.image = NSImage(systemSymbolName: active ? symbol + ".fill" : symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        button.contentTintColor = active ? .controlAccentColor : .labelColor
    }
}

extension ToolbarButton {
    /// Size the container with Auto Layout so AppKit's button constraints do not shrink the hit target.
    static func iconButton(target: AnyObject, symbol: String, tip: String, action: Selector,
                           size: NSSize, cornerRadius: CGFloat, symbolSize: CGFloat = 15,
                           symbolWeight: NSFont.Weight = .medium, tint: NSColor = .labelColor) -> (NSView, ToolbarButton) {
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: size.width),
            container.heightAnchor.constraint(equalToConstant: size.height),
        ])
        let button = ToolbarButton(frame: container.bounds)
        button.target = target
        button.action = action
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) {
            button.image = image.withSymbolConfiguration(.init(pointSize: symbolSize, weight: symbolWeight)) ?? image
        } else {
            button.title = tip
        }
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = tint
        button.toolTip = tip
        button.wantsLayer = true
        button.layer?.cornerRadius = cornerRadius
        button.autoresizingMask = [.width, .height]
        container.addSubview(button)
        return (container, button)
    }
}
