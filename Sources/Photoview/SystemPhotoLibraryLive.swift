import AppKit
import Photos
import PhotosUI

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
