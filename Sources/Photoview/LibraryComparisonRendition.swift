import AppKit
import Photos

/// One visible rendition owns its pixels, transfer and retry button. A request may still
/// deliver a degraded image or a terminal callback after its native cancellation.
@MainActor
final class LibraryComparisonRendition: NSObject {
    let source: SystemLibraryProviding
    let image: ZoomableImageView
    let version: PHImageRequestOptionsVersion
    let button = NSButton()
    private(set) var item: LibraryImageItem
    private var state = LibraryImageStatus.loading
    private let pixels = LibraryCanvasRequest()
    private var edge = 0
    private let nameRequest = InfoRequestSlot()
    private(set) var filename: String?
    private(set) var previousViewport: ZoomableImageView.ViewState?
    var title = ""
    var onActivate: (() -> Void)?
    var onStale: (() -> Void)?
    var canRead: (() -> Bool)?
    var place: ((CGImage, CGSize, Bool) -> Void)?

    init(_ item: LibraryImageItem, version: PHImageRequestOptionsVersion, image: ZoomableImageView,
         source: SystemLibraryProviding) {
        self.item = item
        self.version = version
        self.image = image
        self.source = source
        super.init()
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(act)
    }

    func resize(active: Bool) {
        // Quantize to avoid issuing PhotoKit work at every live-resize or zoom tick.
        let viewport = max(image.bounds.width, image.bounds.height) * (image.window?.backingScaleFactor ?? 1)
        guard viewport > 1 else { return }
        let zoom = active ? max(1, image.viewState.zoom) : 1
        let requested = Int(ceil(min(active ? 3072 : 1536, viewport * zoom) / 256)) * 256
        guard requested != edge else { return }
        if case .downloading = state { return }
        if requested < edge, let pixels = image.currentImage, max(pixels.width, pixels.height) > requested,
           let smaller = ImageExporter.scaled(pixels, longEdge: requested) {
            place?(smaller, image.pixelSize, image.isShowingDraft)
        }
        edge = requested
        // Explicitly paused or failed transfers stay paused when the viewport changes.
        if state.awaitingAction != nil { return }
        load(network: false)
    }

    func deactivate() {
        if case .downloading = state { cancel(); show(.cloud) }
    }

    func replace(with next: LibraryImageItem) {
        guard next != item else { return }
        if image.currentImage != nil { previousViewport = image.viewState }
        clear()
        item = next
    }

    func loadFilename(using details: LibraryDetailsProviding, update: @escaping () -> Void) {
        guard filename == nil, !nameRequest.isPending else { return }
        let ticket = nameRequest.begin()
        let cancel = details.filename(item: item) { [weak self] name in
            guard let self, self.nameRequest.finish(ticket), self.canRead?() == true else { return }
            self.filename = name ?? ""
            update()
        }
        nameRequest.onCancel(cancel, for: ticket)
    }

    func clear() {
        nameRequest.invalidate()
        filename = nil
        cancel()
        edge = 0
        state = .loading
        image.set(image: nil, resetToFit: true, isNew: false)
    }

    private func cancel() {
        if let request = pixels.cancel() { source.cancel(request) }
    }

    @objc private func act() {
        guard canRead?() == true else { return }
        onActivate?()
        switch state {
        case .cloud, .failure: load(network: true)
        case .downloading: deactivate()
        default: break
        }
    }

    private func load(network: Bool) {
        guard edge > 0, canRead?() == true else { return }
        cancel()
        let generation = pixels.generation
        show(network ? .downloading(0) : .loading)
        let id = source.request(item: item, size: CGSize(width: edge, height: edge), version: version,
                                resize: .exact, network: network, progress: { [weak self] progress in
            guard let self, self.pixels.isCurrent(generation), self.canRead?() == true,
                  let next = self.state.advancingDownload(to: progress) else { return }
            self.show(next)
        }) { [weak self, edge] result, originalSize in
            guard let self, self.pixels.isCurrent(generation), self.canRead?() == true else { return }
            guard self.source.isCurrent(self.item) else {
                self.clear()
                self.onStale?()
                return
            }
            switch result {
            case let .image(pixels, final):
                guard let bounded = ImageExporter.scaled(pixels, longEdge: edge) else {
                    self.cancel()
                    self.show(.failure(network: network))
                    return
                }
                var size = originalSize ?? self.item.pixelSize
                if self.version == .original, (size.width > size.height) != (pixels.width > pixels.height) {
                    size = CGSize(width: size.height, height: size.width)
                }
                self.place?(bounded, size, !final)
                guard final, self.pixels.isCurrent(generation) else { return }
                self.show(.ready)
            case .cloud: self.show(network ? .failure(network: true) : .cloud)
            case .failure: self.show(.failure(network: network))
            }
            self.pixels.finish(generation)
        }
        if !pixels.accept(id, for: generation) { source.cancel(id) }
    }

    private func show(_ next: LibraryImageStatus) {
        state = next
        button.toolTip = next == .failure(network: true) ? LibraryImageStatus.downloadFailureMessage : nil
        let label: String
        switch next {
        case .loading: label = L10n.t("photoLibrary.loading", "正在载入…")
        case .cloud: label = L10n.t("photoLibrary.download", "下载以查看")
        case .failure: label = L10n.t("photoLibrary.retry", "重试")
        case .downloading(let percent):
            label = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent) + " · " + L10n.t("alert.cancel", "取消")
        default: label = ""
        }
        button.isHidden = next == .ready
        button.isEnabled = next != .loading
        button.title = [title, label].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
