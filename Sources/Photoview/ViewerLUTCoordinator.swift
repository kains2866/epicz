import AppKit

@MainActor final class ViewerLUTCoordinator {
    let preview = EpiczLUTRendering.Preview()
    var selection: EpiczLUTPanel.Selection?
    private(set) var panel: EpiczLUTPanel?

    func closeIfVisible() -> Bool {
        guard let panel, panel.window?.isVisible == true else { return false }
        panel.close()
        return true
    }

    func show(in parent: NSWindow, sender: Any?, configure: (EpiczLUTPanel) -> Void) {
        let panel = panel ?? EpiczLUTPanel()
        configure(panel)
        self.panel = panel
        panel.show(attachedTo: parent, sender: sender)
    }

    func reset() {
        preview.cancel()
        panel?.onChange = nil
        panel?.close()
        panel = nil
        selection = nil
    }
}
