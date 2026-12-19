import AppKit

/// The folder viewer also appends its metadata and optional action below the message.
class ViewerMessageHUD: NSVisualEffectView {
    let stack = NSStackView()
    let message = NSTextField(labelWithString: "")
    private let interactive: Bool

    init(interactive: Bool = true) {
        self.interactive = interactive
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 13, bottom: 9, right: 13)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        message.font = .systemFont(ofSize: 13, weight: .semibold)
        message.textColor = .labelColor
        message.lineBreakMode = .byTruncatingMiddle
        message.maximumNumberOfLines = 1
        message.cell?.truncatesLastVisibleLine = true
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(message)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    func showPauseIndicator(in host: NSView) {
        if superview == nil {
            identifier = NSUserInterfaceItemIdentifier("slideshow.paused")
            host.addSubview(self)
            NSLayoutConstraint.activate([
                centerXAnchor.constraint(equalTo: host.centerXAnchor),
                topAnchor.constraint(equalTo: host.topAnchor, constant: 48),
                widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -24),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
        }
        let text = SlideshowHint.paused.text
        message.stringValue = text
        setAccessibilityLabel(text)
        isHidden = false
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    @discardableResult
    func install(in view: NSView) -> NSLayoutConstraint {
        view.addSubview(self)
        let top = topAnchor.constraint(equalTo: view.topAnchor, constant: 44)
        NSLayoutConstraint.activate([leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12), top])
        return top
    }
}

final class ViewerLUTPreviewHUD: ViewerMessageHUD {
    let closeButton: NSButton = LUTPreviewCloseButton(title: L10n.t("lut.preview.close", "关闭预览"), target: nil, action: nil)
    private let onClose: () -> Void
    private let actions = NSStackView()
    private var savedVersion: NSTextField?
    private var actionWidth: CGFloat = 0
    private lazy var peekCloseSize = [closeButton.widthAnchor.constraint(equalToConstant: 24),
                                      closeButton.heightAnchor.constraint(equalToConstant: 24)]

    var usesPhotosPeekLayout = false {
        didSet {
            guard usesPhotosPeekLayout != oldValue, let savedVersion else { return }
            let close = closeButton
            if usesPhotosPeekLayout {
                // A short canvas cannot hold the full sentence beside a titled button.
                savedVersion.stringValue = L10n.t("lut.preview.photosSavedCompact", "分享和拷贝均使用已存版本。")
                message.stringValue = L10n.t("lut.preview.titleCompact", "LUT 预览")
                close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: close.title)
                close.imagePosition = .imageOnly
                close.isBordered = false
                close.toolTip = close.title
                NSLayoutConstraint.activate(peekCloseSize)
            } else {
                savedVersion.stringValue = L10n.t("lut.preview.photosSaved", "分享和拷贝使用已保存的版本。")
                message.stringValue = L10n.t("lut.preview.title", "LUT 预览")
                close.imagePosition = .noImage
                close.image = nil
                close.isBordered = true
                close.toolTip = nil
                NSLayoutConstraint.deactivate(peekCloseSize)
            }
            needsLayout = true
        }
    }

    init(showsSavedVersion: Bool, onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
        identifier = NSUserInterfaceItemIdentifier("viewer.lutPreview")
        message.stringValue = L10n.t("lut.preview.title", "LUT 预览")
        let close = closeButton
        close.target = self
        close.action = #selector(closePreview)
        close.controlSize = .small
        close.bezelStyle = .rounded
        close.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        close.setAccessibilityLabel(close.title)
        stack.removeArrangedSubview(message)
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 12
        actions.addArrangedSubview(message)
        actions.addArrangedSubview(close)
        stack.addArrangedSubview(actions)
        actionWidth = ceil(message.intrinsicContentSize.width + close.intrinsicContentSize.width + actions.spacing)
        var preferredWidth = actionWidth
        if showsSavedVersion {
            let saved = NSTextField(wrappingLabelWithString: L10n.t("lut.preview.photosSaved", "分享和拷贝使用已保存的版本。"))
            saved.font = .systemFont(ofSize: 12)
            saved.textColor = .secondaryLabelColor
            saved.maximumNumberOfLines = 0
            saved.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            saved.setContentCompressionResistancePriority(.required, for: .vertical)
            stack.addArrangedSubview(saved)
            savedVersion = saved
            let naturalWidth = saved.cell?.cellSize.width ?? 0
            preferredWidth = max(preferredWidth, min(360, ceil(naturalWidth)))
        }
        let width = widthAnchor.constraint(equalToConstant: preferredWidth + stack.edgeInsets.left + stack.edgeInsets.right)
        width.priority = .dragThatCannotResizeWindow
        width.isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let stacked = !usesPhotosPeekLayout && bounds.width < actionWidth + 26
        let orientation: NSUserInterfaceLayoutOrientation = stacked ? .vertical : .horizontal
        let inset: CGFloat = stacked || usesPhotosPeekLayout ? 6 : 13
        let verticalInset: CGFloat = usesPhotosPeekLayout ? 5 : 9
        let actionSpacing: CGFloat = usesPhotosPeekLayout ? 4 : (stacked ? 5 : 12)
        let bezel: NSButton.BezelStyle = stacked ? .inline : .rounded
        if actions.orientation != orientation {
            actions.orientation = orientation
            actions.alignment = stacked ? .leading : .centerY
        }
        if actions.spacing != actionSpacing { actions.spacing = actionSpacing }
        if !usesPhotosPeekLayout, closeButton.bezelStyle != bezel { closeButton.bezelStyle = bezel }
        if stack.edgeInsets.left != inset || stack.edgeInsets.top != verticalInset {
            stack.edgeInsets = NSEdgeInsets(top: verticalInset, left: inset, bottom: verticalInset, right: inset)
        }
        let stackSpacing: CGFloat = usesPhotosPeekLayout ? 4 : 5
        if stack.spacing != stackSpacing { stack.spacing = stackSpacing }
        if let savedVersion {
            let width = max(1, floor(bounds.width - 2 * inset))
            if savedVersion.preferredMaxLayoutWidth != width {
                savedVersion.preferredMaxLayoutWidth = width
                savedVersion.invalidateIntrinsicContentSize()
            }
        }
    }

    @objc private func closePreview() { onClose() }
}

private final class LUTPreviewCloseButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode), event.modifierFlags.intersection(KeyCombo.relevantMods).isEmpty,
           acceptsFirstResponder {
            if !event.isARepeat { performClick(nil) }
        } else {
            super.keyDown(with: event)
        }
    }
}

final class ViewerRatingBadge: NSVisualEffectView {
    let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.textColor = ViewerViewController.starColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showRating(_ stars: Int, visible: Bool) {
        label.stringValue = String(repeating: "★", count: stars)
        isHidden = stars == 0 || !visible
    }
}

enum ViewerPagingHint {
    case boundary(forward: Bool, picked: Bool)
    case pickedPosition(Int, of: Int)

    var text: String {
        switch self {
        case .boundary(forward: true, picked: false): return L10n.t("msg.atLast", "已是最后一张")
        case .boundary(forward: false, picked: false): return L10n.t("msg.atFirst", "已是第一张")
        case .boundary(forward: true, picked: true): return L10n.t("msg.atLastPicked", "已是选中的最后一张")
        case .boundary(forward: false, picked: true): return L10n.t("msg.atFirstPicked", "已是选中的第一张")
        case .pickedPosition(let position, let total): return L10n.f("msg.pickedPos", "选中的第 %1$d / %2$d 张", position, total)
        }
    }

    var duration: TimeInterval {
        switch self {
        case .boundary: return 1
        case .pickedPosition: return 0.8
        }
    }
}

enum SlideshowHint {
    case started(Int), paused, resumed, stopped

    var text: String {
        switch self {
        case .started(let interval):
            let stop = Shortcuts.combo(for: .slideshow)?.display ?? "Esc"
            return L10n.f("msg.slideshowOnN", "幻灯片放映中 · 每张 %d 秒 · %@ 或退出全屏停止", interval, stop)
        case .paused: return L10n.t("msg.slidePaused", "已暂停 · 点一下继续")
        case .resumed: return L10n.t("msg.slideResumed", "继续播放")
        case .stopped: return L10n.t("msg.slideshowOff", "已停止幻灯片放映")
        }
    }

    var duration: TimeInterval {
        switch self {
        case .started: return 3
        case .paused: return 2.5
        case .resumed, .stopped: return 2
        }
    }
}
