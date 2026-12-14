import AppKit
import Vision

/// Serialize Vision requests across windows and discard cancelled work before resizing.
private actor EyeDetector {
    static let shared = EyeDetector()

    func locate(_ source: CGImage) async -> CGPoint? {
        guard !Task.isCancelled, let image = ImageExporter.scaled(source, longEdge: 1600), !Task.isCancelled else { return nil }
        let request = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { return nil }
        let size = CGSize(width: image.width, height: image.height)
        return EyeZoom.target((request.results ?? []).compactMap { face in
            guard abs(face.yaw?.doubleValue ?? 0) <= 1, let marks = face.landmarks,
                  let left = marks.leftEye, let right = marks.rightEye else { return nil }
            // eyeRect converts Vision's bottom-left coordinates to the flipped canvas.
            let l = CleanupScanner.eyeRect(left, size), r = CleanupScanner.eyeRect(right, size)
            guard l.width > 0, r.width > 0 else { return nil }
            let center = CGPoint(x: (l.midX + r.midX) / (2 * size.width), y: (l.midY + r.midY) / (2 * size.height))
            guard (0...1).contains(center.x), (0...1).contains(center.y) else { return nil }
            return (center, face.boundingBox.width * face.boundingBox.height)
        })
    }
}

@MainActor
final class EyeZoom {
    private var pending: Task<Void, Never>?
    private var previous: (original: ZoomableImageView.ImageViewport, zoomed: ZoomableImageView.ViewState)?

    nonisolated static func target(_ faces: [(point: CGPoint, area: CGFloat)]) -> CGPoint? {
        func distance(_ p: CGPoint) -> CGFloat { hypot(p.x - 0.5, p.y - 0.5) }
        return faces.max { a, b in
            a.area == b.area ? distance(a.point) > distance(b.point) : a.area < b.area
        }?.point
    }

    func reset() {
        pending?.cancel()
        pending = nil
        previous = nil
    }

    func toggle(in canvas: ZoomableImageView,
                detect: @escaping (CGImage) async -> CGPoint? = { await EyeDetector.shared.locate($0) },
                valid: @escaping () -> Bool, missing: @escaping () -> Void) {
        if pending != nil { reset(); return }
        guard let image = canvas.currentImage, valid() else { return }
        let original = canvas.imageViewport
        if let previous, previous.zoomed == original.viewState {
            reset()
            canvas.applyImageViewport(previous.original)
            return
        }
        previous = nil
        pending = Task { [weak self, weak canvas] in
            guard !Task.isCancelled else { return }
            let point = await detect(image)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            guard let canvas, valid(), canvas.currentImage === image, canvas.viewState == original.viewState else { return }
            guard let point else { missing(); return }
            canvas.zoomActual(centeredOn: point, minimumScale: canvas.displayedScale * 1.5)
            self.previous = (original, canvas.viewState)
        }
    }
}
