import AppKit

/// A worker can finish before presentation, while the sheet is animating, or after
/// cancellation. Only the worker releases the write barrier. Only this sheet may end.
final class BatchExportProgress: NSObject {
    let cancelled = AtomicFlag()
    private let host: NSWindow
    private let alert = NSAlert()
    private let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 14))
    private let title: (Int) -> String
    private var pending: DispatchWorkItem?
    private var presented = false
    private var dismissing = false
    private var closed = false
    private var finished = false
    private var completion: (() -> Void)?

    init(in window: NSWindow, count: Int, exported: Bool) {
        host = window
        title = { done in
            exported ? L10n.f("exp.batch.progress", "正在导出 %1$d / %2$d", done, count)
                : L10n.f("bc.progress", "正在转换 %1$d / %2$d", done, count)
        }
        super.init()
        bar.isIndeterminate = false
        bar.maxValue = Double(count)
        alert.messageText = title(0)
        alert.informativeText = " "
        alert.accessoryView = bar
        let button = alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        button.keyEquivalent = "\u{1b}"
        button.target = self
        button.action = #selector(cancel)
        NotificationCenter.default.addObserver(self, selector: #selector(hostClosed), name: NSWindow.willCloseNotification, object: host)
        let show = DispatchWorkItem { [weak self] in self?.present() }
        pending = show
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: show)
    }

    private func present() {
        guard !finished, !closed, host.isVisible, host.sheets.isEmpty else { return }
        presented = true
        alert.layout()
        // No entrance animation to interrupt when the worker finishes at the delay boundary.
        alert.window.animationBehavior = .none
        host.beginSheet(alert.window) { [self] response in
            if response != .OK { cancelled.set() }
            presented = false
            DispatchQueue.main.async { self.completeIfReady() }
        }
    }

    @objc private func hostClosed() {
        closed = true
        cancel()
    }

    @objc private func cancel() {
        cancelled.set()
        pending?.cancel()
        dismiss()
    }

    private func dismiss() {
        guard presented, !dismissing, host.sheets.contains(alert.window) else { return }
        dismissing = true
        host.endSheet(alert.window, returnCode: cancelled.isSet ? .cancel : .OK)
    }

    func update(_ done: Int) {
        guard !finished, !cancelled.isSet else { return }
        bar.doubleValue = Double(done)
        alert.messageText = title(done)
    }

    func finish(_ completion: @escaping () -> Void) {
        finished = true
        pending?.cancel()
        self.completion = completion
        if presented { dismiss() } else { completeIfReady() }
    }

    private func completeIfReady() {
        guard finished, !presented, let completion else { return }
        self.completion = nil
        completion()
    }

    var canShowSummary: Bool { !closed && host.isVisible && host.sheets.isEmpty }
}
