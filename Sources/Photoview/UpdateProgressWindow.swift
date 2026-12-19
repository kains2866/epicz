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
    private var onResolve: (() -> Void)?
    private let resolve = NSButton(title: L10n.t("update.resolve", "前往处理"), target: nil, action: nil)
    private let cancel = NSButton(title: L10n.t("update.cancel", "取消"), target: nil, action: nil)
    private let install = NSButton(title: L10n.t("update.restart", "退出并更新"), target: nil, action: nil)

    init(version: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(contentRect: NSRect(x: 0, y: 0, width: 510, height: 186), styleMask: [.titled, .fullSizeContentView],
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
        let row = NSStackView(views: [NSView(), resolve, cancel, install])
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
        resolve.identifier = .init("update.resolve")
        resolve.target = self
        resolve.action = #selector(resolveClicked)
        resolve.isHidden = true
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

    func cancelling() {
        resetActions()
        install.isHidden = true
        cancel.isHidden = true
        status(L10n.t("update.cancelling", "正在取消…"))
        NSAccessibility.post(element: label, notification: .valueChanged)
    }

    @objc private func resolveClicked() { onResolve?() }

    @objc private func cancelClicked() {
        if cancel.identifier?.rawValue == "update.hide" { orderOut(nil); return }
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
        onResolve = nil
        resolve.isHidden = true
        install.isEnabled = false
        cancel.isEnabled = false
    }

    override func close() {
        resetActions()
        super.close()
    }

    func verifying(_ request: @escaping (Bool) -> Void) {
        resetActions()
        status(L10n.t("update.verifying", "正在验证更新…"))
        cancel.title = L10n.t("update.afterVerification", "验证后取消")
        cancel.isEnabled = true
        onCancel = { request(false) }
        install.title = L10n.t("update.quitAfterVerification", "取消更新并退出")
        install.identifier = .init("update.quitAfterVerification")
        install.isHidden = false
        install.isEnabled = true
        onInstall = { request(true) }
    }

    func verificationProgress(_ fraction: Double) {
        guard fraction.isFinite && (0...1).contains(fraction) else { return }
        showProgress(fraction)
    }

    func verificationCancelled(quit: Bool, stay: @escaping () -> Void) {
        status(L10n.t("update.deferred", "需要先完成验证，随后将取消更新。"))
        install.isHidden = true
        cancel.title = L10n.t("update.stay", "留在应用中")
        cancel.isEnabled = quit
        cancel.isHidden = !quit
        onCancel = { [weak self] in
            self?.cancel.isHidden = true
            stay()
        }
    }

    func ready(_ reply: @escaping (Bool) -> Void) {
        resetActions()
        cancel.title = L10n.t("update.cancel", "取消")
        install.identifier = .init("update.restart")
        install.title = L10n.t("update.restart", "退出并更新")
        showProgress(1)
        label.stringValue = L10n.t("update.ready", "新版已验证。退出后将安装更新并重新打开应用。")
        cancel.isEnabled = true
        install.isHidden = false
        install.isEnabled = true
        onCancel = { reply(false) }
        onInstall = { reply(true) }
        makeKeyAndOrderFront(nil)
    }

    func blocked(_ reason: String, resolve action: (() -> Void)?, recheck: @escaping () -> Void, abandon: @escaping () -> Void) {
        resetActions()
        label.stringValue = reason
        resolve.isHidden = action == nil
        onResolve = action
        cancel.isEnabled = true
        onCancel = abandon
        install.isEnabled = true
        install.title = L10n.t("update.recheck", "重新检查")
        onInstall = recheck
    }

    func installing(reason: String?, resolve action: (() -> Void)?, retry: (() -> Void)?) {
        resetActions()
        let scheduled = L10n.t("update.scheduled", "更新已安排，将在退出时安装。")
        status(retry == nil ? L10n.t("update.installing", "正在安装…") : [scheduled, reason].compactMap { $0 }.joined(separator: "\n"))
        resolve.isHidden = action == nil
        onResolve = action
        cancel.isHidden = retry == nil
        cancel.identifier = .init("update.hide")
        cancel.title = L10n.t("update.hide", "收起")
        cancel.isEnabled = retry != nil
        cancel.keyEquivalent = ""
        install.title = L10n.t("photoLibrary.retry", "重试")
        install.isHidden = retry == nil
        install.isEnabled = retry != nil
        onInstall = retry
    }

    func failed(_ message: String, dismiss: @escaping () -> Void, open: @escaping () -> Bool) {
        resetActions()
        activity.stopAnimation(nil)
        activity.isHidden = true
        bar.isHidden = true
        label.isSelectable = true
        label.stringValue = message
        cancel.title = L10n.t("alert.close", "关闭")
        cancel.identifier = .init("update.dismiss")
        cancel.keyEquivalent = "\u{1b}"
        cancel.isHidden = false
        cancel.isEnabled = true
        onCancel = dismiss
        install.title = L10n.t("update.useBrowser", "用浏览器下载")
        install.identifier = .init("update.browser")
        install.isHidden = false
        install.isEnabled = true
        onInstall = { [weak self] in
            if open() { dismiss() }
            else { self?.failed(L10n.t("update.browserFailed", "无法打开浏览器。请重试或关闭此窗口。"), dismiss: dismiss, open: open) }
        }
        makeKeyAndOrderFront(nil)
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
