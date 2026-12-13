import Foundation

/// The single in-flight request slot for the library canvas.
///
/// PhotoKit may deliver a completion before `request` returns its ID, so the slot is finished by the
/// completion first and only then asked to accept the ID. A stale ID is cancelled on the spot.
/// RAW and JPEG members use the same generation for staleness but keep their own task cancellation.
@MainActor
final class LibraryCanvasRequest {
    private(set) var generation = 0
    private(set) var token: Int32?

    func isCurrent(_ generation: Int) -> Bool { self.generation == generation }

    /// Ends the generation from its own completion. The request has already delivered, so nothing is cancelled.
    func finish(_ generation: Int) {
        guard isCurrent(generation) else { return }
        self.generation += 1
        token = nil
    }

    /// Takes the ID returned after `begin()`. Returns `false` and leaves the ID to the caller when the
    /// generation already ended.
    func accept(_ token: Int32, for generation: Int) -> Bool {
        guard isCurrent(generation) else { return false }
        self.token = token
        return true
    }

    /// Ends the generation and returns the token to cancel, if any.
    func cancel() -> Int32? {
        generation += 1
        let pending = token
        token = nil
        return pending
    }
}
