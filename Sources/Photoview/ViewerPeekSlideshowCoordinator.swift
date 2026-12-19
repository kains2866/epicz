import AppKit

@MainActor final class ViewerPeekSlideshowCoordinator {
    private enum State { case stopped, playing, paused, trackingMenu }
    private var state = State.stopped
    private var timer: Timer?
    var active: Bool { state != .stopped }
    var playing: Bool { state == .playing }
    var paused: Bool { state == .paused }
    var heldByMenu: Bool { state == .trackingMenu }
    let pauseIndicator = ViewerMessageHUD(interactive: false)

    static func isPauseKey(_ event: NSEvent) -> Bool {
        [36, 49, 76].contains(event.keyCode) && event.modifierFlags.intersection(KeyCombo.relevantMods).isEmpty
    }

    static func canTogglePause(_ event: NSEvent, in canvas: NSView) -> Bool {
        !event.isARepeat && canvas.window?.attachedSheet == nil && !(canvas.window?.firstResponder is NSText)
    }

    private func suspend(_ next: State) {
        timer?.invalidate()
        timer = nil
        state = next
        if !paused { pauseIndicator.isHidden = true }
    }

    func stop() { suspend(.stopped) }
    func pause() { if active { suspend(.paused) } }
    func holdForMenu() { if playing { suspend(.trackingMenu) } }

    func play(interval: Int, advance: @escaping () -> Void) {
        suspend(.playing)
        let next = Timer(timeInterval: TimeInterval(interval), repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard self?.timer === timer else { timer.invalidate(); return }
                advance()
            }
        }
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    static let intervals = [1, 2, 3, 5, 10]
    static let intervalKey = "slideshowInterval"

    static func interval(in preferences: UserDefaults) -> Int {
        let value = preferences.integer(forKey: intervalKey)
        return intervals.contains(value) ? value : 3
    }

    static func fitPreviewWindow(_ window: NSWindow, pixels px: CGSize, anchor: NSRect, screen: NSScreen, animate: Bool) {
        let visible = screen.visibleFrame
        let chrome = window.frameRect(forContentRect: .zero).size
        guard let sizing = PreviewSizing(pixels: px, scale: screen.backingScaleFactor, visible: visible.size, chrome: chrome) else { return }
        window.minSize = sizing.minimum
        var frame = NSRect(origin: .zero, size: sizing.fitted)
        frame.origin = CGPoint(x: anchor.midX - frame.width / 2, y: anchor.midY - frame.height / 2)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: animate)
    }

    /// All sizes are outer frames. The long-edge floor applies to the photo area alone.
    struct PreviewSizing {
        let minimum: NSSize
        let fitted: NSSize
        private let maximum: NSSize
        private let chrome: NSSize
        private let ratio: CGFloat

        init?(pixels: CGSize, scale: CGFloat, visible: NSSize, chrome: NSSize) {
            guard pixels.width > 0, pixels.height > 0, pixels.width.isFinite, pixels.height.isFinite,
                  scale > 0, visible.width > chrome.width, visible.height > chrome.height else { return nil }
            let available = NSSize(width: visible.width - chrome.width, height: visible.height - chrome.height)
            let limit = min(available.width / pixels.width, available.height / pixels.height)
            let floor = min(limit, 360 / max(pixels.width, pixels.height))
            func frame(_ factor: CGFloat) -> NSSize {
                NSSize(width: min(visible.width, pixels.width * factor + chrome.width),
                       height: min(visible.height, pixels.height * factor + chrome.height))
            }
            minimum = frame(floor)
            maximum = frame(limit)
            fitted = frame(max(floor, min(1 / scale, 0.9 * limit)))
            self.chrome = chrome
            ratio = pixels.width / pixels.height
        }

        func resized(from current: NSSize, to proposed: NSSize) -> NSSize {
            let byWidth = abs(proposed.width - current.width) >= abs(proposed.height - current.height)
            let width = byWidth ? proposed.width - chrome.width : (proposed.height - chrome.height) * ratio
            let bounded = min(maximum.width, max(minimum.width, width + chrome.width))
            return NSSize(width: bounded, height: (bounded - chrome.width) / ratio + chrome.height)
        }
    }
}
