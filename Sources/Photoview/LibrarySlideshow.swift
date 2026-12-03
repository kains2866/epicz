import AppKit

/// A slide's dwell time starts with its terminal image result. Loading or replacing the
/// selection invalidates the old deadline, including while a cloud rendition is pending.
@MainActor
final class LibrarySlideshow {
    private(set) var active = false
    private(set) var paused = false
    private var timer: Timer?
    private(set) var consecutiveFailures = 0

    func start() { active = true }
    func togglePause() { paused.toggle() }

    func stop() {
        cancelDeadline()
        active = false
        paused = false
        consecutiveFailures = 0
    }

    func cancelDeadline() {
        timer?.invalidate()
        timer = nil
    }

    func schedule(failed: Bool, interval preference: Int, advance: @escaping () -> Void) {
        let interval = ViewerViewController.slideshowIntervals.contains(preference) ? preference : 3
        let deadline = Timer(timeInterval: Double(interval), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active, !self.paused else { return }
                self.consecutiveFailures = failed ? self.consecutiveFailures + 1 : 0
                advance()
            }
        }
        timer = deadline
        RunLoop.main.add(deadline, forMode: .common)
    }
}
