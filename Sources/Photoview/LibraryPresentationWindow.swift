import AppKit

/// AppKit can finish animating after the library controller has been replaced by a folder.
/// Keep the normal frame and a pending fullscreen exit with the host window.
@MainActor
final class LibraryPresentationWindow: NSObject {
    private weak var window: NSWindow?
    weak var viewer: SystemPhotoLibraryViewController?
    private(set) var entering = false
    private var ownsFullScreen = false
    private var exitRequested = false
    private(set) var exiting = false
    private var retriedExit = false
    private var normalFrame: NSRect?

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
        DispatchQueue.main.async { [weak self] in
            if self?.exitRequested == true { self?.stopSlideshow() }
        }
    }

    func restore(_ frame: NSRect) {
        if entering { normalFrame = frame } else { window?.setFrame(frame, display: true) }
    }

    func failedToEnter() {
        entering = false
        ownsFullScreen = false
        exitRequested = false
        restoreNormalFrame()
        viewer?.stopSlideshow()
    }

    private func restoreNormalFrame() {
        if let normalFrame { window?.setFrame(normalFrame, display: true) }
        normalFrame = nil
    }

    @objc private func transition(_ notification: Notification) {
        switch notification.name {
        case NSWindow.willEnterFullScreenNotification:
            entering = true
            viewer?.finishTemporaryPreview()
        case NSWindow.didEnterFullScreenNotification:
            entering = false
            // AppKit still owns the animation while delivering didEnter. An immediate
            // toggle can be dropped without an exit notification.
            if exitRequested {
                DispatchQueue.main.async { [weak self] in
                    if self?.exitRequested == true { self?.stopSlideshow() }
                }
            }
        case NSWindow.willExitFullScreenNotification:
            exiting = true
            viewer?.stopSlideshow()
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
