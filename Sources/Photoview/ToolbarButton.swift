import AppKit

/// 工具条按钮（不抢第一响应者；悬停/按压有圆角高亮，仿系统 HUD 控件）
final class ToolbarButton: NSButton {
    private static let hoverColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
    private static let pressedColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { false }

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
        layer?.backgroundColor = Self.hoverColor
    }

    override func mouseExited(with event: NSEvent) {
        hideHelp()
        layer?.backgroundColor = nil
    }

    override func mouseDown(with event: NSEvent) {
        hideHelp()
        layer?.backgroundColor = Self.pressedColor
        super.mouseDown(with: event)
        layer?.backgroundColor = Self.hoverColor
    }
}
