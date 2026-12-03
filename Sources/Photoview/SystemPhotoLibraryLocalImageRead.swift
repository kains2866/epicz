import AppKit

/// Bridges one bounded, local PhotoKit request to an async caller. Cancelling
/// a provider token suppresses its callback, so the bridge also settles the read.
@MainActor
final class LibraryLocalImageRead {
    private var pending: CheckedContinuation<CGImage?, Never>?
    private var token: Int32?

    func read(_ item: LibraryImageItem, maxPixel: CGFloat, from source: SystemLibraryProviding) async -> CGImage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, source.permission == .allowed else {
                    continuation.resume(returning: nil)
                    return
                }
                pending = continuation
                let request = source.requestLocalAnalysis(item: item, size: CGSize(width: maxPixel, height: maxPixel)) {
                    [weak self] result in
                    switch result {
                    case let .image(image, final) where final: self?.finish(image)
                    case .image: break
                    case .cloud, .failure: self?.finish(nil)
                    }
                }
                if pending != nil { token = request }
            }
        } onCancel: {
            Task { @MainActor in
                let request = self.token
                self.finish(nil)
                if let request { source.cancel(request) }
            }
        }
    }

    private func finish(_ image: CGImage?) {
        let continuation = pending
        pending = nil
        token = nil
        continuation?.resume(returning: image)
    }
}
