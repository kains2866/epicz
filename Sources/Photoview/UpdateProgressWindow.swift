import AppKit

/// Shared by the legacy DMG self-test and the signed Sparkle update session.
final class UpdateProgressWindow: NSWindow {
    // AppKit can keep drawing the indeterminate animation after switching modes.
    // Keep the byte progress independent from the connection/verification animation.
    private let bar = NSProgressIndicator()
    private let activity = NSProgressIndicator()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var onCancel: (() -> Void)?
    private var onInstall: (() -> Void)?
    private let cancel = NSButton(title: L10n.t("update.cancel", "取消"), target: nil, action: nil)
    private let install = NSButton(title: L10n.t("update.restart", "退出并更新"), target: nil, action: nil)

    init(version: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(contentRect: NSRect(x: 0, y: 0, width: 424, height: 164), styleMask: [.titled, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isReleasedWhenClosed = false
        let title = NSTextField(labelWithString: L10n.f("update.title", "正在更新到 Flipic %@", version))
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.isHidden = true
        activity.style = .bar
        activity.isIndeterminate = true
        activity.startAnimation(nil)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.stringValue = L10n.t("update.starting", "正在连接…")
        let row = NSStackView(views: [NSView(), cancel, install])
        let stack = NSStackView(views: [title, bar, activity, label, NSView(), row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 22, bottom: 16, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView = NSView()
        contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView!.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            activity.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
        ])
        cancel.identifier = .init("update.cancel")
        cancel.target = self
        cancel.action = #selector(cancelClicked)
        cancel.keyEquivalent = "\u{1b}"
        install.identifier = .init("update.restart")
        install.target = self
        install.action = #selector(installClicked)
        install.isHidden = true
        center()
    }

    func show() { makeKeyAndOrderFront(nil) }
    func endDownload() { cancel.isEnabled = false }

    @objc private func cancelClicked() {
        let action = onCancel
        resetActions()
        action?()
    }

    @objc private func installClicked() {
        let action = onInstall
        resetActions()
        action?()
    }

    private func resetActions() {
        onCancel = nil
        onInstall = nil
        install.isEnabled = false
        cancel.isEnabled = false
    }

    override func close() {
        resetActions()
        super.close()
    }

    func ready(_ reply: @escaping (Bool) -> Void) {
        showProgress(1)
        label.stringValue = L10n.t("update.ready", "新版已验证。退出后将安装更新并重新打开应用。")
        cancel.isEnabled = true
        install.isHidden = false
        install.isEnabled = true
        onCancel = { reply(false) }
        onInstall = { reply(true) }
        makeKeyAndOrderFront(nil)
    }

    func installing(retry: (() -> Void)?) {
        status(L10n.t("update.installing", "正在安装…"))
        cancel.isHidden = true
        install.isHidden = retry == nil
        install.isEnabled = retry != nil
        onInstall = { [weak self] in
            retry?()
            self?.installing(retry: retry)
        }
    }

    func progress(done: Int64, total: Int64) {
        guard total > 0 else { return }
        showProgress(min(Double(done) / Double(total), 1))
        let f = ByteCountFormatter()
        f.countStyle = .file
        label.stringValue = L10n.f("update.downloading", "正在下载 %@ / %@", f.string(fromByteCount: done), f.string(fromByteCount: total))
    }

    private func showProgress(_ fraction: Double) {
        if !activity.isHidden {
            activity.stopAnimation(nil)
            activity.isHidden = true
            bar.isHidden = false
        }
        bar.doubleValue = fraction
    }

    func status(_ text: String) {
        bar.isHidden = true
        activity.isHidden = false
        activity.startAnimation(nil)
        label.stringValue = text
    }
}
