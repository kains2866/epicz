import AppKit

@MainActor enum ViewerInfoPanelCoordinator {
    static var infoPanelDocked: Bool {
        get { UserDefaults.standard.object(forKey: "infoPanelDocked") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "infoPanelDocked") }
    }
    /// 贴边后照片区至少留这么宽，窗口再窄就还是浮在照片上
    static let dockMinImageWidth: CGFloat = 360

    static func shouldDock(_ panel: InfoPanelView, width: CGFloat, obstructed: Bool) -> Bool {
        infoPanelDocked && !panel.isHidden && !obstructed && width - InfoPanelView.width >= dockMinImageWidth
    }
}
