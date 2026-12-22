import QuartzCore

/// Require two short intervals so a single pair of coalesced key events cannot skip a fade.
struct PagingCadence {
    private let now: () -> TimeInterval
    private var last: TimeInterval?
    private var previousGap = TimeInterval.infinity

    init(now: @escaping () -> TimeInterval = CACurrentMediaTime) { self.now = now }

    mutating func reset() {
        last = nil
        previousGap = .infinity
    }

    mutating func duration() -> TimeInterval {
        let time = now()
        let gap = last.map { time - $0 } ?? .infinity
        defer { last = time; previousGap = gap }
        let slower = max(gap, previousGap)
        if slower < 0.09 { return 0 }
        if slower < 0.30 { return 0.12 }
        return 0.25
    }
}
