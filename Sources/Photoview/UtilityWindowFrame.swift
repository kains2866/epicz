import AppKit

@MainActor
enum UtilityWindowFrame: String, CaseIterable {
    case settings, trash, watermark, feedback, cleanup

    var name: String { "epicz.utility." + rawValue }

    /// AppKit stores frames in points. Fixed tools use their current layout's size and the saved top left.
    @discardableResult
    func restore(_ window: NSWindow?, on preferred: NSScreen? = nil) -> Bool {
        guard let window, !window.isVisible, !window.isMiniaturized, window.sheetParent == nil,
              window.parent == nil, window !== NSApp.modalWindow,
              let fallback = preferred ?? NSScreen.main ?? NSScreen.screens.first else { return false }
        let original = window.frame
        let resizable = window.styleMask.contains(.resizable)
        let peers = NSApp.windows.filter {
            $0 !== window && ($0.isVisible || $0.isMiniaturized) && $0.windowController is CleanupWindowController
        }
        let concurrent = self == .cleanup && !peers.isEmpty
        let restored = window.setFrameUsingName(name, force: true)
        var frame = window.frame
        if !resizable {
            frame.origin.y = frame.maxY - original.height
            frame.size = original.size
        }
        let visible = (restored ? window.screen : nil)?.visibleFrame ?? fallback.visibleFrame
        if !restored {
            frame.origin = NSPoint(x: (visible.midX - frame.width / 2).rounded(), y: (visible.midY - frame.height / 2).rounded())
        }
        if !concurrent, window.frameAutosaveName != name { _ = window.setFrameAutosaveName(name) }
        let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
        let occupied = concurrent ? peers.map(\.frame) : []
        frame = Self.fit(frame, in: visible, minimum: minimum, occupied: occupied)
        window.setFrame(frame, display: false)
        return restored
    }

    static func fit(_ frame: NSRect, in visible: NSRect, minimum: NSSize, occupied: [NSRect]) -> NSRect {
        var result = frame
        result.size.width = min(visible.width, max(frame.width, minimum.width))
        result.size.height = min(visible.height, max(frame.height, minimum.height))
        result.origin.x = min(max(result.minX, visible.minX), visible.maxX - result.width)
        result.origin.y = min(max(result.minY, visible.minY), visible.maxY - result.height)
        guard !occupied.isEmpty else { return result }
        func available(_ candidate: NSRect) -> Bool {
            visible.contains(candidate) && !occupied.contains { abs($0.minX - candidate.minX) < 12 && abs($0.maxY - candidate.maxY) < 12 }
        }
        if available(result) { return result }
        // A full-height window needs a horizontal alternative to the usual diagonal cascade.
        for step in 1...(occupied.count + 1) {
            let shift = CGFloat(step * 24)
            for (x, y) in [(shift, -shift), (-shift, shift), (shift, 0), (-shift, 0), (0, shift), (0, -shift)] {
                let candidate = result.offsetBy(dx: x, dy: y)
                if available(candidate) { return candidate }
            }
        }
        // Leave the saved primary frame intact even when it spans the entire display.
        for step in 1...(occupied.count + 1) {
            let shift = CGFloat(step * 24)
            if result.width >= minimum.width + shift {
                var smaller = result
                smaller.size.width -= shift
                smaller.origin.x += shift
                if available(smaller) { return smaller }
            }
        }
        return result
    }
}
