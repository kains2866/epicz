import AppKit

/// A child can describe its host in menus, but only the key viewer can execute viewer commands.
@MainActor struct ViewerCommandContext {
    let labels: NSViewController?
    let target: NSViewController?
    let textInput: Bool

    init(event: NSEvent? = nil) { self.init(key: NSApp.keyWindow, event: event) }

    init(key: NSWindow?, event: NSEvent? = nil) {
        var host = key
        while let parent = host?.sheetParent ?? host?.parent { host = parent }
        labels = host?.contentViewController
        textInput = key?.firstResponder is NSText || (key?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            || (key?.firstResponder as? ShortcutRecorder)?.isRecording == true
        guard let key, key === host, key.isVisible, !key.isMiniaturized, key.attachedSheet == nil,
              event?.window == nil || event?.window === key, labels is ViewerCommandHandling else { target = nil; return }
        target = labels
    }

    var folder: ViewerViewController? { target as? ViewerViewController }
    var photos: SystemPhotoLibraryViewController? { target as? SystemPhotoLibraryViewController }
    var reviewing: Bool { folder?.cleanup != nil || photos?.reviewView != nil }
    var browsing: Bool { target != nil && !reviewing && photos?.isEditingLibraryPhoto != true }
    // A separate Cleanup window can stay open while the key Photos viewer rates its own selection.
    var canRate: Bool { !textInput && (browsing || photos?.isEditingLibraryPhoto == false) }
    var canOpenWith: Bool { browsing && (target as? GalleryHost)?.gallery.active != true }
}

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
