import AppKit
import Photos
import PhotosUI

@MainActor
final class LibraryLivePhotoPlayback {
    private let source: SystemLibraryProviding
    private let transfer = LibraryCanvasRequest()
    private(set) var status: LibraryImageStatus?
    private(set) var view: LibraryLivePhotoView?

    init(source: SystemLibraryProviding) {
        self.source = source
    }

    func request(_ item: LibraryImageItem, canvas: NSView, network: Bool, isCurrent: @escaping () -> Bool,
                 present: @escaping (PHLivePhoto) -> Void, didChange: @escaping () -> Void) {
        guard let provider = source as? LibraryLivePhotoProviding else { return }
        let generation = transfer.generation
        status = network ? .downloading(0) : .loading
        didChange()
        let backing = canvas.convertToBacking(canvas.bounds).size
        let size = CGSize(width: max(1, backing.width.rounded(.up)), height: max(1, backing.height.rounded(.up)))
        let requestToken = provider.requestLivePhoto(item, size: size, network: network) { [weak self] value in
            guard let self, self.transfer.isCurrent(generation), isCurrent(), network,
                  let next = self.status?.advancingDownload(to: value) else { return }
            self.status = next
            didChange()
        } completion: { [weak self] result in
            guard let self, self.transfer.isCurrent(generation), isCurrent() else { return }
            self.transfer.finish(generation)
            switch result {
            case .photo(let photo): present(photo)
            case .cloud: self.status = network ? .failure(network: true) : .cloud
            case .missingResource: self.status = .missingLiveResource
            case .failure: self.status = .failure(network: network)
            }
            didChange()
        }
        if !transfer.accept(requestToken, for: generation) { source.cancel(requestToken) }
    }

    func setPlaying(_ view: LibraryLivePhotoView) {
        self.view = view
        status = .ready
    }

    func stop() -> Bool {
        guard status != nil else { return false }
        status = nil
        if let token = transfer.cancel() { source.cancel(token) }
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
        // Each presentation owns a new view. Let same-turn cancellation retire it
        // before PhotosUI starts asynchronous preparation for the same photo twice.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.onEnd != nil else { return }
            self.delegate = self
            self.livePhoto = photo
            self.livePhotoBadgeView?.isHidden = true
            self.startPlayback(with: .full)
        }
    }

    func dismiss() {
        onEnd = nil
        delegate = nil
        if livePhoto != nil {
            stopPlayback(animated: false)
            livePhoto = nil
        }
        removeFromSuperview()
    }

    #if DEBUG
    private(set) var debugBegan = false
    private(set) var debugEnded = false
    func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        debugBegan = playbackStyle == .full
    }
    #endif

    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        #if DEBUG
        debugEnded = playbackStyle == .full
        #endif
        onEnd?()
    }
}
