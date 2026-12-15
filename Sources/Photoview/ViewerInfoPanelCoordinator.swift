import AppKit

@MainActor final class ViewerInfoPanelCoordinator {
    var floating: [NSLayoutConstraint] = []
    var docked: [NSLayoutConstraint] = []
    private(set) var isDocked = false

    func update(_ panel: InfoPanelView, width: CGFloat, obstructed: Bool, trailing: NSLayoutConstraint) {
        let next = Self.infoPanelDocked && !panel.isHidden && !obstructed && width - InfoPanelView.width >= Self.dockMinImageWidth
        guard next != isDocked else { return }
        isDocked = next
        NSLayoutConstraint.deactivate(next ? floating : docked)
        NSLayoutConstraint.activate(next ? docked : floating)
        trailing.constant = next ? -InfoPanelView.width : 0
        panel.docked = next
    }

    static var infoPanelDocked: Bool {
        get { UserDefaults.standard.object(forKey: "infoPanelDocked") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "infoPanelDocked") }
    }
    /// 贴边后照片区至少留这么宽，窗口再窄就还是浮在照片上
    static let dockMinImageWidth: CGFloat = 360

}
