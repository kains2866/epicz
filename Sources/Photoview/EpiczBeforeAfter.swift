import Foundation

#if !EPICZ_BEFORE_AFTER_MATCHER_TEST
import AppKit
#endif

struct EpiczBeforeAfterPair: Equatable {
    let before: URL
    let after: URL

    static func isEdited(_ url: URL) -> Bool { Name(url)?.isEdited == true }

    struct Match: Equatable {
        let pair: EpiczBeforeAfterPair
        let folderURL: URL
    }

    /// Freeze the order of the visible rows. A hidden counterpart can complete a
    /// pair but cannot add an unrelated row to a filtered folder.
    static func sequence(visible: [URL], candidates: [URL], current: URL, delivery: Bool) -> [Match] {
        func key(_ url: URL) -> String? {
            guard let name = Name(url) else { return nil }
            return name.base.folding(options: .caseInsensitive, locale: nil)
        }
        var groups: [String: [URL]] = [:]
        var paths = Set<String>()
        for url in candidates where paths.insert(url.standardizedFileURL.path).inserted {
            if let key = key(url) { groups[key, default: []].append(url) }
        }
        let rows = Set(visible)
        let preferAfter = isEdited(current)
        var seen = Set<URL>()
        var deliveryRows: [URL: Int] = [:]
        var matches: [Match] = []
        for url in visible {
            if Task.isCancelled { return [] }
            guard let key = key(url), let candidates = groups[key] else { continue }
            if delivery {
                guard let pair = Self.delivery(current: url, candidates: candidates) else { continue }
                let partner = pair.before == url ? pair.after : pair.before
                let row = Match(pair: pair, folderURL: url)
                if let index = deliveryRows[partner] {
                    let previous = matches[index].folderURL
                    if url == current || (previous != current && isEdited(previous) != preferAfter && isEdited(url) == preferAfter) {
                        matches[index] = row
                    }
                } else {
                    deliveryRows[partner] = matches.count
                    matches.append(row)
                }
            } else {
                guard candidates.count == 2, let pair = resolve(current: url, candidates: candidates),
                      seen.insert(pair.before).inserted else { continue }
                let preferred = preferAfter ? pair.after : pair.before
                matches.append(Match(pair: pair, folderURL: rows.contains(preferred) ? preferred : url))
            }
        }
        return matches
    }

    static func delivery(current: URL, candidates: [URL]) -> Self? {
        guard let original = Name(current) else { return nil }
        var result: Self?
        var seen = Set([current.standardizedFileURL.path])
        for candidate in candidates {
            guard let name = Name(candidate), name.base.caseInsensitiveCompare(original.base) == .orderedSame,
                  !(original.isEdited && name.isEdited), seen.insert(candidate.standardizedFileURL.path).inserted else { continue }
            guard result == nil else { return nil }
            result = original.isEdited ? Self(before: candidate, after: current) : Self(before: current, after: candidate)
        }
        return result
    }

    static func resolve(current: URL, candidates: [URL]) -> Self? {
        guard let currentName = Name(current) else { return nil }
        let currentPath = current.standardizedFileURL
        let folder = currentPath.deletingLastPathComponent().path
        var match: URL?
        var matchedPath: String?

        for candidate in candidates {
            guard let candidateName = Name(candidate),
                  candidateName.isEdited != currentName.isEdited,
                  candidateName.base.caseInsensitiveCompare(currentName.base) == .orderedSame else { continue }
            let candidatePath = candidate.standardizedFileURL
            guard candidatePath.deletingLastPathComponent().path == folder,
                  candidatePath.path != currentPath.path,
                  candidatePath.path != matchedPath else { continue }
            guard match == nil else { return nil }
            match = candidate
            matchedPath = candidatePath.path
        }

        guard let match else { return nil }
        return currentName.isEdited ? Self(before: match, after: current) : Self(before: current, after: match)
    }

    private struct Name {
        private static let markers = ["-edited", "_edited", "-编辑", "_编辑"]

        let base: String
        let isEdited: Bool

        init?(_ url: URL) {
            guard url.isFileURL, !url.hasDirectoryPath else { return nil }
            let stem = url.deletingPathExtension().lastPathComponent
            let marker = Self.markers.lazy.compactMap {
                stem.range(of: $0, options: [.caseInsensitive, .anchored, .backwards])
            }.first
            let base = marker.map { String(stem[..<$0.lowerBound]) } ?? stem
            guard !base.isEmpty else { return nil }
            self.base = base
            isEdited = marker != nil
        }
    }
}

#if !EPICZ_BEFORE_AFTER_MATCHER_TEST
final class EpiczBeforeAfterView: NSView {
    let beforeView = ZoomableImageView()
    let afterView = ZoomableImageView()
    private let afterViewport = EpiczBeforeAfterViewport()
    private let divider = EpiczBeforeAfterDivider()
    private let opacitySlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var isUpdatingViewport = false
    private static let fitted = ZoomableImageView.ViewState(fit: true, zoom: 1, center: CGPoint(x: 0.5, y: 0.5))

    var onViewportChange: (() -> Void)?
    var onNavigate: ((Int) -> Void)?
    var onFirst: (() -> Void)?
    var onLast: (() -> Void)?
    var onActivateSide: ((Int) -> Void)?
    var menuForSide: ((Int) -> NSMenu?)?
    /// Cleanup switches between two full frames without changing the drag position.
    var visibleSide: Int? {
        didSet {
            divider.isHidden = visibleSide != nil
            afterViewport.isHidden = visibleSide == 0 || editedOpacity == 0
            updateReveal()
        }
    }

    func image(for side: Int) -> ZoomableImageView { side == 0 ? beforeView : afterView }

    override func menu(for event: NSEvent) -> NSMenu? {
        let x = convert(event.locationInWindow, from: nil).x
        return menuForSide?(visibleSide ?? (x < splitX ? 0 : 1)) ?? super.menu(for: event)
    }

    private(set) var viewState = EpiczBeforeAfterView.fitted
    var splitPosition: CGFloat {
        get { divider.position }
        set {
            guard newValue.isFinite else { return }
            divider.position = min(max(newValue, 0), 1)
            updateReveal()
        }
    }
    var editedOpacity: CGFloat {
        get { afterViewport.alphaValue }
        set {
            guard newValue.isFinite else { return }
            let opacity = min(max(newValue, 0), 1)
            opacitySlider.doubleValue = Double(opacity)
            afterViewport.alphaValue = opacity
            afterViewport.isHidden = opacity == 0
        }
    }

    override convenience init(frame: NSRect = .zero) {
        self.init(frame: frame, showsOpacityBar: true)
    }

    init(frame: NSRect, showsOpacityBar: Bool) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true

        addSubview(beforeView)
        afterViewport.addSubview(afterView)
        addSubview(afterViewport)
        addSubview(divider)
        if showsOpacityBar { installOpacityBar() }
        divider.handleOnHoverOnly = !showsOpacityBar
        if !showsOpacityBar { beforeView.onImageFrameChange = { [weak self] in self?.updateReveal() } }

        connect(beforeView)
        connect(afterView)
        divider.onMove = { [weak self] position in self?.splitPosition = position }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setImages(before: CGImage, after: CGImage, beforeLogicalSize: CGSize? = nil,
                   afterLogicalSize: CGSize? = nil, resetToFit: Bool = true,
                   initialViewState: ZoomableImageView.ViewState? = nil) {
        let state = initialViewState ?? (resetToFit ? Self.fitted : viewState)
        isUpdatingViewport = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        beforeView.set(image: before, logicalSize: beforeLogicalSize, resetToFit: state.fit, isNew: resetToFit,
                       initialViewState: state.fit ? nil : state, manualFadeDuration: 0)
        afterView.set(image: after, logicalSize: afterLogicalSize, resetToFit: state.fit, isNew: resetToFit,
                      initialViewState: state.fit ? nil : state, manualFadeDuration: 0)
        CATransaction.commit()
        isUpdatingViewport = false
        applyViewState(state)
    }

    func setRendition(_ image: CGImage, in pane: ZoomableImageView, logicalSize: CGSize, draft: Bool) {
        let state = viewState
        isUpdatingViewport = true
        pane.set(image: image, logicalSize: logicalSize, resetToFit: state.fit, isNew: false, draft: draft)
        isUpdatingViewport = false
        applyViewState(state)
    }

    func applyViewState(_ state: ZoomableImageView.ViewState, animated: Bool = false) {
        guard state.zoom.isFinite, state.zoom > 0, state.center.x.isFinite, state.center.y.isFinite else { return }
        guard bounds.width > 1, bounds.height > 0 else {
            viewState = state
            return
        }
        let shared = state.fit ? Self.fitted : constrainedViewState(state)
        viewState = shared
        beforeView.applyViewState(shared, animated: animated)
        afterView.applyViewState(shared, animated: animated)
        onViewportChange?()
    }

    private func constrainedViewState(_ state: ZoomableImageView.ViewState) -> ZoomableImageView.ViewState {
        // A pending rendition contributes its constraints once it has pixels.
        let before = beforeView.currentImage != nil ? beforeView : nil
        let after = afterView.currentImage != nil ? afterView : nil
        guard let first = before ?? after else { return state }
        let second = before != nil ? after : nil
        let firstRange = first.viewStateZoomRange
        let secondRange = second?.viewStateZoomRange ?? firstRange
        let zoom = min(max(state.zoom, firstRange.lowerBound, secondRange.lowerBound),
                       firstRange.upperBound, secondRange.upperBound)
        let firstInsets = first.viewStateCenterInsets(at: zoom)
        let secondInsets = second?.viewStateCenterInsets(at: zoom) ?? firstInsets
        let minX = max(firstInsets.x, secondInsets.x)
        let minY = max(firstInsets.y, secondInsets.y)
        return .init(fit: false, zoom: zoom,
                     center: CGPoint(x: min(max(state.center.x, minX), 1 - minX),
                                     y: min(max(state.center.y, minY), 1 - minY)))
    }

    @discardableResult
    func focusImage() -> Bool {
        let visibleView = splitPosition == 0 && editedOpacity > 0 ? afterView : beforeView
        return window?.makeFirstResponder(visibleView) ?? false
    }

    override func layout() {
        super.layout()
        if beforeView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isUpdatingViewport = true
            beforeView.frame = bounds
            afterViewport.frame = bounds
            afterView.frame = afterViewport.bounds
            beforeView.layoutSubtreeIfNeeded()
            afterView.layoutSubtreeIfNeeded()
            isUpdatingViewport = false
            applyViewState(viewState)
            CATransaction.commit()
        }
        updateReveal()
    }

    private func connect(_ source: ZoomableImageView) {
        source.dragsWindowWhenFit = false
        source.viewStateUsesEffectiveFitScale = true
        source.onMouseDown = { [weak self, weak source] in
            if let source {
                self?.onActivateSide?(source === self?.beforeView ? 0 : 1)
                source.window?.makeFirstResponder(source)
            }
        }
        source.onViewChange = { [weak self] state, animated in
            guard let self, !self.isUpdatingViewport else { return }
            self.applyViewState(state, animated: animated)
        }
        source.onNavigate = { [weak self] direction in self?.onNavigate?(direction) }
        source.onFirst = { [weak self] in self?.onFirst?() }
        source.onLast = { [weak self] in self?.onLast?() }
        source.onKeyIntercept = { [weak source] event in
            if let target = event.window, target !== source?.window { return true }
            let action = Shortcuts.action(for: event)
            return action == .rotateCW || action == .rotateCCW
        }
    }

    private var comparisonRect: CGRect {
        guard divider.handleOnHoverOnly, beforeView.currentImage != nil else { return bounds }
        let visible = convert(beforeView.imageFrame, from: beforeView).intersection(bounds)
        return visible.isEmpty ? bounds : visible
    }

    private var splitX: CGFloat { comparisonRect.minX + comparisonRect.width * splitPosition }

    private func updateReveal() {
        let rect = comparisonRect
        let splitX = rect.minX + rect.width * splitPosition
        afterViewport.reveal(from: visibleSide == 1 ? 0 : splitX)
        let handleWidth = min(28, bounds.width)
        let handleLeft = min(max(splitX - handleWidth / 2, 0), bounds.width - handleWidth)
        divider.travel = rect.width
        divider.frame = CGRect(x: bounds.minX + handleLeft, y: rect.minY, width: handleWidth, height: rect.height)
        divider.lineX = splitX - handleLeft
    }

    private func installOpacityBar() {
        let opacityLabel = L10n.t("beforeAfter.opacity", "修图后透明度")
        opacitySlider.target = self
        opacitySlider.action = #selector(changeOpacity)
        opacitySlider.isContinuous = true
        opacitySlider.controlSize = .small
        opacitySlider.setAccessibilityLabel(opacityLabel)
        opacitySlider.toolTip = opacityLabel
        let preferredWidth = opacitySlider.widthAnchor.constraint(equalToConstant: 116)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true

        let before = NSTextField(labelWithString: L10n.t("beforeAfter.before", "修图前"))
        let after = NSTextField(labelWithString: L10n.t("beforeAfter.after", "修图后"))
        for label in [before, after] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
        }
        let row = NSStackView(views: [before, opacitySlider, after])
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let bar = NSVisualEffectView()
        bar.material = .hudWindow
        bar.blendingMode = .withinWindow
        bar.state = .active
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 10
        bar.layer?.masksToBounds = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(row)
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.centerXAnchor.constraint(equalTo: centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            bar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -5),
        ])
    }

    @objc private func changeOpacity() {
        editedOpacity = CGFloat(opacitySlider.doubleValue)
    }
}

private final class EpiczBeforeAfterViewport: NSView {
    private let revealMask = CALayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        revealMask.backgroundColor = NSColor.white.cgColor
        layer?.mask = revealMask
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reveal(from offset: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        revealMask.frame = CGRect(x: bounds.minX + offset, y: bounds.minY,
                                  width: bounds.width - offset, height: bounds.height)
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard revealMask.frame.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }
}

private final class EpiczBeforeAfterDivider: NSView {
    var handleOnHoverOnly = false
    var travel: CGFloat = 0
    private var hovering = false { didSet { needsDisplay = true } }
    var onMove: ((CGFloat) -> Void)?
    var position: CGFloat = 0.5 {
        didSet {
            guard position != oldValue else { return }
            setAccessibilityValue(NSNumber(value: Int((position * 100).rounded())))
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    var lineX: CGFloat = 0 { didSet { needsDisplay = true } }
    private var dragStart: (x: CGFloat, position: CGFloat)?

    init() {
        super.init(frame: .zero)
        let title = L10n.t("beforeAfter.split", "对比分割线")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(title)
        setAccessibilityMinValue(0)
        setAccessibilityMaxValue(100)
        setAccessibilityValue(50)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        dragStart = (event.locationInWindow.x, position)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, travel > 0 else { return }
        let offset = (event.locationInWindow.x - dragStart.x) / travel
        onMove?(dragStart.position + offset)
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard position < 1, let onMove else { return false }
        onMove(position + 0.05)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard position > 0, let onMove else { return false }
        onMove(position - 0.05)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.7).setFill()
        CGRect(x: lineX - 1.5, y: bounds.minY, width: 3, height: bounds.height).fill()
        NSColor.white.setFill()
        CGRect(x: lineX - 0.5, y: bounds.minY, width: 1, height: bounds.height).fill()

        guard !handleOnHoverOnly || hovering else { return }
        let handle = CGRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24)
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(ovalIn: handle).fill()
        NSColor.white.setStroke()
        let arrows = NSBezierPath()
        arrows.lineWidth = 1.25
        arrows.lineCapStyle = .round
        arrows.lineJoinStyle = .round
        for direction: CGFloat in [-1, 1] {
            let innerX = handle.midX + direction * 2
            arrows.move(to: CGPoint(x: innerX, y: handle.midY - 3))
            arrows.line(to: CGPoint(x: handle.midX + direction * 5, y: handle.midY))
            arrows.line(to: CGPoint(x: innerX, y: handle.midY + 3))
        }
        arrows.stroke()
    }
}
#endif
