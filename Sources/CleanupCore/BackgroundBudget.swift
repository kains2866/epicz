public func backgroundMiB(physicalMiB: Int) -> Int {
    min(256, max(128, physicalMiB / 64))
}

/// Monotonic seconds are provided by the caller. Normal notifications are edges,
/// so a quiet system must recover without waiting for another notification.
public struct BackgroundBudget {
    public enum Pressure { case normal, warning, critical }
    public enum Delay: Equatable { case run, slow(Int), hold }
    private var pressure = Pressure.normal
    private var normalSince = -Double.infinity
    private var critical = false
    private var lastInteraction = -Double.infinity

    public init() {}
    public mutating func interact(at time: Double) { lastInteraction = time }

    public mutating func receive(_ value: Pressure, at time: Double) {
        guard value != pressure else { return }
        if pressure == .normal, time - normalSince >= 10 { critical = false }
        if value == .critical { critical = true }
        if value == .normal { normalSince = time }
        pressure = value
    }

    /// A critical hold has a deadline only after a normal edge.
    public func recoveryDeadline(at time: Double) -> Double? {
        guard pressure == .normal, critical, time < normalSince + 10 else { return nil }
        return normalSince + 10
    }

    public func delay(at time: Double, background: Bool = true, paused: Bool = false) -> Delay {
        if paused { return .hold }
        guard background else { return .run }
        let recovered = pressure == .normal && time - normalSince >= 10
        if critical && !recovered { return .hold }
        if pressure == .warning || time - normalSince < (critical ? 20 : 10) { return .slow(200) }
        return time - lastInteraction < 2 ? .slow(50) : .run
    }
}
