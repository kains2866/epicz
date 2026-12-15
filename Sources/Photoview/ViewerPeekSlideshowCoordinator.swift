import AppKit

@MainActor enum ViewerPeekSlideshowCoordinator {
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
