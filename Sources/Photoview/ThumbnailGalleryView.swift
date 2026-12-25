import AppKit

enum GalleryPreferences {
    private static let sizeKey = "thumbnailGallery.size"
    private static let fillKey = "thumbnailGallery.fill"
    static var fill: Bool {
        get { UserDefaults.standard.bool(forKey: fillKey) }
        set { UserDefaults.standard.set(newValue, forKey: fillKey) }
    }
    static var size: Double {
        get {
            let stored = UserDefaults.standard.object(forKey: sizeKey) as? Double ?? 0.25
            return (0...1).contains(stored) ? stored : 0.25
        }
        set { if (0...1).contains(newValue) { UserDefaults.standard.set(newValue, forKey: sizeKey) } }
    }
    static var fitTitle: String { L10n.t("gallery.fit", "完整显示") }
    static var fillTitle: String { L10n.t("gallery.fill", "铺满格子") }
    static var sizeTitle: String { L10n.t("gallery.size", "图库缩略图大小") }
    static var openTitle: String { L10n.t("gallery.open", "打开单图") }
    static var exportTitle: String { L10n.t("menu.exportFolder", "导出到文件夹…") }
}

private final class GalleryGrid: NSCollectionView {
    weak var gallery: ThumbnailGalleryView?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return }
        gallery?.click(path.item, flags: event.modifierFlags, double: event.clickCount == 2)
    }
    override func keyDown(with event: NSEvent) { gallery?.handle(event) }
    override func selectAll(_ sender: Any?) { gallery?.selectAll(sender) }
    override func magnify(with event: NSEvent) { gallery?.zoom(event, delta: event.magnification) }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || gallery?.trackingZoom == true {
            gallery?.zoom(event, delta: event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 300 : 12))
        } else { super.scrollWheel(with: event) }
    }
}

private final class GallerySliderCell: NSSliderCell {
    private var slider: GallerySlider? { controlView as? GallerySlider }
    private var expanded: Bool { slider?.hovered == true || slider?.tracking == true }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        let height: CGFloat = expanded ? 3 : 2
        let track = CGRect(x: rect.minX, y: (controlView?.bounds.midY ?? knob.midY) - height / 2, width: rect.width, height: height)
        Theme.overlay(0.18).setFill()
        NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
        let rtl = controlView?.userInterfaceLayoutDirection == .rightToLeft
        let x = slider?.displayX ?? knob.midX
        let active = CGRect(x: rtl ? x : track.minX, y: track.minY,
                            width: max(0, rtl ? track.maxX - x : x - track.minX), height: height)
        NSColor.labelColor.withAlphaComponent(0.68).setFill()
        NSBezierPath(roundedRect: active, xRadius: 1.5, yRadius: 1.5).fill()
        guard slider?.tracking == true, slider?.gallery != nil else { return }
        let travel = max(0, track.width - knob.width)
        NSColor.secondaryLabelColor.setFill()
        for i in 0...GallerySlider.intervals {
            let x = track.minX + knob.width / 2 + travel * CGFloat(i) / CGFloat(GallerySlider.intervals)
            NSBezierPath(rect: CGRect(x: x.rounded() - 0.5, y: track.midY - 3, width: 1, height: 6)).fill()
        }
    }

    override func drawKnob(_ rect: NSRect) {
        let opening = slider?.gallery != nil && slider?.tracking == true && doubleValue >= maxValue
        let width: CGFloat = opening ? 22 : (expanded ? 18 : 16)
        let height: CGFloat = opening ? 16 : (expanded ? 12 : 10)
        let centerY = controlView?.bounds.midY ?? rect.midY
        let thumb = CGRect(x: (slider?.displayX ?? rect.midX) - width / 2, y: centerY - height / 2, width: width, height: height)
        Theme.gray(dark: 0.96, light: 0.15).setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 3, yRadius: 3).fill()
        if opening {
            Theme.gray(dark: 0.15, light: 0.96).setStroke()
            NSBezierPath(roundedRect: thumb.insetBy(dx: 5, dy: 4), xRadius: 1, yRadius: 1).stroke()
        }
    }
}

final class GalleryModeSwitch: NSView {
    private static let cellWidth: CGFloat = 28
    private static let cellHeight: CGFloat = 20
    private static let inset: CGFloat = 2
    private let marker = CALayer()
    private var buttons: [ToolbarButton] = []
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.inset * 2 + Self.cellWidth * CGFloat(buttons.count),
               height: Self.inset * 2 + Self.cellHeight)
    }

    init(target: AnyObject, action: Selector, options: [(String, String)] = [
        ("rectangle.compress.vertical", GalleryPreferences.fitTitle), ("rectangle.expand.vertical", GalleryPreferences.fillTitle)
    ]) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        marker.cornerRadius = 5
        marker.frame = CGRect(x: Self.inset, y: Self.inset, width: Self.cellWidth, height: Self.cellHeight)
        marker.actions = ["position": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(marker)
        for (index, (symbol, title)) in options.enumerated() {
            let (box, button) = ToolbarButton.iconButton(target: target,
                symbol: symbol,
                tip: title, action: action, size: marker.bounds.size, cornerRadius: 5, symbolSize: 12)
            button.tag = index
            button.setAccessibilityLabel(title)
            button.setAccessibilityRole(.radioButton)
            buttons.append(button)
            addSubview(box)
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset + CGFloat(index) * Self.cellWidth).isActive = true
            box.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.overlay(0.07).cgColor
            marker.backgroundColor = Theme.color(dark: NSColor.white.withAlphaComponent(0.16), light: .white).cgColor
        }
    }

    func setEnabled(_ enabled: Bool, at index: Int, tip: String) {
        buttons[index].isEnabled = enabled
        buttons[index].toolTip = tip
        buttons[index].setAccessibilityHelp(tip)
    }

    @discardableResult func select(index: Int, animated: Bool) -> NSImage? {
        marker.isHidden = !buttons.indices.contains(index)
        for button in buttons {
            button.contentTintColor = button.tag == index ? .labelColor : .secondaryLabelColor
            button.setAccessibilityValue(button.tag == index ? 1 : 0)
        }
        guard buttons.indices.contains(index) else { return nil }
        let start = marker.presentation()?.position ?? marker.position
        let column = userInterfaceLayoutDirection == .rightToLeft ? buttons.count - 1 - index : index
        marker.position.x = Self.inset + Self.cellWidth / 2 + CGFloat(column) * Self.cellWidth
        if animated && !isHidden { GalleryMotion.animate(marker, key: "position", from: start, to: marker.position) }
        return buttons[index].image
    }
}

final class GallerySlider: NSSlider {
    func configureTrack() {
        cell = GallerySliderCell()
        isContinuous = true
    }
    static let intervals = 11 // Ten grid increments and a separate single-photo endpoint.
    static let step = 1.0 / Double(intervals - 1)
    static func snapped(_ value: Double) -> Double {
        // Only reaching the physical end can open the photo on release.
        if value >= 1 + step { return 1 + step }
        return min(1, (value / step).rounded() * step)
    }
    weak var gallery: ThumbnailGalleryView?
    private(set) var tracking = false
    private(set) var hovered = false
    override var alignmentRectInsets: NSEdgeInsets {
        let insets = super.alignmentRectInsets
        return NSEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }
    private(set) var displayX: CGFloat?
    private var transition: Timer?
    private var targetX: CGFloat?
    // Interpolate only the thumb and track. The collection lays out once per stop.
    private func animateToStop() {
        guard let cell = cell as? NSSliderCell else { return }
        let end = cell.knobRect(flipped: isFlipped).midX
        guard let start = displayX ?? targetX, targetX != end else { return }
        targetX = end
        transition?.invalidate()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { displayX = nil; return }
        displayX = start
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let remaining = max(0, 1 - (CACurrentMediaTime() - began) / 0.095)
            self.displayX = end + (start - end) * remaining * remaining
            self.needsDisplay = true
            if remaining == 0 { timer.invalidate() }
        }
        transition = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        if gallery == nil {
            tracking = true
            super.mouseDown(with: event)
            tracking = false
            needsDisplay = true
            return
        }
        guard let window, let gallery, !gallery.trackingZoom, let cell = cell as? NSSliderCell else { return }
        gallery.beginZoom(at: nil)
        guard gallery.trackingZoom else { return }
        tracking = true
        let knob = cell.knobRect(flipped: isFlipped)
        targetX = knob.midX
        needsDisplay = true
        let first = convert(event.locationInWindow, from: nil)
        let grabbed = knob.contains(first)
        let initial = doubleValue
        let offset = grabbed ? first.x - knob.midX : 0
        let inset = knob.width / 2
        let travel = max(1, bounds.width - knob.width)
        // Map each event from its absolute position so snapping cannot accumulate drag error.
        var current = event
        while gallery.trackingZoom {
            let point = convert(current.locationInWindow, from: nil)
            let fraction = min(1, max(0, (point.x - offset - inset) / travel))
            let value = (userInterfaceLayoutDirection == .rightToLeft ? 1 - fraction : fraction) * maxValue
            let next = grabbed && abs(point.x - first.x) < 1 ? initial : Self.snapped(value)
            if next != doubleValue || current.type == .leftMouseDown {
                doubleValue = next
                animateToStop()
                sendAction(action, to: target)
            }
            guard current.type != .leftMouseUp,
                  let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { break }
            current = nextEvent
        }
        transition?.invalidate()
        displayX = nil
        targetX = nil
        tracking = false
        hovered = bounds.contains(convert(current.locationInWindow, from: nil))
        needsDisplay = true
        gallery.hideSliderHint()
        gallery.finishZoom()
    }
}

/// Prepare only value types here. AppKit receives the complete selection in one update.
struct FolderGalleryCommit {
    private let files: [ImageItem]
    private(set) var paths = Set<IndexPath>()
    private(set) var versions: [URL: FolderWatcher.Stamp] = [:]
    private(set) var photoCount = 0

    init?(files: [ImageItem], indices: IndexSet) {
        self.files = files
        paths.reserveCapacity(indices.count)
        versions.reserveCapacity(indices.count)
        for index in indices {
            guard !Task.isCancelled, files.indices.contains(index), let stamp = files[index].thumbnailStamp else { return nil }
            let url = files[index].url
            paths.insert(IndexPath(item: index, section: 0))
            versions[url] = stamp
            if !Video.isVideo(url) { photoCount += 1 }
        }
    }

    func matches(_ current: [ImageItem], missing: Set<URL>) -> Bool {
        guard files.count == current.count, !missing.contains(where: { versions[$0] != nil }) else { return false }
        // A shared Swift array buffer still holds the exact reviewed values. A copy
        // (even for a rating change) needs a fresh comparison at the original indices.
        let unchanged = files.withUnsafeBufferPointer { old in
            current.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
        }
        return unchanged || paths.allSatisfy { path in
            let item = current[path.item]
            return files[path.item].url == item.url && files[path.item].thumbnailStamp == item.thumbnailStamp
        }
    }
}

@MainActor
final class ThumbnailGalleryView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    struct Anchor { let index: Int; let fraction: CGFloat; let y: CGFloat }
    private let grid = GalleryGrid()
    private let scroll = NSScrollView()
    private let flow = ThumbnailGalleryLayout()
    private let bar = NSStackView()
    private let counter = NSTextField(labelWithString: "")
    private let slider = GallerySlider()
    private let sliderHint = NSTextField(labelWithString: "")
    private let plus = ToolbarButton()
    private let minus = ToolbarButton()
    private let open = ToolbarButton()
    private let export = ToolbarButton()
    private lazy var mode = GalleryModeSwitch(target: self, action: #selector(changeGalleryMode(_:)))
    private let compactMode = NSPopUpButton(frame: .zero, pullsDown: true)
    private var viewportWork: DispatchWorkItem?
    private var lastOffset: CGFloat = 0
    private var scrollingDown = true
    private var reconciliation: Task<Void, Never>?
    #if DEBUG
    var debugBeforeInstall: (() async -> Void)?
    var debugReconciliation: Task<Void, Never>? { reconciliation }
    var debugCommit: Task<Void, Never>? { committing }
    #endif
    private var committing: Task<Void, Never>?
    private(set) var folderSelection: FolderGalleryCommit?
    private(set) var librarySelection: LibraryFilmstripSelection?
    private static let selectionBatchSize = 256
    private var requests: ThumbnailGalleryRequests
    #if DEBUG
    var soakPool: ThumbnailGalleryRequests { requests }
    func soakScroll(_ index: Int) {
        grid.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
    }
    #endif
    private(set) var snapshot: GallerySnapshot
    private(set) var selection: GallerySelection
    private var current: Int
    private var firstClick: (Int, GallerySelection)?
    private var zoomAnchor: Anchor?
    private var pendingFolder: (GallerySnapshot, Int)?
    private var pendingOpen: Anchor?
    private var revision = 0
    private var previousSize = GalleryPreferences.size
    private var initialOffset: CGFloat?
    private var viewportSize = CGSize.zero
    private var suspended = false
    private var fill = GalleryPreferences.fill
    private var markOverrides = [GalleryID: Bool]()
    private let step = GallerySlider.step
    private var endpoint: Double { 1 + step }
    var trackingZoom: Bool { zoomAnchor != nil }
    var canEnlarge: Bool { !trackingZoom && !suspended && committing == nil && slider.doubleValue < 1 }
    var canShrink: Bool { !trackingZoom && !suspended && committing == nil && slider.doubleValue > 0 }
    var onExit: ((Int?) -> Void)?
    var onStrip: (() -> Void)?
    var onMark: (() -> Void)?
    var onExport: (([URL]) -> Void)? {
        didSet {
            export.isHidden = onExport == nil
            refresh()
        }
    }
    var offset: CGFloat { scroll.contentView.bounds.minY }
    var visibleIndices: [Int] { grid.indexPathsForVisibleItems().map(\.item) }
    var columns: Int { flow.metrics?.columns ?? 1 }
    var canMark: Bool { !suspended && committing == nil && !trackingZoom }
    var canExportSelection: Bool { onExport != nil && canMark && !selection.selected.isEmpty }
    override var isFlipped: Bool { true }

    init(snapshot: GallerySnapshot, selection: GallerySelection, offset: CGFloat?) {
        self.snapshot = snapshot
        self.selection = selection
        current = selection.focus
        requests = ThumbnailGalleryRequests(snapshot)
        initialOffset = offset
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityRole(.group)
        setAccessibilityLabel(ShortcutAction.thumbnailGallery.title)
        grid.gallery = self
        grid.collectionViewLayout = flow
        grid.register(ThumbnailGalleryItem.self, forItemWithIdentifier: ThumbnailGalleryItem.reuse)
        grid.dataSource = self
        grid.delegate = self
        grid.isSelectable = false
        grid.autoresizingMask = [.width]
        grid.backgroundColors = [Theme.windowSurface]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = grid
        addSubview(scroll)
        addSubview(bar)
        bar.spacing = 8
        bar.alignment = .centerY
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(preferencesChanged), name: SettingsWindowController.didChange, object: nil)
        center.addObserver(self, selector: #selector(updateHint), name: Shortcuts.didChange, object: nil)
        center.addObserver(self, selector: #selector(windowResigned(_:)), name: NSWindow.didResignKeyNotification, object: nil)
        scroll.contentView.postsBoundsChangedNotifications = true
        func button(_ symbol: String, _ title: String, _ action: Selector, control: ToolbarButton) {
            control.isBordered = false
            control.imagePosition = .imageOnly
            control.contentTintColor = .labelColor
            control.layer?.cornerRadius = 6
            control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            if control.image == nil { control.title = title }
            control.stripInternalSizeConstraints()
            control.widthAnchor.constraint(equalToConstant: 24).isActive = true
            control.heightAnchor.constraint(equalToConstant: 24).isActive = true
            control.target = self
            control.action = action
            control.toolTip = title
            control.setAccessibilityLabel(title)
            bar.addArrangedSubview(control)
        }
        button("rectangle", GalleryPreferences.openTitle, #selector(openFocused), control: open)
        export.isHidden = true
        button("square.and.arrow.up", GalleryPreferences.exportTitle, #selector(exportSelected), control: export)
        updateHint()
        counter.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        counter.setAccessibilityElement(true)
        counter.setAccessibilityRole(.staticText)
        bar.addArrangedSubview(counter)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bar.addArrangedSubview(spacer)
        mode.setContentCompressionResistancePriority(.required, for: .horizontal)
        bar.addArrangedSubview(mode)
        compactMode.addItems(withTitles: ["", GalleryPreferences.fitTitle, GalleryPreferences.fillTitle])
        compactMode.imagePosition = .imageOnly
        compactMode.target = self
        compactMode.action = #selector(changeCompactMode)
        let compactWidth = compactMode.widthAnchor.constraint(equalToConstant: 48)
        compactWidth.priority = .defaultHigh
        compactWidth.isActive = true
        syncMode()
        bar.addArrangedSubview(compactMode)
        button("square.grid.3x3", ShortcutAction.zoomOut.title, #selector(smaller), control: minus)
        slider.gallery = self
        slider.configureTrack()
        slider.maxValue = endpoint
        slider.doubleValue = previousSize
        slider.target = self
        slider.action = #selector(slid)
        slider.setAccessibilityLabel(GalleryPreferences.sizeTitle)
        slider.toolTip = GalleryPreferences.sizeTitle
        bar.addArrangedSubview(slider)
        // Let the spacer shrink before the slider, and the slider before the count.
        let preferredWidth = slider.widthAnchor.constraint(equalToConstant: 180)
        preferredWidth.priority = .defaultHigh - 1
        preferredWidth.isActive = true
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button("square.grid.2x2", ShortcutAction.zoomIn.title, #selector(larger), control: plus)
        sliderHint.isHidden = true
        sliderHint.alignment = .center
        sliderHint.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        sliderHint.textColor = .white
        sliderHint.wantsLayer = true
        sliderHint.layer?.backgroundColor = NSColor(white: 0.16, alpha: 0.96).cgColor
        sliderHint.layer?.cornerRadius = 7
        sliderHint.setAccessibilityElement(false)
        addSubview(sliderHint)
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    override func updateLayer() { layer?.backgroundColor = Theme.windowSurface.cgColor }
    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); scrolled() }

    override func layout() {
        super.layout()
        let margin = GalleryMetrics.gap
        let top = max(safeAreaInsets.top, window?.contentView === self ? 0 : window.map { $0.frame.height - $0.contentLayoutRect.height } ?? 0)
        let height = max(open.fittingSize.height, mode.fittingSize.height) + 2 * margin
        mode.isHidden = bounds.width < 480
        compactMode.isHidden = !mode.isHidden
        bar.frame = CGRect(x: margin, y: top + margin, width: max(0, bounds.width - 2 * margin), height: height - 2 * margin)
        let rect = CGRect(x: 0, y: top + height, width: bounds.width, height: max(0, bounds.height - height - top))
        guard rect.size != viewportSize, rect.width > 0, rect.height > 0 else { return }
        let first = viewportSize == .zero
        let anchor = first ? nil : visibleAnchor(at: nil)
        viewportSize = rect.size
        scroll.frame = rect
        scroll.layoutSubtreeIfNeeded()
        applySize(anchor)
        if first {
            if let initialOffset { scrollTo(initialOffset) }
            reveal(current, centered: true)
            initialOffset = nil
        }
    }

    func takeFocus() { window?.makeFirstResponder(grid) }

    func suspend() {
        hideSliderHint()
        revision &+= 1
        pendingFolder = nil
        pendingOpen = nil
        committing?.cancel()
        committing = nil
        folderSelection = nil
        librarySelection = nil
        markOverrides.removeAll()
        reconciliation?.cancel()
        reconciliation = nil
        suspended = true
        zoomAnchor = nil
        firstClick = nil
        viewportWork?.cancel()
        viewportWork = nil
        requests.cancelAll()
        for case let item as ThumbnailGalleryItem in grid.visibleItems() { item.clear() }
        grid.isHidden = true
        bar.isHidden = true
    }

    func replace(_ next: GallerySnapshot, current: Int) {
        if trackingZoom, case .folder = next {
            pendingFolder = (next, current)
            return
        }
        replaceNow(next, current: current, anchor: pendingOpen, open: pendingOpen != nil)
    }

    private func replaceNow(_ next: GallerySnapshot, current: Int, anchor: Anchor? = nil, open: Bool = false) {
        suspend()
        guard next.count > 0 else { onExit?(nil); return }
        let token = revision
        if case .folder(let old, _) = snapshot, case .folder(let files, _) = next {
            if open { pendingOpen = anchor }
            let compute = { @Sendable [selection] () -> (GallerySelection, Int?)? in
                guard let updated = selection.reconcileFolder(from: old, to: files) else { return nil }
                let index = anchor.flatMap { point -> Int? in
                    guard old.indices.contains(point.index), let stamp = old[point.index].thumbnailStamp else { return nil }
                    return files.firstIndex { $0.url == old[point.index].url && $0.thumbnailStamp == stamp }
                }
                return (updated, index)
            }
            let apply = { [weak self] (result: (GallerySelection, Int?)?) in
                guard let self, self.revision == token else { return }
                guard let (updated, index) = result else { self.onExit?(nil); return }
                let mapped = anchor.flatMap { a in index.map { Anchor(index: $0, fraction: a.fraction, y: a.y) } }
                let shouldOpen = self.pendingOpen != nil
                self.pendingOpen = nil
                self.install(next, current: current, updated: updated, anchor: mapped)
                if shouldOpen, let index { self.commit(index) }
            }
            if max(old.count, files.count) <= Self.selectionBatchSize { apply(compute()); return }
            let worker = Task.detached(priority: .userInitiated, operation: compute)
            #if DEBUG
            let beforeInstall = debugBeforeInstall
            #endif
            reconciliation = Task {
                let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                #if DEBUG
                await beforeInstall?()
                #endif
                if !Task.isCancelled { apply(result) }
            }
        } else if selection.selected.count > Self.selectionBatchSize {
            reconciliation = Task { [weak self, selection, snapshot] in
                let updated = await selection.reconcileLibrary(from: snapshot, to: next, batchSize: Self.selectionBatchSize)
                guard let self, !Task.isCancelled, self.revision == token else { return }
                guard let updated else { self.onExit?(nil); return }
                self.install(next, current: current, updated: updated)
            }
        } else if let updated = selection.reconcileSmallLibrary(from: snapshot, to: next) {
            install(next, current: current, updated: updated)
        } else { onExit?(nil) }
    }

    private func install(_ next: GallerySnapshot, current: Int, updated: GallerySelection, anchor: Anchor? = nil) {
        reconciliation = nil
        snapshot = next
        self.current = current
        selection = updated
        requests = ThumbnailGalleryRequests(next)
        suspended = false
        grid.isHidden = false
        bar.isHidden = false
        slider.doubleValue = GalleryPreferences.size
        grid.reloadData()
        applySize(anchor)
        if anchor == nil { reveal(selection.focus) }
        refresh()
        takeFocus()
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { snapshot.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        collectionView.makeItem(withIdentifier: ThumbnailGalleryItem.reuse, for: path)
    }
    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt path: IndexPath) {
        guard !suspended, let cell = item as? ThumbnailGalleryItem else { return }
        cell.bind(snapshot, at: path.item, current: current) { [weak self] in self?.commit(path.item) }
        if !markOverrides.isEmpty { cell.setMarked(marked(path.item)) }
        update(cell)
        scrolled()
    }
    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt path: IndexPath) {
        (item as? ThumbnailGalleryItem)?.clear()
    }

    private func update(_ cell: ThumbnailGalleryItem) {
        let i = cell.position
        guard i >= 0 else { return }
        cell.highlight(focused: i == (zoomAnchor?.index ?? selection.focus), selected: selection.selected.contains(i), fill: fill)
    }

    private func marked(_ index: Int) -> Bool {
        guard let id = snapshot.id(index) else { return false }
        return markOverrides[id] ?? snapshot.marked(index)
    }

    func selectedIDs() -> [GalleryID] {
        let selected = selection.selected.isEmpty ? IndexSet(integer: selection.focus) : selection.selected
        return selected.compactMap(snapshot.id)
    }

    func selectedMarkStates() -> [GalleryID: Bool] {
        let selected = selection.selected.isEmpty ? IndexSet(integer: selection.focus) : selection.selected
        var states = [GalleryID: Bool]()
        states.reserveCapacity(selected.count)
        for index in selected {
            guard let id = snapshot.id(index) else { continue }
            states[id] = marked(index)
        }
        return states
    }

    func updateMarks(_ states: [GalleryID: Bool]) {
        guard !states.isEmpty else { return }
        markOverrides.merge(states) { _, next in next }
        if case let .folder(files, queue) = snapshot {
            var updated = files
            for index in updated.indices {
                if let marked = states[.file(updated[index].url)] { updated[index].marked = marked }
            }
            snapshot = .folder(updated, queue)
        }
        for case let cell as ThumbnailGalleryItem in grid.visibleItems() {
            cell.setMarked(marked(cell.position))
        }
    }
    private func refresh() {
        plus.isEnabled = canEnlarge
        minus.isEnabled = canShrink
        export.isEnabled = canExportSelection
        let opening = trackingZoom && slider.doubleValue >= endpoint
        let index = zoomAnchor?.index ?? selection.focus
        let summary = L10n.f("mm.selectedCount", "已选 %1$d / %2$d 张", selection.selected.count, snapshot.count)
        let focus = L10n.f("gallery.focus", "焦点在第 %d 项", index + 1)
        let single = selection.selected.count == 1 && selection.selected.contains(index)
        let position = L10n.f("photoLibrary.position", "%d / %d", index + 1, snapshot.count)
        let text = opening ? GalleryPreferences.openTitle : (single ? position : summary)
        let description = focus + " · " + summary
        if counter.toolTip != description || counter.stringValue != text {
            counter.stringValue = text
            counter.toolTip = description
            counter.setAccessibilityLabel(focus)
            counter.setAccessibilityValueDescription(summary)
            NSAccessibility.post(element: counter, notification: .valueChanged)
        }
        let sizeText = opening ? GalleryPreferences.openTitle : L10n.f("gallery.columns", "每行 %d 张", columns)
        slider.setAccessibilityValueDescription(sizeText)
        if slider.tracking && trackingZoom, let cell = slider.cell as? NSSliderCell {
            sliderHint.stringValue = sizeText
            let knob = slider.convert(cell.knobRect(flipped: slider.isFlipped), to: self)
            let size = sliderHint.intrinsicContentSize
            let width = size.width + 18
            let x = max(4, min(bounds.width - width - 4, knob.midX - width / 2))
            sliderHint.frame = CGRect(x: x.rounded(), y: bar.frame.maxY + 7, width: width, height: size.height + 8)
            sliderHint.isHidden = false
        } else { hideSliderHint() }
        for case let cell as ThumbnailGalleryItem in grid.visibleItems() { update(cell) }
    }
    @objc private func scrolled() {
        guard !suspended, viewportWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.viewportWork = nil
            self?.loadViewport()
        }
        viewportWork = work
        // Sample the latest bounds even when scroll events never pause.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016, execute: work)
    }

    private func loadViewport() {
        guard !suspended, !trackingZoom, let metrics = flow.metrics else { return }
        let rect = scroll.contentView.bounds
        if offset != lastOffset { scrollingDown = offset > lastOffset }
        lastOffset = offset
        let edge = metrics.edge * (window?.backingScaleFactor ?? 1)
        let cells = grid.visibleItems().compactMap { $0 as? ThumbnailGalleryItem }.filter {
            $0.position >= 0 && metrics.frame($0.position).intersects(rect)
        }
        guard !cells.isEmpty else { return }
        let focus = selection.focus
        let ordered = cells.sorted {
            let a = $0.position, b = $1.position
            if a == focus || b == focus { return a == focus && b != focus }
            return abs(metrics.frame(a).midY - rect.midY) < abs(metrics.frame(b).midY - rect.midY)
        }
        for item in ordered { item.load(using: requests, edge: edge, fill: fill) }
        let range = metrics.indices(in: rect)
        let span = min(24, metrics.columns * 2)
        let ahead = range.upperBound..<min(snapshot.count, range.upperBound + span)
        let behind = max(0, range.lowerBound - span)..<range.lowerBound
        requests.preload(scrollingDown ? Array(ahead) : Array(behind.reversed()), edge: edge, fill: fill, focus: focus)
    }

    private func scrollTo(_ y: CGFloat) {
        let limit = max(0, (flow.metrics?.height ?? 0) - scroll.contentSize.height)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: min(limit, max(0, y))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    private func reveal(_ index: Int, centered: Bool = false) {
        guard let metrics = flow.metrics else { return }
        let frame = metrics.frame(index)
        let visible = scroll.contentView.bounds
        if visible.contains(frame) { return }
        if centered { scrollTo(frame.midY - visible.height / 2) }
        else { scrollTo(frame.minY < visible.minY ? frame.minY : frame.maxY - visible.height) }
    }
    private func visibleAnchor(at point: CGPoint?) -> Anchor? {
        guard let metrics = flow.metrics else { return nil }
        let rect = scroll.contentView.bounds
        let index: Int
        if let point, let path = grid.indexPathForItem(at: point) { index = path.item }
        else if metrics.frame(selection.focus).intersects(rect) { index = selection.focus }
        else {
            func distance(_ i: Int) -> CGFloat {
                let f = metrics.frame(i); return hypot(f.midY - rect.midY, f.midX - rect.midX)
            }
            index = metrics.indices(in: rect).min { distance($0) < distance($1) } ?? selection.focus
        }
        let frame = metrics.frame(index)
        let y = point.flatMap { frame.contains($0) ? $0.y : nil } ?? frame.midY
        return Anchor(index: index, fraction: (y - frame.minY) / frame.height, y: y - offset)
    }
    private func applySize(_ anchor: Anchor?) {
        let available = min(scroll.contentSize.width, scroll.contentSize.height - GalleryMetrics.captionHeight) - GalleryMetrics.gap * 2
        guard available > 0 else { return }
        let low = min(available, max(96, GalleryMetrics.captionHeight * 4))
        flow.preferred = floor(low * pow(available / low, min(1, slider.doubleValue)))
        grid.layoutSubtreeIfNeeded()
        if let anchor, let frame = flow.metrics?.frame(anchor.index) {
            scrollTo(frame.minY + anchor.fraction * frame.height - anchor.y)
        }
        refresh()
        scrolled()
    }

    @objc private func updateHint() { open.toolTip = Shortcuts.tooltip(GalleryPreferences.openTitle, .thumbnailGallery) }
    @objc private func preferencesChanged(_ note: Notification) {
        guard ViewerSettingsChange.read(note) == .gallery, !trackingZoom else { return }
        let modeChanged = fill != GalleryPreferences.fill
        fill = GalleryPreferences.fill
        syncMode(animated: modeChanged)
        if modeChanged && slider.doubleValue == GalleryPreferences.size {
            for case let cell as ThumbnailGalleryItem in grid.visibleItems() { cell.setFill(fill) }
            scrolled()
            return
        }
        slider.doubleValue = GalleryPreferences.size
        applySize(visibleAnchor(at: nil))
    }
    private func syncMode(animated: Bool = false) {
        compactMode.item(at: 0)?.image = mode.select(index: fill ? 1 : 0, animated: animated)
        compactMode.toolTip = fill ? GalleryPreferences.fillTitle : GalleryPreferences.fitTitle
        compactMode.setAccessibilityLabel(compactMode.toolTip)
        compactMode.item(at: 1)?.state = fill ? .off : .on
        compactMode.item(at: 2)?.state = fill ? .on : .off
    }
    @objc private func changeCompactMode() {
        applyMode(compactMode.indexOfSelectedItem == 2)
    }
    @objc private func changeGalleryMode(_ sender: NSButton) {
        applyMode(sender.tag == 1)
    }
    private func applyMode(_ newFill: Bool) {
        guard fill != newFill else { takeFocus(); return }
        GalleryPreferences.fill = newFill
        SettingsWindowController.notify(.gallery)
        takeFocus()
    }
    fileprivate func hideSliderHint() { sliderHint.isHidden = true }
    @objc private func slid() {
        guard slider.tracking else {
            guard !trackingZoom, !suspended, committing == nil else { slider.doubleValue = GalleryPreferences.size; return }
            GalleryPreferences.size = min(1, slider.doubleValue)
            SettingsWindowController.notify(.gallery)
            return
        }
        guard trackingZoom else { slider.doubleValue = GalleryPreferences.size; return }
        applySize(zoomAnchor)
    }
    @objc func smaller() { adjust(-step) }
    @objc func larger() { adjust(step) }
    private func adjust(_ delta: Double) {
        guard delta > 0 ? canEnlarge : canShrink else { return }
        let proposed = slider.doubleValue + delta
        // Avoid an extra step at an endpoint after ten floating-point increments.
        GalleryPreferences.size = proposed >= 1 - 1e-9 ? 1 : (proposed <= 1e-9 ? 0 : proposed)
        SettingsWindowController.notify(.gallery)
    }
    func beginZoom(at point: CGPoint?) {
        guard !trackingZoom, !suspended, committing == nil else { return }
        previousSize = GalleryPreferences.size
        zoomAnchor = visibleAnchor(at: point)
    }
    func zoom(_ event: NSEvent, delta: CGFloat) {
        guard !suspended, event.momentumPhase.isEmpty else { return }
        if event.phase.contains(.cancelled) { cancelZoom(); return }
        if !trackingZoom {
            // A refresh or cancellation invalidates the rest of that gesture, including its release.
            guard event.phase.isEmpty || event.phase.contains(.began) else { return }
            beginZoom(at: grid.convert(event.locationInWindow, from: nil))
        }
        updateZoom(by: delta)
        if event.phase.isEmpty || event.phase.contains(.ended) { finishZoom() }
    }
    func updateZoom(by delta: CGFloat) {
        guard trackingZoom else { return }
        slider.doubleValue += delta
        applySize(zoomAnchor)
    }
    @objc private func windowResigned(_ note: Notification) {
        guard note.object as? NSWindow === window else { return }
        pendingOpen = nil
        if trackingZoom { cancelZoom() }
    }
    private func cancelZoom() {
        let anchor = zoomAnchor
        zoomAnchor = nil
        slider.doubleValue = previousSize
        if let pendingFolder { replaceNow(pendingFolder.0, current: pendingFolder.1, anchor: anchor); return }
        applySize(anchor)
    }
    func finishZoom() {
        guard let anchor = zoomAnchor else { return }
        let open = slider.doubleValue >= endpoint
        let value = min(1, slider.doubleValue)
        slider.doubleValue = value
        GalleryPreferences.size = open ? previousSize : value
        SettingsWindowController.notify(.gallery)
        zoomAnchor = nil
        if let pendingFolder { replaceNow(pendingFolder.0, current: pendingFolder.1, anchor: anchor, open: open); return }
        if open { commit(anchor.index) } else { refresh(); scrolled() }
    }

    func click(_ index: Int, flags: NSEvent.ModifierFlags, double: Bool) {
        guard !suspended, committing == nil, (0..<snapshot.count).contains(index) else { return }
        if double {
            if let (first, saved) = firstClick, first == index, saved.selected.contains(index) { selection = saved }
            commit(index)
        } else {
            firstClick = (index, selection)
            selection.pick(index, modifiers: flags)
            refresh()
            scrolled()
        }
    }
    override func selectAll(_ sender: Any?) {
        guard !suspended, committing == nil else { return }
        selection.selectAll(count: snapshot.count)
        refresh()
    }
    @objc func openFocused() { commit(selection.focus) }
    @objc func exportSelected(_ sender: Any?) {
        guard !suspended, committing == nil, !trackingZoom,
              case .folder(let files, _) = snapshot, !selection.selected.isEmpty else { return }
        let urls = selection.selected.sorted().compactMap { index -> URL? in
            guard files.indices.contains(index) else { return nil }
            return files[index].url
        }
        guard !urls.isEmpty else { return }
        onExport?(urls)
    }
    private func commit(_ index: Int) {
        guard !suspended, !trackingZoom, pendingFolder == nil, committing == nil, (0..<snapshot.count).contains(index) else { return }
        let indices = selection.committed(to: index)
        if case .folder(let files, _) = snapshot {
            if indices.count <= Self.selectionBatchSize {
                finishFolderCommit(FolderGalleryCommit(files: files, indices: indices), at: index)
                return
            }
            let worker = Task.detached(priority: .userInitiated) { FolderGalleryCommit(files: files, indices: indices) }
            committing = Task { [weak self] in
                let prepared = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                self?.finishFolderCommit(prepared, at: index)
            }
            return
        }
        guard case .photos(let assets, _, _) = snapshot, indices.count > Self.selectionBatchSize else {
            onExit?(index); return
        }
        committing = Task { [weak self] in
            var prepared = LibraryFilmstripSelection()
            for (offset, i) in indices.enumerated() {
                guard !Task.isCancelled, self != nil else { return }
                if offset.isMultiple(of: Self.selectionBatchSize) { await Task.yield() }
                guard !Task.isCancelled else { return }
                prepared.includeGalleryItem(i, id: assets.item(at: i).id, isAnchor: i == index)
            }
            guard let self, !Task.isCancelled else { return }
            self.committing = nil
            self.librarySelection = prepared
            self.onExit?(index)
            self.librarySelection = nil
        }
    }
    private func finishFolderCommit(_ prepared: FolderGalleryCommit?, at index: Int) {
        committing = nil
        folderSelection = prepared
        onExit?(index)
        folderSelection = nil
    }
    override func cancelOperation(_ sender: Any?) {
        if trackingZoom { cancelZoom() } else { onExit?(nil) }
    }
    func handle(_ event: NSEvent) {
        guard let combo = KeyCombo(event: event) else { return }
        let space = combo.keyCode == 49 && combo.modifiers.isEmpty
        // The viewer's default Space preview is unavailable in the gallery.
        let action = Shortcuts.owner(of: combo, excluding: space ? .peek : nil)
        if event.keyCode == 53 { cancelOperation(nil); return }
        guard !suspended, committing == nil else { return }
        if space, action == nil {
            guard !event.isARepeat, !trackingZoom else { return }
            let path = IndexPath(item: selection.focus, section: 0)
            (grid.item(at: path) as? ThumbnailGalleryItem)?.retry()
            return
        }
        let localKey = [36, 76, 48, 123, 124, 125, 126].contains(event.keyCode) && !combo.isMenuCombo
        if let action, Shortcuts.isCustomized(action) || !localKey {
            if event.isARepeat && !action.allowsViewerRepeat { return }
            switch action {
            case .thumbnailGallery: openFocused()
            case .filmstrip: onStrip?()
            case .mark: onMark?()
            case .zoomIn: larger()
            case .zoomOut: smaller()
            case .fullscreen: window?.toggleFullScreen(nil)
            case .prev: move(-1, extending: false)
            case .next: move(1, extending: false)
            default: break
            }
            return
        }
        let extend = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 36, 76: if !event.isARepeat { openFocused() }
        case 123: move(-1, extending: extend)
        case 124: move(1, extending: extend)
        case 125: move(columns, extending: extend)
        case 126: move(-columns, extending: extend)
        case 48: if extend { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
        default: break
        }
    }
    private func move(_ delta: Int, extending: Bool) {
        guard !trackingZoom else { return }
        let index = max(0, min(snapshot.count - 1, selection.focus + delta))
        firstClick = nil
        selection.move(to: index, extending: extending)
        reveal(index)
        refresh()
        scrolled()
    }
}
