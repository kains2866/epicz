import AppKit

/// The folder viewer also appends its metadata and optional action below the message.
final class ViewerMessageHUD: NSVisualEffectView {
    let stack = NSStackView()
    let message = NSTextField(labelWithString: "")

    init() {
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

    func install(in view: NSView) {
        view.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            topAnchor.constraint(equalTo: view.topAnchor, constant: 44),
        ])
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
