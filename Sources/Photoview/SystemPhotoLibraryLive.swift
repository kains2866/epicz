import AppKit
import Photos
import PhotosUI

@MainActor
final class LibraryLivePhotoPlayback {
    private let source: SystemLibraryProviding
    private var generation = 0
    private var token: Int32?
    private(set) var status: LibraryImageStatus?
    private(set) var view: LibraryLivePhotoView?

    init(source: SystemLibraryProviding) {
        self.source = source
    }

    func request(_ item: LibraryImageItem, canvas: NSView, network: Bool, isCurrent: @escaping () -> Bool,
                 present: @escaping (PHLivePhoto) -> Void, didChange: @escaping () -> Void) {
        guard let provider = source as? LibraryLivePhotoProviding else { return }
        let requestGeneration = generation
        status = network ? .downloading(0) : .loading
        didChange()
        let backing = canvas.convertToBacking(canvas.bounds).size
        let size = CGSize(width: max(1, backing.width.rounded(.up)), height: max(1, backing.height.rounded(.up)))
        let requestToken = provider.requestLivePhoto(item, size: size, network: network) { [weak self] value in
            guard let self, self.generation == requestGeneration, isCurrent(), network,
                  let next = self.status?.advancingDownload(to: value) else { return }
            self.status = next
            didChange()
        } completion: { [weak self] result in
            guard let self, self.generation == requestGeneration, isCurrent() else { return }
            self.generation += 1
            self.token = nil
            switch result {
            case .photo(let photo): present(photo)
            case .cloud: self.status = network ? .failure(network: true) : .cloud
            case .missingResource: self.status = .missingLiveResource
            case .failure: self.status = .failure(network: network)
            }
            didChange()
        }
        if generation == requestGeneration { token = requestToken } else { source.cancel(requestToken) }
    }

    func setPlaying(_ view: LibraryLivePhotoView) {
        self.view = view
        status = .ready
    }

    func stop() -> Bool {
        generation += 1
        guard status != nil else { return false }
        status = nil
        let requestToken = token
        token = nil
        if let requestToken { source.cancel(requestToken) }
        let player = view
        view = nil
        player?.dismiss()
        return true
    }
}

/// The still canvas keeps keyboard and pointer navigation while motion is visible.
final class LibraryLivePhotoView: PHLivePhotoView, PHLivePhotoViewDelegate {
    private var onEnd: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func play(_ photo: PHLivePhoto, onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        delegate = self
        livePhoto = photo
        livePhotoBadgeView?.isHidden = true
        startPlayback(with: .full)
    }

    func dismiss() {
        onEnd = nil
        delegate = nil
        stopPlayback(animated: false)
        livePhoto = nil
        removeFromSuperview()
    }

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        onEnd?()
    }
}
