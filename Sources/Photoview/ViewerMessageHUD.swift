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

    func install(in view: NSView) {
        view.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            topAnchor.constraint(equalTo: view.topAnchor, constant: 44),
        ])
    }
}

final class ViewerLUTPreviewHUD: ViewerMessageHUD {
    let closeButton: NSButton = LUTPreviewCloseButton(title: L10n.t("lut.preview.close", "关闭预览"), target: nil, action: nil)
    private let onClose: () -> Void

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
        stack.removeArrangedSubview(message)
        let actions = NSStackView(views: [message, close])
        actions.alignment = .centerY
        actions.spacing = 12
        stack.addArrangedSubview(actions)
        if showsSavedVersion {
            let saved = NSTextField(wrappingLabelWithString: L10n.t("lut.preview.photosSaved", "分享和拷贝使用已保存的版本。"))
            saved.font = .systemFont(ofSize: 12)
            saved.textColor = .secondaryLabelColor
            saved.preferredMaxLayoutWidth = 360
            stack.addArrangedSubview(saved)
            saved.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -stack.edgeInsets.right).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
        case .started(let interval): return L10n.f("msg.slideshowOnN", "幻灯片放映中 · 每张 %d 秒 · S 或退出全屏停止", interval)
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
