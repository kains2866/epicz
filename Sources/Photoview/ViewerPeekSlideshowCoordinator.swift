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
        guard px.width > 0, px.height > 0 else { return }
        let visible = screen.visibleFrame
        var w = px.width / screen.backingScaleFactor
        var h = px.height / screen.backingScaleFactor
        let k = min(1, visible.width * 0.9 / w, visible.height * 0.9 / h)
        w *= k; h *= k
        let minSide: CGFloat = 360
        if max(w, h) < minSide {
            let g = minSide / max(w, h)
            w *= g; h *= g
        }
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w, height: h))
        frame.origin = CGPoint(x: anchor.midX - frame.width / 2, y: anchor.midY - frame.height / 2)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: animate)
    }
}
