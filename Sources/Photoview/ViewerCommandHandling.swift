import AppKit

@MainActor protocol ViewerCommandHandling: AnyObject {
    var isPeeking: Bool { get }
    var protectsEditDraft: Bool { get }
    func requestQuit(_ proceed: @escaping () -> Void)
    func applyRatingCommand(_ item: NSMenuItem)
}

extension ViewerViewController: ViewerCommandHandling {
    func requestQuit(_ proceed: @escaping () -> Void) {
        if !holdForWindowExit(proceed) { proceed() }
    }

    func applyRatingCommand(_ item: NSMenuItem) {
        if validateMenuItem(item) { setRatingMenu(item) }
    }
}

extension SystemPhotoLibraryViewController: ViewerCommandHandling {
    func applyRatingCommand(_ item: NSMenuItem) { setLibraryRatingMenu(item) }
}
