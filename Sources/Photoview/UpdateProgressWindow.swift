import AppKit

/// Shared by the legacy DMG self-test and the signed Sparkle update session.
final class UpdateProgressWindow: NSWindow {
    // AppKit can keep drawing the indeterminate animation after switching modes.
    // Keep the byte progress independent from the connection/verification animation.
    private let bar = NSProgressIndicator()
    private let activity = NSProgressIndicator()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let version: String
    private var offersInstallation = false
    private var readyAt: TimeInterval = 0
    private var onCancel: (() -> Void)?
    private var onInstall: (() -> Void)?
    private var onResolve: (() -> Void)?
    private let resolve = NSButton(title: L10n.t("update.resolve", "前往处理"), target: nil, action: nil)
    private let recheck = NSButton(title: L10n.t("update.recheck", "重新检查"), target: nil, action: nil)
    private let cancel = NSButton(title: L10n.t("update.cancel", "取消"), target: nil, action: nil)
    private let install = NSButton(title: L10n.t("update.restart", "退出并更新"), target: nil, action: nil)

    init(version: String, onCancel: @escaping () -> Void) {
        self.version = version
        self.onCancel = onCancel
        super.init(contentRect: NSRect(x: 0, y: 0, width: 510, height: 186), styleMask: [.titled, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isReleasedWhenClosed = false
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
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
        let row = NSStackView(views: [NSView(), resolve, cancel, recheck, install])
        let stack = NSStackView(views: [heading, bar, activity, label, NSView(), row])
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
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
        ])
        cancel.identifier = .init("update.cancel")
        resolve.identifier = .init("update.resolve")
        resolve.target = self
        resolve.action = #selector(resolveClicked)
        resolve.isHidden = true
        recheck.identifier = .init("update.recheck")
        recheck.target = self
        recheck.action = #selector(installClicked)
        recheck.isHidden = true
        recheck.isEnabled = false
        cancel.target = self
        cancel.action = #selector(cancelClicked)
        cancel.keyEquivalent = "\u{1b}"
        install.identifier = .init("update.restart")
        install.target = self
        install.action = #selector(installClicked)
        install.isHidden = true
        setHeading(L10n.f("update.title", "正在更新到 Flipic %@", version))
        center()
    }

    private func setHeading(_ text: String) {
        title = text.contains(AppInfo.name) ? text : AppInfo.name + " · " + text
        heading.stringValue = title
        let controls = [cancel, install, resolve, recheck].filter { !$0.isHidden }
        let rowWidth = controls.reduce(CGFloat(0)) { $0 + $1.fittingSize.width + 12 }
        let width = max(510, rowWidth + 44)
        let textHeight = [heading, label].reduce(CGFloat(0)) { result, field in
            let size = NSSize(width: width - 44, height: .greatestFiniteMagnitude)
            return result + ceil(field.attributedStringValue.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }
        let height = min((screen ?? NSScreen.main)?.visibleFrame.height ?? 720, max(186, textHeight + 130))
        setContentSize(NSSize(width: width, height: height))
    }

    private func updateDefault() {
        install.keyEquivalent = offersInstallation && isKeyWindow && attachedSheet == nil && install.isEnabled ? "\r" : ""
    }

    override func becomeKey() { super.becomeKey(); updateDefault() }
    override func resignKey() { super.resignKey(); install.keyEquivalent = "" }

    override func sendEvent(_ event: NSEvent) {
        if offersInstallation, event.type == .leftMouseDown,
           event.clickCount > 1 || event.timestamp < readyAt { return }
        if event.type == .keyDown, [36, 76, 53].contains(event.keyCode), event.isARepeat { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown && [36, 76, 53].contains(event.keyCode) {
            if event.isARepeat { return true }
            guard isKeyWindow, attachedSheet == nil else { return false }
        }
        return super.performKeyEquivalent(with: event)
    }

    func show() { makeKeyAndOrderFront(nil) }
    func endDownload() { cancel.isEnabled = false; cancel.keyEquivalent = "" }

    func cancelling() {
        resetActions()
        install.isHidden = true
        cancel.isHidden = true
        status(L10n.t("update.cancelling", "正在取消…"))
        setHeading(label.stringValue)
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
        offersInstallation = false
        cancel.identifier = .init("update.cancel")
        install.keyEquivalent = ""
        cancel.keyEquivalent = ""
        onCancel = nil
        onInstall = nil
        onResolve = nil
        resolve.isHidden = true
        recheck.isEnabled = false
        recheck.isHidden = true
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
        cancel.keyEquivalent = "\u{1b}"
        cancel.isEnabled = true
        onCancel = { request(false) }
        install.title = L10n.t("update.quitAfterVerification", "取消更新并退出")
        install.identifier = .init("update.quitAfterVerification")
        install.isHidden = false
        install.isEnabled = true
        onInstall = { request(true) }
        setHeading(label.stringValue)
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
        cancel.keyEquivalent = quit ? "\u{1b}" : ""
        cancel.isHidden = !quit
        onCancel = { [weak self] in
            self?.cancel.isHidden = true
            stay()
        }
        setHeading(L10n.t("update.cancelling", "正在取消…"))
    }

    func ready(_ reply: @escaping (Bool) -> Void) {
        resetActions()
        cancel.title = L10n.t("update.cancel", "取消")
        cancel.keyEquivalent = "\u{1b}"
        install.identifier = .init("update.restart")
        install.title = L10n.t("update.restart", "退出并更新")
        showProgress(1)
        label.stringValue = L10n.t("update.ready", "新版已验证。退出后将安装更新并重新打开应用。")
        cancel.isEnabled = true
        install.isHidden = false
        install.isEnabled = true
        onCancel = { reply(false) }
        onInstall = { reply(true) }
        offersInstallation = true
        readyAt = ProcessInfo.processInfo.systemUptime
        setHeading(L10n.f("update.readyTitle", "更新 %@ 已就绪", version))
        makeKeyAndOrderFront(nil)
        updateDefault()
    }

    func blocked(_ reason: String, resolve action: (() -> Void)?, recheck: @escaping () -> Void, abandon: @escaping () -> Void) {
        resetActions()
        label.stringValue = reason
        resolve.isHidden = action == nil
        onResolve = action
        cancel.isEnabled = true
        onCancel = abandon
        cancel.keyEquivalent = "\u{1b}"
        install.isHidden = true
        self.recheck.isEnabled = true
        self.recheck.isHidden = false
        onInstall = recheck
        setHeading(L10n.f("update.waitingTitle", "正在等待 %@ 退出", AppInfo.name))
    }

    func installing(reason: String?, resolve action: (() -> Void)?, retry: (() -> Void)?, waiting: Bool = false) {
        resetActions()
        let scheduled = L10n.t("update.scheduled", "更新已安排，将在退出时安装。")
        let pending = waiting || retry != nil
        status(pending ? [scheduled, reason].compactMap { $0 }.joined(separator: "\n") : L10n.t("update.installing", "正在安装…"))
        resolve.isHidden = action == nil
        onResolve = action
        cancel.isHidden = !pending
        cancel.identifier = .init("update.hide")
        cancel.title = L10n.t("update.hide", "收起")
        cancel.isEnabled = pending
        cancel.keyEquivalent = ""
        install.title = L10n.t("photoLibrary.retry", "重试")
        install.isHidden = !pending
        install.isEnabled = retry != nil
        onInstall = retry
        setHeading(pending ? L10n.f("update.waitingTitle", "正在等待 %@ 退出", AppInfo.name) : label.stringValue)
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
        setHeading(L10n.t("update.failedTitle", "没能自动更新"))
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
