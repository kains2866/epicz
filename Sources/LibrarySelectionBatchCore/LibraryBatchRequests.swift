import Foundation

/// Bridges one request at a time from a main-actor provider.
@MainActor
package final class LibraryBatchRequests {
    private let isCancelled: () -> Bool
    private var interrupt: (() -> Void)?

    package init(isCancelled: @escaping () -> Bool) {
        self.isCancelled = isCancelled
    }

    package func cancelPending() {
        let pending = interrupt
        interrupt = nil
        pending?()
    }

    /// Providers can reply synchronously, omit a callback after cancellation, or deliver late files.
    package func request<Value>(_ start: (@escaping (Result<Value, Error>) -> Void) -> () -> Void,
                                discard: @escaping (Value, Value?) -> Void = { _, _ in }) async throws -> Value {
        guard !isCancelled() else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            var waiting = true
            var accepted: Value?
            let cancel = start { [weak self] result in
                guard waiting else {
                    if case .success(let value) = result { discard(value, accepted) }
                    return
                }
                waiting = false
                accepted = try? result.get()
                self?.interrupt = nil
                continuation.resume(with: result)
            }
            if waiting {
                interrupt = {
                    waiting = false
                    cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        }
    }
}
