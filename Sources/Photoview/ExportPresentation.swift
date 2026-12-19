import AppKit

/// One outstanding child per export accessory. A native save panel can host its
/// accessory in another process, so never try to attach another sheet to it.
final class ExportPresentation: NSObject {
    weak var savePanel: NSSavePanel?
    weak var host: NSWindow?
    var onChange: (() -> Void)?
    private(set) var editor: WatermarkEditor?
    private(set) var child: NSWindow?
    private var alert: NSAlert?
    private var reply: ((NSApplication.ModalResponse) -> Void)?
    private weak var parent: NSWindow?
    private weak var focus: NSResponder?
    private weak var origin: NSView?
    private var invalidated = false
    var busy: Bool { child != nil }

    #if DEBUG
    // Self-tests exercise accessory menus without attaching a system save panel.
    static weak var testOwner: NSWindow?
    #endif

    private func begin(_ window: NSWindow, from view: NSView) -> NSWindow? {
        guard !busy, !invalidated else { child?.makeKeyAndOrderFront(nil); return nil }
        var owner = savePanel ?? view.window
        #if DEBUG
        if owner?.isVisible != true, let test = Self.testOwner { owner = test }
        #endif
        guard let owner else { return nil }
        parent = owner
        origin = view
        focus = (view.window ?? owner).firstResponder
        child = window
        for parent in [owner, host ?? owner.sheetParent].compactMap({ $0 }) {
            NotificationCenter.default.addObserver(self, selector: #selector(invalidate), name: NSWindow.willCloseNotification, object: parent)
        }
        onChange?()
        return owner
    }

    private func showWindow(_ window: NSWindow, above owner: NSWindow) {
        if !(owner is NSSavePanel) { owner.addChildWindow(window, ordered: .above) }
        let frame = owner.frame
        let rect = NSRect(x: frame.midX - window.frame.width / 2, y: frame.midY - window.frame.height / 2,
                          width: window.frame.width, height: window.frame.height)
        window.setFrame(window.constrainFrameRect(rect, to: owner.screen), display: false)
        window.makeKeyAndOrderFront(nil)
    }

    func edit(from view: NSView, store: WatermarkStore, selection: UUID?, source: WatermarkEditor.PreviewSource?) {
        guard !busy else { child?.makeKeyAndOrderFront(nil); return }
        let editor = WatermarkEditor(store: store)
        guard let window = editor.window, let owner = begin(window, from: view) else { return }
        self.editor = editor
        editor.didClose = { [weak self, weak window] in
            guard let window else { return }
            self?.finish(window, response: .cancel)
        }
        editor.prepare(selecting: selection, source: source)
        showWindow(window, above: owner)
    }

    func choose(_ panel: NSOpenPanel, from view: NSView, completion: @escaping (URL) -> Void) {
        guard let owner = begin(panel, from: view) else { return }
        reply = { response in
            if response == .OK, let url = panel.url { completion(url) }
        }
        panel.beginSheetModal(for: owner) { [weak self] response in self?.finish(panel, response: response) }
    }

    func present(_ prompt: NSAlert, from view: NSView, completion: ((NSApplication.ModalResponse) -> Void)? = nil) {
        guard let owner = begin(prompt.window, from: view) else { return }
        alert = prompt
        reply = completion
        if owner is NSSavePanel {
            prompt.layout()
            for button in prompt.buttons {
                button.target = self
                button.action = #selector(answer(_:))
                if button.title == L10n.t("alert.cancel", "取消") { button.keyEquivalent = "\u{1b}" }
            }
            prompt.window.defaultButtonCell = prompt.buttons.first?.cell as? NSButtonCell
            showWindow(prompt.window, above: owner)
            if let input = prompt.accessoryView { prompt.window.makeFirstResponder(input) }
        } else {
            prompt.beginSheetModal(for: owner) { [weak self] response in self?.finish(prompt.window, response: response) }
        }
    }

    @objc private func answer(_ button: NSButton) {
        guard let alert, let index = alert.buttons.firstIndex(of: button) else { return }
        alert.window.orderOut(nil)
        finish(alert.window, response: .init(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    private func finish(_ window: NSWindow, response: NSApplication.ModalResponse) {
        // AppKit may still be detaching a sheet or delivering windowWillClose.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.invalidated, self.child === window else { return }
            let reply = self.reply
            let target = self.origin?.window ?? self.parent
            let focus = self.focus ?? self.origin
            self.reset()
            // A remote save panel's local accessory window need not be visible.
            if let target, target.isVisible || self.savePanel != nil, target.attachedSheet == nil {
                if NSApp.keyWindow == nil || NSApp.keyWindow === window { (self.savePanel ?? target).makeKey() }
                target.makeFirstResponder(focus)
            }
            reply?(response)
        }
    }

    private func reset() {
        NotificationCenter.default.removeObserver(self)
        if let child, child.parent === parent { parent?.removeChildWindow(child) }
        child = nil
        editor = nil
        alert = nil
        reply = nil
        if !invalidated { onChange?() }
    }

    @objc func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        if let editor { editor.window?.close() }
        else if let panel = child as? NSOpenPanel { panel.cancel(nil) }
        else if let child, let owner = child.sheetParent { owner.endSheet(child, returnCode: .cancel) }
        else { child?.orderOut(nil) }
        reset()
    }
}
