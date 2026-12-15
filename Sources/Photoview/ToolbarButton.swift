import AppKit

/// 工具条按钮，支持键盘聚焦及悬停/按压高亮。
final class ToolbarButton: NSButton {
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { isEnabled && !refusesFirstResponder }

    override func keyDown(with event: NSEvent) {
        if isEnabled, [36, 49, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat { performClick(nil) }
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }

    /// NSButton 会为内容生成必需优先级的宽高约束，顶掉外部尺寸约束——设置完图标后调用
    func stripInternalSizeConstraints() {
        for c in constraints where c.firstAttribute == .width || c.firstAttribute == .height {
            c.isActive = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    var hoverTip: (() -> String)?
    var hoverHelp: (() -> ContextHelp)?
    private var pendingHelp: Task<Void, Never>?
    private var helpPopover: NSPopover?

    private func hideHelp() {
        pendingHelp?.cancel()
        pendingHelp = nil
        helpPopover?.close()
        helpPopover = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { hideHelp() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        if let hoverTip { toolTip = hoverTip() }
        if let hoverHelp {
            hideHelp()
            pendingHelp = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled, let self, let window = self.window, window.isKeyWindow,
                      !self.isHiddenOrHasHiddenAncestor, self.visibleRect.contains(self.convert(window.mouseLocationOutsideOfEventStream, from: nil)) else { return }
                let lines = hoverHelp().lines
                guard !lines.isEmpty else { return }
                let controller = NSViewController()
                controller.view = HelpLayoutManager.menuView(lines)
                let popover = NSPopover()
                popover.animates = false
                popover.behavior = .transient
                popover.contentViewController = controller
                self.helpPopover = popover
                popover.show(relativeTo: self.bounds, of: self, preferredEdge: .minY)
            }
        }
        Theme.paint(self, background: Theme.overlay(0.09))
    }

    override func mouseExited(with event: NSEvent) {
        hideHelp()
        Theme.paint(self, background: .clear)
    }

    override func mouseDown(with event: NSEvent) {
        hideHelp()
        Theme.paint(self, background: Theme.overlay(0.18))
        super.mouseDown(with: event)
        let inside = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        Theme.paint(self, background: inside ? Theme.overlay(0.09) : .clear)
    }
}
