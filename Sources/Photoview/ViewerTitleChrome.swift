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
    static let filenameBudget: CGFloat = 260
    static let toolbarTop: CGFloat = 6
    static let toolbarHeight: CGFloat = 34
    static let floatingSearchGap: CGFloat = 10
    static let floatingSearchBottom = toolbarTop + toolbarHeight + floatingSearchGap + toolbarHeight

    static func cornerConstraints(for corner: NSView, in row: NSView) -> [NSLayoutConstraint] {
        [corner.topAnchor.constraint(equalTo: row.topAnchor, constant: toolbarTop),
         corner.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -trailingInset)]
    }
}

final class ViewerFilenameHUD: NSVisualEffectView {
    let label = NSTextField(labelWithString: "")
    static let padding: CGFloat = 8
    private lazy var labelWidth = label.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * Self.padding)

    func textWidth(for text: String) -> CGFloat {
        guard let cell = label.cell?.copy() as? NSCell else { return label.intrinsicContentSize.width }
        cell.stringValue = text
        return cell.cellSize.width
    }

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
    private static let searchButtonWidth: CGFloat = 32
    private let searchSlot = NSView()
    private let searchItem: NSView
    private let searchClip = LibraryChromeOverlay()
    private let floatingBacking = NSVisualEffectView()
    private weak var searchContent: NSView?
    private weak var closingSearch: NSView?
    private var contentWidth: NSLayoutConstraint?
    private var inlineConstraints: [NSLayoutConstraint] = []
    private var floatingConstraints: [NSLayoutConstraint] = []
    private var floatingWidth: NSLayoutConstraint?
    private lazy var slotWidth = searchSlot.widthAnchor.constraint(equalToConstant: Self.searchButtonWidth)
    private var targetWidth = searchButtonWidth
    private var searchFloats = false
    private var onFloatingSearchExit: (() -> Void)?
    var isFloatingSearchVisible: Bool {
        (searchFloats && !searchClip.isHidden) || closingSearch?.superview != nil
    }
    let search: ToolbarButton
    let rating: ToolbarButton
    let sort: ToolbarButton
    let info: ToolbarButton
    let pin: ToolbarButton
    let share: ToolbarButton

    init(target: AnyObject) {
        func control(_ symbol: String, _ tip: String, _ key: String, _ action: Selector?) -> (NSView, ToolbarButton) {
            let (container, button) = ToolbarButton.iconButton(target: target, symbol: symbol, tip: tip, action: action,
                                                               size: NSSize(width: 32, height: 28), cornerRadius: 7)
            button.identifier = NSUserInterfaceItemIdentifier(key)
            button.setAccessibilityLabel(tip)
            return (container, button)
        }
        let findItem = control("magnifyingglass", L10n.t("photoSearch.field", "搜索照片"), "photoSearch.field", nil)
        let ratingItem = control("star", L10n.t("menu.rating", "星级"), "menu.rating", nil)
        (searchItem, search, rating) = (findItem.0, findItem.1, ratingItem.1)
        let sortItem = control("arrow.up.arrow.down", L10n.t("menu.sort", "排序方式"), "menu.sort", #selector(ViewerViewController.showSortMenu(_:)))
        let infoItem = control("info.circle", ShortcutAction.info.title, "menu.info", #selector(ViewerViewController.toggleInfoPanel(_:)))
        let pinItem = control("pin", L10n.t("tip.pin", "窗口置顶：浮在其他软件上面"), "menu.pin", #selector(ViewerViewController.togglePinned(_:)))
        let shareItem = control("square.and.arrow.up", L10n.t("tip.share", "分享"), "menu.share", #selector(ViewerViewController.shareCurrent(_:)))
        let help = control("questionmark.circle", ContextHelp.title, "guide.context", #selector(AppDelegate.showContextHelp(_:)))
        help.1.target = NSApp.delegate
        help.1.toolTip = nil
        help.1.hoverHelp = { [weak target] in ContextHelp.current(target) }
        (sort, info, pin, share) = (sortItem.1, infoItem.1, pinItem.1, shareItem.1)
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        searchItem.wantsLayer = true
        searchItem.layer?.cornerRadius = 7
        searchItem.layer?.cornerCurve = .continuous
        searchSlot.addSubview(searchItem)
        stack.addArrangedSubview(searchSlot)
        for item in [ratingItem, sortItem, infoItem, pinItem, shareItem] { stack.addArrangedSubview(item.0) }
        #if !FLIPIC_PRO
        let desk = control("rectangle.3.group", ShortcutAction.workbench.title, "menu.workbench", #selector(AppDelegate.showProjectDesk(_:)))
        desk.1.target = NSApp.delegate
        desk.1.hoverTip = { Shortcuts.tooltip(ShortcutAction.workbench.title, .workbench) }
        stack.addArrangedSubview(desk.0)
        #endif
        stack.addArrangedSubview(help.0)
        addSubview(stack)
        NSLayoutConstraint.activate([
            slotWidth, searchSlot.heightAnchor.constraint(equalToConstant: 28),
            searchItem.trailingAnchor.constraint(equalTo: searchSlot.trailingAnchor),
            searchItem.centerYAnchor.constraint(equalTo: searchSlot.centerYAnchor),
            heightAnchor.constraint(equalTo: infoItem.0.heightAnchor, constant: stack.edgeInsets.top + stack.edgeInsets.bottom),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refreshInfoTooltip()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshInfoTooltip), name: Shortcuts.didChange, object: nil)
    }

    /// Width outside the search slot, including padding and the optional film control.
    var fixedControlsWidth: CGFloat {
        let controls = stack.arrangedSubviews.filter { $0 !== searchSlot && !$0.isHidden }.count
        return CGFloat(controls) * (Self.searchButtonWidth + stack.spacing) + stack.edgeInsets.left + stack.edgeInsets.right
    }

    func showBrowsingControls(_ visible: Bool) {
        for control in stack.arrangedSubviews where control !== searchSlot { control.isHidden = !visible }
    }

    /// Both positions share a clipping view in the same window. Changing constraints keeps
    /// AppKit's field editor attached and leaves the trailing buttons anchored during animation.
    func installSearchOverlay(in host: NSView, onFloatingSearchExit: @escaping () -> Void) {
        self.onFloatingSearchExit = onFloatingSearchExit
        searchClip.translatesAutoresizingMaskIntoConstraints = false
        searchClip.wantsLayer = true
        searchClip.layer?.masksToBounds = true
        searchClip.isHidden = true
        floatingBacking.translatesAutoresizingMaskIntoConstraints = false
        floatingBacking.material = .hudWindow
        floatingBacking.blendingMode = .withinWindow
        floatingBacking.state = .active
        floatingBacking.wantsLayer = true
        floatingBacking.layer?.cornerRadius = 11
        floatingBacking.layer?.cornerCurve = .continuous
        floatingBacking.layer?.masksToBounds = true
        searchClip.addSubview(floatingBacking)
        host.addSubview(searchClip)
        let width = searchClip.widthAnchor.constraint(equalToConstant: 0)
        floatingWidth = width
        inlineConstraints = [
            searchClip.leadingAnchor.constraint(equalTo: searchSlot.leadingAnchor),
            searchClip.centerYAnchor.constraint(equalTo: searchSlot.centerYAnchor),
            searchClip.widthAnchor.constraint(equalTo: searchSlot.widthAnchor),
        ]
        floatingConstraints = [
            searchClip.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            searchClip.topAnchor.constraint(equalTo: bottomAnchor, constant: ViewerTitleLayout.floatingSearchGap),
            width,
        ]
        NSLayoutConstraint.activate(inlineConstraints + [
            searchClip.heightAnchor.constraint(equalToConstant: ViewerTitleLayout.toolbarHeight),
            floatingBacking.leadingAnchor.constraint(equalTo: searchClip.leadingAnchor),
            floatingBacking.trailingAnchor.constraint(equalTo: searchClip.trailingAnchor),
            floatingBacking.topAnchor.constraint(equalTo: searchClip.topAnchor),
            floatingBacking.bottomAnchor.constraint(equalTo: searchClip.bottomAnchor),
        ])
        floatingBacking.isHidden = true
    }

    func searchLayout(for bar: EpiczPhotoSearchBar, inlineSpace: CGFloat, windowWidth: CGFloat,
                      matchCapacity: Int) -> (width: CGFloat, floating: Bool) {
        let minimum = bar.libraryMinimumWidth(compactMode: true, iconActions: true, matchCapacity: matchCapacity)
        let floating = inlineSpace.rounded(.down) < minimum + (searchFloats ? 12 : 0)
        let available = floating ? windowWidth - 2 * ViewerTitleLayout.trailingInset : inlineSpace
        let preferred = floating ? 420 : max(440, bar.libraryMinimumWidth(compactMode: false, iconActions: false, matchCapacity: matchCapacity))
        return (max(Self.searchButtonWidth, min(preferred, available).rounded(.down)), floating)
    }

    func setSearchVisible(_ visible: Bool) {
        searchClip.isHidden = !visible || searchContent == nil
    }

    func setSearchContent(_ content: NSView?, width: CGFloat = 0, floating: Bool = false, animated: Bool) {
        let floating = content != nil && floating
        let width = max(Self.searchButtonWidth, width)
        let nextWidth = content == nil || floating ? Self.searchButtonWidth : width
        let changedContent = searchContent !== content
        let changedPlacement = searchFloats != floating
        let allowsMotion = animated && window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if content == nil, searchFloats, allowsMotion, !searchClip.isHiddenOrHasHiddenAncestor {
            animateFloatingSearchExit()
        }
        if changedContent {
            if content != nil { closingSearch?.removeFromSuperview() }
            contentWidth?.isActive = false
            searchContent?.removeFromSuperview()
            searchContent = content
            contentWidth = nil
            if let content {
                searchClip.addSubview(content)
                let constraint = content.widthAnchor.constraint(equalToConstant: width)
                contentWidth = constraint
                NSLayoutConstraint.activate([constraint,
                    content.leadingAnchor.constraint(equalTo: searchClip.leadingAnchor),
                    content.centerYAnchor.constraint(equalTo: searchClip.centerYAnchor),
                ])
            }
            setSearchVisible(true)
        }
        if changedPlacement {
            NSLayoutConstraint.deactivate(searchFloats ? floatingConstraints : inlineConstraints)
            NSLayoutConstraint.activate(floating ? floatingConstraints : inlineConstraints)
            floatingBacking.isHidden = !floating
            searchFloats = floating
        }
        if changedContent || changedPlacement {
            searchItem.isHidden = content != nil && !floating
            search.state = floating ? .on : .off
            search.contentTintColor = floating ? .controlAccentColor : .labelColor
            searchItem.layer?.backgroundColor = floating ? NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor : nil
        }
        if contentWidth?.constant != width { contentWidth?.constant = width }
        if floating, floatingWidth?.constant != width { floatingWidth?.constant = width }
        if changedPlacement { searchClip.layer?.removeAnimation(forKey: "floatingSearch") }
        if changedContent, floating, allowsMotion {
            animateFloatingSearch(on: searchClip, opening: true)
        }
        guard nextWidth != targetWidth else { return }
        targetWidth = nextWidth
        if allowsMotion, !changedPlacement {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = EpiczPhotoSearchBar.transitionDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                slotWidth.animator().constant = nextWidth
            }
        } else {
            slotWidth.constant = nextWidth
        }
    }

    private func animateFloatingSearchExit() {
        // Keep the closing image noninteractive while the real field editor is removed.
        guard let host = searchClip.superview, !searchClip.bounds.isEmpty,
              let bitmap = searchClip.bitmapImageRepForCachingDisplay(in: searchClip.bounds) else { return }
        searchClip.cacheDisplay(in: searchClip.bounds, to: bitmap)
        let image = NSImage(size: searchClip.bounds.size)
        image.addRepresentation(bitmap)
        let snapshot = LibraryChromeOverlay(frame: searchClip.frame)
        snapshot.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        let imageView = NSImageView(frame: snapshot.bounds)
        imageView.image = image
        snapshot.addSubview(imageView)
        snapshot.wantsLayer = true
        host.addSubview(snapshot, positioned: .above, relativeTo: searchClip)
        closingSearch = snapshot
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        snapshot.layer?.opacity = 0
        animateFloatingSearch(on: snapshot, opening: false)
        CATransaction.commit()
        let cleanup = Timer(timeInterval: EpiczPhotoSearchBar.transitionDuration, repeats: false) { [weak self, weak snapshot] _ in
            guard let snapshot, snapshot.superview != nil else { return }
            snapshot.removeFromSuperview()
            self?.onFloatingSearchExit?()
        }
        RunLoop.main.add(cleanup, forMode: .common)
    }

    private func animateFloatingSearch(on view: NSView, opening: Bool) {
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = opening ? 0 : 1
        opacity.toValue = opening ? 1 : 0
        opacity.duration = EpiczPhotoSearchBar.transitionDuration
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = opening ? 8 : 0
        slide.toValue = opening ? 0 : 8
        slide.duration = EpiczPhotoSearchBar.transitionDuration
        let motion = CAAnimationGroup()
        motion.animations = [opacity, slide]
        motion.duration = EpiczPhotoSearchBar.transitionDuration
        motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        view.layer?.add(motion, forKey: "floatingSearch")
    }

    @objc private func refreshInfoTooltip() {
        info.toolTip = Shortcuts.tooltip(ShortcutAction.info.title, .info)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if FLIPIC_PRO
    func insertFilmControl(target: ViewerViewController, tip: String, action: Selector) -> ToolbarButton {
        let (container, button) = ToolbarButton.iconButton(target: target, symbol: "film", tip: tip, action: action,
                                                          size: NSSize(width: 32, height: 28), cornerRadius: 7)
        stack.insertArrangedSubview(container, at: 3)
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
    static func iconButton(target: AnyObject, symbol: String, tip: String, action: Selector?,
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
