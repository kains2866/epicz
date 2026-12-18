import AppKit

/// A still viewer supplies its target and source-specific commands. The bar owns the buttons and their order.
@MainActor
struct ViewerBarAction {
    let id: String
    let symbol: String
    let title: String
    let selector: Selector

    init(_ id: String, _ symbol: String, _ title: String, _ selector: Selector) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.selector = selector
    }

    static func geometry(left: Selector, right: Selector, crop: Selector) -> [Self] {
        [Self("rotateLeft", "rotate.left", L10n.t("menu.rotateCCW", "向左旋转 90°"), left),
         Self("rotateRight", "rotate.right", L10n.t("menu.rotateCW", "向右旋转 90°"), right),
         Self("crop", "crop.rotate", L10n.t("menu.straighten", "裁剪与拉直…"), crop)]
    }

    func control(target: AnyObject, identifier: String) -> (view: NSView, button: ToolbarButton) {
        let (view, button) = ToolbarButton.iconButton(target: target, symbol: symbol, tip: title, action: selector,
                                                      size: NSSize(width: 36, height: 32), cornerRadius: 7,
                                                      tint: symbol == "trash" ? .systemRed : .labelColor)
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.title = ""
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(title)
        return (view, button)
    }
}

final class ViewerActionBar: NSVisualEffectView {
    let stack = NSStackView()
    private(set) var browseButtons: [ToolbarButton] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.masksToBounds = true
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func installBrowse(target: NSViewController, prefix: String, geometry: [ViewerBarAction],
                       sourceActions: [ViewerBarAction]) {
        typealias Action = ViewerBarAction
        typealias Viewer = ViewerViewController
        identifier = NSUserInterfaceItemIdentifier(prefix)
        heightAnchor.constraint(equalToConstant: 46).isActive = true
        let zoom = [Action("zoomIn", "plus.magnifyingglass", L10n.t("menu.zoomIn", "放大"), #selector(Viewer.zoomIn(_:))),
                    Action("zoomOut", "minus.magnifyingglass", L10n.t("menu.zoomOut", "缩小"), #selector(Viewer.zoomOut(_:))),
                    Action("fit", "arrow.down.right.and.arrow.up.left", L10n.t("menu.fit", "适应窗口"), #selector(Viewer.zoomFit(_:))),
                    Action("actualSize", "1.magnifyingglass", L10n.t("menu.actualSize", "实际大小"), #selector(Viewer.zoomActual(_:)))]
        let presentation = [Action("slideshow", "play.fill", ShortcutAction.slideshow.title, #selector(Viewer.toggleSlideshow(_:))),
                            Action("strip", "photo.on.rectangle", L10n.t("menu.filmstrip", "缩略图栏"), #selector(Viewer.toggleFilmstrip(_:))),
                            Action("gallery", "square.grid.2x2", ShortcutAction.thumbnailGallery.title, #selector(Viewer.toggleThumbnailGallery(_:)))]
        let export = Action("export", "square.and.arrow.down", SinglePhotoExportPanel.copyTitle, #selector(Viewer.exportAs(_:)))
        for (index, group) in [zoom, geometry, presentation, [export] + sourceActions].enumerated() {
            if index > 0 { addGroupSpace() }
            for action in group {
                let control = action.control(target: target, identifier: prefix + "." + action.id)
                stack.addArrangedSubview(control.view)
                browseButtons.append(control.button)
            }
        }
    }

    func updateExportControl(_ commands: ViewerExportCommands) {
        let action = #selector(ViewerViewController.exportAs(_:))
        guard let button = browseButtons.first(where: { $0.action == action }) else { return }
        let title = commands.title(for: .export)
        button.isEnabled = commands.isEnabled(.export)
        button.setAccessibilityLabel(title)
        button.toolTip = Shortcuts.tooltip(title, .exportAs)
    }

    @discardableResult
    static func updateSlideshowControl(_ button: NSButton, active: Bool) -> String {
        let title = active ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : ShortcutAction.slideshow.title
        if let image = NSImage(systemSymbolName: active ? "stop.fill" : "play.fill", accessibilityDescription: title) {
            button.image = image.withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? image
        }
        button.setAccessibilityLabel(title)
        return title
    }

    private func addGroupSpace() {
        guard let last = stack.arrangedSubviews.last else { return }
        stack.setCustomSpacing(8, after: last)
        let line = NSBox()
        line.boxType = .separator
        stack.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 22).isActive = true
        stack.setCustomSpacing(8, after: line)
    }
}

@MainActor
struct ViewerPagingControls {
    typealias Control = (container: NSView, button: ToolbarButton)
    let previous: Control
    let next: Control

    init(target: NSViewController, previous: Selector, next: Selector, in overlay: NSView, canvas: NSView) {
        func make(_ action: ShortcutAction, symbol: String, title: String, selector: Selector) -> Control {
            let (container, button) = ToolbarButton.iconButton(target: target, symbol: symbol, tip: title, action: selector,
                                                               size: NSSize(width: 44, height: 56), cornerRadius: 11,
                                                               symbolSize: 20, symbolWeight: .semibold)
            button.setAccessibilityLabel(action.title)
            overlay.addSubview(container)
            return (container, button)
        }
        self.previous = make(.prev, symbol: "chevron.left", title: Self.previousTip, selector: previous)
        self.next = make(.next, symbol: "chevron.right", title: Self.nextTip, selector: next)
        NSLayoutConstraint.activate([
            self.previous.container.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 12),
            self.previous.container.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            self.next.container.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -12),
            self.next.container.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
        ])
        refreshShortcutTips()
    }

    private static var previousTip: String { L10n.t("tip.prev", "上一张（←）") }
    private static var nextTip: String { L10n.t("tip.next", "下一张（→）") }

    func refreshShortcutTips() {
        previous.button.toolTip = Shortcuts.tooltip(Self.previousTip, .prev)
        next.button.toolTip = Shortcuts.tooltip(Self.nextTip, .next)
    }
}

@MainActor
final class ViewerControlVisibility {
    enum Zone: CaseIterable { case bottom, top, left, right }
    private let availableZones: () -> Set<Zone>
    private let targets: (Zone) -> [NSView]
    private let requiredZones: () -> Set<Zone>
    private let keepsHoveredControls: () -> Bool
    private var livePointer: () -> CGPoint?
    private let targetFrame: @MainActor (NSView) -> NSRect
    private let onChange: (Set<Zone>, Set<Zone>) -> Void
    private(set) var shownZones = Set<Zone>()
    private var timers: [Zone: Timer] = [:]
    private var lastPointer: CGPoint?
    private var lastPointerZones = Set<Zone>()

    #if DEBUG
    static var debugTrace: ((NSWindow, String) -> Void)?

    func useSyntheticPointer() {
        // Sample the last simulated position even if another app changes focus.
        livePointer = { nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
    }
    #endif

    private func trace(_ event: @autoclosure () -> String) {
        #if DEBUG
        guard let report = Self.debugTrace, let window = targets(.left).first?.window else { return }
        let zones = shownZones.map { String(describing: $0) }.sorted()
        report(window, "\(event()) pointer=\(String(describing: lastPointer)) shown=\(zones)")
        #endif
    }

    init(targets: @escaping (Zone) -> [NSView], requiredZones: @escaping () -> Set<Zone> = { [] },
         keepsHoveredControls: @escaping () -> Bool = { true }, availableZones: @escaping () -> Set<Zone> = { Set(Zone.allCases) },
         livePointer: @escaping () -> CGPoint? = { nil },
         targetFrame: @escaping @MainActor (NSView) -> NSRect = { $0.frame }, onChange: @escaping (Set<Zone>, Set<Zone>) -> Void) {
        self.livePointer = livePointer
        self.availableZones = availableZones
        self.targets = targets
        self.requiredZones = requiredZones
        self.keepsHoveredControls = keepsHoveredControls
        self.targetFrame = targetFrame
        self.onChange = onChange
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
    }

    /// The top and bottom bands take precedence at the corners. Coordinates increase upward.
    static func zones(at point: CGPoint, in area: NSRect) -> Set<Zone> {
        guard area.width > 0, area.height > 0, area.contains(point) else { return [] }
        if point.y < area.minY + max(area.height * 0.25, 120) { return [.bottom] }
        if point.y > area.maxY - max(area.height * 0.18, 80) { return [.top] }
        let side = max(area.width * 0.12, 80)
        var result = Set<Zone>()
        if point.x < area.minX + side { result.insert(.left) }
        if point.x > area.maxX - side { result.insert(.right) }
        return result
    }

    func pointerMoved(to point: CGPoint, in area: NSRect, buttons: Int) {
        guard buttons == 0 else {
            trace("move ignored point=\(point) pressed=\(buttons)")
            return
        }
        lastPointer = point
        trace("move accepted area=\(area)")
        if ViewerViewController.toolbarMode == .mouseMove {
            lastPointerZones = []
            showTemporarily()
            return
        }
        let zones = availableZones()
        let hovered = Set(zones.filter { isOverControl($0, at: point) })
        let inside = Self.zones(at: point, in: area).intersection(zones).union(hovered)
        let departed = lastPointerZones.subtracting(inside)
        lastPointerZones = inside
        setZones(shownZones.union(inside))
        for zone in inside { scheduleHide(zone, after: 3) }
        for zone in departed where shownZones.contains(zone) { scheduleHide(zone, after: 1) }
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        guard lastPointer != nil, let window = notification.object as? NSWindow,
              shownZones.contains(where: { targets($0).contains { $0.window === window } }) else { return }
        trace("resigned key")
        pointerExited()
    }

    func pointerExited() {
        trace("exit")
        lastPointer = nil
        lastPointerZones = []
        for zone in shownZones { scheduleHide(zone, after: 1) }
    }

    func showTemporarily() {
        let zones = availableZones()
        setZones(zones)
        for zone in zones { scheduleHide(zone, after: 3) }
    }

    func setVisible(_ visible: Bool) {
        cancelHide()
        if !visible { lastPointer = nil; lastPointerZones = [] }
        setZones(visible ? availableZones() : [])
    }

    func reset(to zones: Set<Zone> = []) {
        cancelHide()
        lastPointer = nil
        lastPointerZones = []
        shownZones = zones
    }

    func setZones(_ requested: Set<Zone>) {
        let updated = requested.intersection(availableZones()).union(requiredZones())
        let showing = updated.subtracting(shownZones), hiding = shownZones.subtracting(updated)
        guard !showing.isEmpty || !hiding.isEmpty else { return }
        for zone in hiding { cancelHide(zone) }
        shownZones = updated
        onChange(showing, hiding)
    }

    func cancelHide() {
        for timer in timers.values { timer.invalidate() }
        timers.removeAll()
    }

    private func isOverControl(_ zone: Zone, at point: CGPoint) -> Bool {
        targets(zone).contains { targetFrame($0).insetBy(dx: -6, dy: -6).contains(point) }
    }

    private func cancelHide(_ zone: Zone) {
        timers.removeValue(forKey: zone)?.invalidate()
    }

    func scheduleHide(_ zone: Zone, after seconds: TimeInterval) {
        cancelHide(zone)
        trace("schedule hide zone=\(zone) delay=\(seconds)")
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.timers[zone] === timer else { return }
                self.timers[zone] = nil
                // Button tracking can run this timer without another mouseMoved event.
                // Recheck the current frames in case paging moves a control away.
                if let point = self.lastPointer, self.keepsHoveredControls() {
                    let live = self.livePointer()
                    let hovered = self.isOverControl(zone, at: live ?? point)
                    self.trace("hide timer zone=\(zone) live=\(String(describing: live)) hovered=\(hovered)")
                    if hovered {
                        self.scheduleHide(zone, after: 1)
                        return
                    }
                } else {
                    self.trace("hide timer zone=\(zone) hover unavailable")
                }
                self.setZones(self.shownZones.subtracting([zone]))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        timers[zone] = timer
    }

    static func animate(_ targets: [NSView], visible: Bool, canReveal: Bool = true, alongside: () -> Void = {},
                        completion: (() -> Void)? = nil) {
        if visible && canReveal {
            for target in targets { target.isHidden = false }
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = visible ? 0.15 : 0.4
            context.allowsImplicitAnimation = true
            for target in targets { target.animator().alphaValue = visible ? 1 : 0 }
            alongside()
        }, completionHandler: {
            for target in targets { target.isHidden = target.alphaValue < 0.01 }
            completion?()
        })
    }
}

extension SystemPhotoLibraryViewController {
    func buildBrowseBar() -> ViewerActionBar {
        let bar = ViewerActionBar()
        bar.installBrowse(target: self, prefix: "photoLibrary.browse",
                          geometry: ViewerBarAction.geometry(left: #selector(browseRotateLeft), right: #selector(browseRotateRight), crop: #selector(browseCrop)),
                          sourceActions: [ViewerBarAction("edit", "pencil", L10n.t("menu.edit", "编辑"), #selector(beginEdit)),
                                          ViewerBarAction("delete", "trash", Self.libraryDeletionMenuTitle, #selector(browseDelete))])
        return bar
    }

    @objc func browseRotateLeft() { openDraft(intent: .left) }
    @objc func browseRotateRight() { openDraft(intent: .right) }
    @objc func browseCrop() { openDraft(intent: .crop) }
    @objc func browseDelete() { deleteFromPhotosLibrary(nil) }
}
