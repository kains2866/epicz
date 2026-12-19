import AppKit

/// A slide's dwell time starts with its terminal image result. Loading or replacing the
/// selection invalidates the old deadline, including while a cloud rendition is pending.
@MainActor
final class LibrarySlideshow {
    private(set) var active = false
    private(set) var paused = false
    var trackingMenu: NSMenu?
    private var timer: Timer?
    private(set) var consecutiveFailures = 0
    let pauseIndicator = ViewerMessageHUD(interactive: false)

    func start() { active = true }
    func togglePause() {
        guard active, trackingMenu == nil else { return }
        paused.toggle()
        if paused { cancelDeadline() } else { pauseIndicator.isHidden = true }
    }

    func stop() {
        cancelDeadline()
        active = false
        paused = false
        pauseIndicator.isHidden = true
        trackingMenu = nil
        consecutiveFailures = 0
    }

    func cancelDeadline() {
        timer?.invalidate()
        timer = nil
    }

    func schedule(failed: Bool, interval: Int, advance: @escaping () -> Void) {
        cancelDeadline()
        guard active, !paused, trackingMenu == nil else { return }
        let deadline = Timer(timeInterval: Double(interval), repeats: false) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.timer === timer, self.active, !self.paused, self.trackingMenu == nil else { return }
                self.timer = nil
                self.consecutiveFailures = failed ? self.consecutiveFailures + 1 : 0
                advance()
            }
        }
        timer = deadline
        RunLoop.main.add(deadline, forMode: .common)
    }
}
