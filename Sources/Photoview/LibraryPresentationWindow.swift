import AppKit

/// AppKit can finish animating after the library controller has been replaced by a folder.
/// Keep the normal frame and a pending fullscreen exit with the host window.
@MainActor
final class LibraryPresentationWindow: NSObject {
    private weak var window: NSWindow?
    weak var viewer: SystemPhotoLibraryViewController? {
        didSet {
            if oldValue !== viewer {
                normalFrame = nil
                binding = UUID()
            }
        }
    }
    private var binding = UUID()
    private var entryBinding: UUID?
    private var transitionID = UUID()
    private(set) var entering = false
    private var ownsFullScreen = false
    private var exitRequested = false
    private(set) var exiting = false
    private var retriedExit = false
    private struct Restoration {
        weak var owner: SystemPhotoLibraryViewController?
        let transitionID: UUID
        let frame: NSRect
    }
    private var normalFrame: Restoration?

    private var currentViewer: SystemPhotoLibraryViewController? {
        guard entryBinding == nil || entryBinding == binding,
              window?.contentViewController === viewer else { return nil }
        return viewer
    }

    init(_ window: NSWindow) {
        self.window = window
        super.init()
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                     NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(transition(_:)), name: name, object: window)
        }
    }

    func startSlideshow() {
        guard let window, window.isVisible else { return }
        exitRequested = false
        retriedExit = false
        guard !entering, !exiting, !window.styleMask.contains(.fullScreen) else { return }
        ownsFullScreen = true
        window.toggleFullScreen(nil)
    }

    func stopSlideshow() {
        guard ownsFullScreen, let window else { return }
        exitRequested = true
        if !entering && !exiting && window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
    }

    func failedToExit() {
        exiting = false
        guard ownsFullScreen, exitRequested, !retriedExit else { return }
        retriedExit = true
        scheduleExit()
    }

    private func scheduleExit() {
        // The host owes the exit even if it now displays another source.
        DispatchQueue.main.async { [weak self, transitionID] in
            guard let self, self.transitionID == transitionID, self.exitRequested else { return }
            self.stopSlideshow()
        }
    }

    func restore(_ frame: NSRect) {
        guard let owner = currentViewer else { return }
        if entering { normalFrame = Restoration(owner: owner, transitionID: transitionID, frame: frame) }
        else { window?.setFrame(frame, display: true) }
    }

    func failedToEnter() {
        entering = false
        ownsFullScreen = false
        exitRequested = false
        let owner = currentViewer
        restoreNormalFrame()
        owner?.stopSlideshow()
    }

    private func restoreNormalFrame() {
        let pending = normalFrame
        normalFrame = nil
        let owner = currentViewer
        entryBinding = nil
        guard let pending, let owner, pending.owner === owner, pending.transitionID == transitionID else { return }
        window?.setFrame(pending.frame, display: true)
    }

    @objc private func transition(_ notification: Notification) {
        switch notification.name {
        case NSWindow.willEnterFullScreenNotification:
            transitionID = UUID()
            entryBinding = binding
            normalFrame = nil
            entering = true
            currentViewer?.finishTemporaryPreview()
        case NSWindow.didEnterFullScreenNotification:
            entering = false
            // AppKit still owns the animation while delivering didEnter. An immediate
            // toggle can be dropped without an exit notification.
            if exitRequested { scheduleExit() }
        case NSWindow.willExitFullScreenNotification:
            exiting = true
            currentViewer?.stopSlideshow()
        case NSWindow.didExitFullScreenNotification:
            entering = false
            ownsFullScreen = false
            exiting = false
            exitRequested = false
            restoreNormalFrame()
        default: break
        }
    }
}
