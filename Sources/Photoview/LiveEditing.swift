import CoreImage
@preconcurrency import Photos
import PhotosUI

protocol LiveEditingAccess: LibraryEditingAccess {
    func liveResources(_ asset: PHAsset) -> [PHAssetResourceType]
    func revert(asset: @escaping () throws -> PHAsset) throws
}

extension SystemEditingAccess: LiveEditingAccess {
    func liveResources(_ asset: PHAsset) -> [PHAssetResourceType] {
        PHAssetResource.assetResources(for: asset).map(\.type)
    }
}

struct LiveEditTarget: Sendable {
    let access: LiveEditingAccess
    let item: LibraryImageItem
    let albumID: String?

    func validate(reverting: Bool = false) throws -> PHAsset {
        let status = access.status
        guard status == .authorized || status == .limited else { throw LibraryEditingError.permission }
        guard item.isLivePhoto, !item.id.isEmpty, let asset = access.fetch(item.id), !asset.isHidden,
              asset.localIdentifier == item.id, asset.modificationDate == item.modificationDate,
              CGSize(width: asset.pixelWidth, height: asset.pixelHeight) == item.pixelSize,
              asset.hasAdjustments == item.hasAdjustments else { throw LibraryEditingError.changed }
        guard asset.mediaType == .image, asset.mediaSubtypes.contains(.photoLive), asset.playbackStyle == .livePhoto,
              asset.canPerform(.content) else { throw LibraryEditingError.notEditable }
        if let albumID, !access.contains(asset, inAlbum: albumID) { throw LibraryEditingError.changed }
        let types = access.liveResources(asset)
        _ = try LivePair.indices(types)
        if reverting {
            guard item.hasAdjustments else { throw LibraryEditingError.notEditable }
            _ = try LivePair.indices(types.filter { $0 == .photo || $0 == .pairedVideo })
        }
        return asset
    }

    func revert() throws {
        _ = try validate(reverting: true)
        try access.revert { try validate(reverting: true) }
    }

    func commit(_ output: PHContentEditingOutput) throws {
        _ = try validate()
        try access.commit(output) { try validate() }
    }
}

struct LiveExposure: Codable, Equatable {
    let ev: Double

    func process(_ image: CIImage) -> CIImage {
        // PhotoKit owns frame orientation, render scale, timestamps and the audio track.
        guard ev != 0 else { return image }
        return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]).cropped(to: image.extent)
    }

    static func validTiming(duration: CMTime, photoTime: CMTime) -> Bool {
        duration.isNumeric && photoTime.isNumeric && duration > .zero && photoTime >= .zero && photoTime <= duration
    }
}

@MainActor
protocol LiveRendering: AnyObject {
    typealias Playback = @MainActor (PHLivePhotoView) -> Void
    typealias Change = () throws -> Void
    func preview(_ exposure: LiveExposure, size: CGSize, done: @escaping (Result<Playback, Error>) -> Void)
    func render(_ exposure: LiveExposure, done: @escaping (Result<Change, Error>) -> Void)
    func cancel()
}

@MainActor
final class PhotoKitLiveRenderer: LiveRendering {
    private let target: LiveEditTarget
    private let input: PHContentEditingInput
    private let context: PHLivePhotoEditingContext

    init(target: LiveEditTarget, input: PHContentEditingInput) throws {
        guard input.mediaType == .image, input.livePhoto != nil,
              let context = PHLivePhotoEditingContext(livePhotoEditingInput: input),
              LiveExposure.validTiming(duration: context.duration, photoTime: context.photoTime)
        else { throw LibraryEditingError.invalidInput }
        self.input = input
        self.context = context
        self.target = target
        context.audioVolume = 1
    }

    func preview(_ exposure: LiveExposure, size: CGSize, done: @escaping (Result<Playback, Error>) -> Void) {
        context.frameProcessor = { frame, _ in exposure.process(frame.image) }
        context.prepareLivePhotoForPlayback(withTargetSize: size, options: nil) { photo, error in
            DispatchQueue.main.async {
                guard let photo, error == nil else { done(.failure(error ?? LibraryEditingError.encoding)); return }
                done(.success { view in
                    view.livePhoto = photo
                    view.startPlayback(with: .full)
                })
            }
        }
    }

    func render(_ exposure: LiveExposure, done: @escaping (Result<Change, Error>) -> Void) {
        let output = target.access.makeOutput(for: input)
        do {
            let data = try JSONEncoder().encode(exposure)
            output.adjustmentData = PHAdjustmentData(formatIdentifier: (Bundle.main.bundleIdentifier ?? "epicz") + ".live-exposure",
                                                     formatVersion: "1", data: data)
        } catch { done(.failure(error)); return }
        context.frameProcessor = { frame, _ in exposure.process(frame.image) }
        context.saveLivePhoto(to: output, options: nil) { [target] success, error in
            DispatchQueue.main.async {
                guard success, error == nil else { done(.failure(error ?? LibraryEditingError.encoding)); return }
                done(.success { try target.commit(output) })
            }
        }
    }

    func cancel() { context.cancel() }
}

/// A save can only publish the exact adjustment that finished previewing. Cancelling
/// a render invalidates its callback before calling PhotoKit, even for synchronous mocks.
@MainActor
final class LiveDraft {
    enum Phase: Equatable { case idle, loading, cloud, previewing, ready, rendering, committing, failed, closed }
    private(set) var phase = Phase.idle
    private(set) var exposure = LiveExposure(ev: 0)
    private var generation = 0
    private var pendingPreview: Task<Void, Never>?
    private(set) var displayedExposure: LiveExposure?
    private var cancelInput: (() -> Void)?
    private var renderer: LiveRendering?
    private let target: LiveEditTarget
    private let current: () -> Bool
    var didChange: (Phase, Error?) -> Void = { _, _ in }
    var play: (LiveRendering.Playback) -> Void = { _ in }
    var finish: (Bool) -> Void = { _ in }
    var size = CGSize(width: 960, height: 640)
    var canSave: Bool { phase == .ready && exposure.ev != 0 }
    private var reverting = false
    var canRetryRevert: Bool { phase == .failed && reverting }

    init(target: LiveEditTarget, current: @escaping () -> Bool) {
        self.target = target
        self.current = current
    }

    private func transition(_ next: Phase, error: Error? = nil) {
        phase = next
        didChange(next, error)
    }

    private func invalidate() {
        generation += 1
        pendingPreview?.cancel()
        pendingPreview = nil
        let cancel = cancelInput
        cancelInput = nil
        cancel?()
        renderer?.cancel()
    }

    @discardableResult func revalidate() -> Bool {
        guard phase != .closed && phase != .committing else { return false }
        do {
            guard current() else { throw LibraryEditingError.changed }
            _ = try target.validate()
            return true
        } catch {
            invalidate()
            displayedExposure = nil
            renderer = nil
            transition(.failed, error: error)
            return false
        }
    }

    func prepare(network: Bool = false) {
        guard phase == .idle || phase == .cloud || phase == .failed, revalidate() else { return }
        invalidate()
        renderer = nil
        let token = generation
        transition(.loading)
        do {
            let asset = try target.validate()
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = network
            // Request the current rendition even when the preceding adjustment was ours.
            options.canHandleAdjustmentData = { _ in false }
            let request = asset.requestContentEditingInput(with: options) { [weak self] input, info in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, self.phase == .loading else { return }
                    self.cancelInput = nil
                    guard self.revalidate() else { return }
                    let error = info[PHContentEditingInputErrorKey] as? NSError
                    if info[PHContentEditingInputCancelledKey] as? Bool == true {
                        if self.exposure.ev == 0 { self.cancel() }
                        else { self.transition(.failed, error: LibraryEditingError.invalidInput) }
                        return
                    }
                    if !network && input == nil && (info[PHContentEditingInputResultIsInCloudKey] as? Bool == true ||
                        (error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue)) {
                        self.transition(.cloud)
                        return
                    }
                    do {
                        guard let input, error == nil else { throw LibraryEditingError.invalidInput }
                        self.attach(try PhotoKitLiveRenderer(target: self.target, input: input))
                    } catch { self.transition(.failed, error: error) }
                }
            }
            cancelInput = { asset.cancelContentEditingInputRequest(request) }
        } catch { transition(.failed, error: error) }
    }

    func attach(_ renderer: LiveRendering) {
        guard phase == .loading || phase == .idle else { return }
        self.renderer = renderer
        preview(exposure.ev)
    }

    func preview(_ ev: Double, coalescing: Bool = false) {
        guard phase != .rendering, (-2...2).contains(ev), let renderer, revalidate() else { return }
        let next = LiveExposure(ev: (ev * 10).rounded() / 10)
        guard next != exposure || (phase != .ready && phase != .previewing) else { return }
        invalidate()
        exposure = next
        let token = generation
        transition(.previewing)
        if coalescing {
            pendingPreview = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 85_000_000)
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.flushPreview()
            }
        } else { renderPreview(renderer, token: token) }
    }

    func flushPreview() {
        guard pendingPreview != nil, phase == .previewing, let renderer, revalidate() else { return }
        pendingPreview?.cancel()
        pendingPreview = nil
        renderPreview(renderer, token: generation)
    }

    private func renderPreview(_ renderer: LiveRendering, token: Int) {
        renderer.preview(exposure, size: size) { [weak self] result in
            guard let self, self.generation == token, self.phase == .previewing, self.revalidate() else { return }
            switch result {
            case .success(let show):
                self.displayedExposure = self.exposure
                self.transition(.ready)
                self.play(show)
            case .failure: self.transition(.failed, error: LibraryEditingError.encoding)
            }
        }
    }

    func save() {
        guard canSave, let renderer, revalidate() else { return }
        let token = generation
        transition(.rendering)
        renderer.render(exposure) { [weak self] result in
            guard let self, self.generation == token, self.phase == .rendering, self.revalidate() else { return }
            switch result {
            case .success(let change): self.publish(change)
            case .failure: self.transition(.failed, error: LibraryEditingError.encoding)
            }
        }
    }

    func revert() {
        guard phase == .ready || canRetryRevert, target.item.hasAdjustments, revalidate() else { return }
        reverting = true
        publish(target.revert)
    }

    private func publish(_ change: @escaping LiveRendering.Change) {
        transition(.committing)
        SystemPhotoLibraryEditing.submitChange(change) { [self] result in
            switch result {
            case .success: transition(.closed); finish(true)
            case .failure(let error): transition(.failed, error: error as? LibraryEditingError ?? .encoding)
            }
        }
    }

    func cancel() {
        guard phase != .committing, phase != .closed else { return }
        invalidate()
        displayedExposure = nil
        renderer = nil
        transition(.closed)
        finish(false)
    }
}
