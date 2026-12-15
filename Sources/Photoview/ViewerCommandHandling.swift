import AppKit

@MainActor protocol ViewerCommandHandling: AnyObject {
    var usesEditShortcuts: Bool { get }
    func performEditCommand(_ action: ShortcutAction)
    var isPeeking: Bool { get }
    var protectsEditDraft: Bool { get }
    func requestQuit(_ proceed: @escaping () -> Void)
    func applyRatingCommand(_ item: NSMenuItem)
}

extension ViewerViewController: ViewerCommandHandling {
    var usesEditShortcuts: Bool { isStraightening || imageView.hasPendingRotation || border != nil }

    func performEditCommand(_ action: ShortcutAction) {
        if action == .exportAs { exportAs(nil) }
        else if border != nil { saveBorder() }
        else { saveRotation(nil) }
    }

    func requestQuit(_ proceed: @escaping () -> Void) {
        if !holdForWindowExit(proceed) { proceed() }
    }

    func applyRatingCommand(_ item: NSMenuItem) {
        if validateMenuItem(item) { setRatingMenu(item) }
    }
}

extension SystemPhotoLibraryViewController: ViewerCommandHandling {
    var usesEditShortcuts: Bool { isEditingLibraryPhoto }

    func performEditCommand(_ action: ShortcutAction) {
        if action == .exportAs { exportAs(nil) } else { saveRotation(nil) }
    }

    func applyRatingCommand(_ item: NSMenuItem) { setLibraryRatingMenu(item) }
}
