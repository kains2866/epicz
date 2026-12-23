import AppKit
import AVFoundation

enum GalleryMotion {
    static func animate(_ layer: CALayer, key: String, from: Any, to: Any) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            layer.removeAnimation(forKey: key)
            return
        }
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = 0.22
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.72, 0.26, 1)
        layer.add(animation, forKey: key)
    }
}

private final class GalleryTile: NSView {
    let photo = CALayer()
    var fill = false
    var previewSize = CGSize.zero

    // Aspect-fill against a moving clip keeps the image centered and undistorted.
    func updatePhoto(animated: Bool = false) {
        let square = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width)
        let target = fill || previewSize == .zero || square.isEmpty ? square : AVMakeRect(aspectRatio: previewSize, insideRect: square)
        guard photo.frame != target else { return }
        let start = photo.presentation()?.bounds ?? photo.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        photo.frame = target
        if animated && !start.isEmpty {
            GalleryMotion.animate(photo, key: "bounds", from: start, to: photo.bounds)
        } else {
            photo.removeAnimation(forKey: "bounds")
        }
        CATransaction.commit()
    }
    let caption = NSTextField(labelWithString: "")
    let dots = TagDotsView()
    let check = NSImageView()
    let status = NSImageView()
    let retry = NSButton()
    private lazy var retryTitleWidth = retry.fittingSize.width
    var activate: (() -> Void)?
    override var isFlipped: Bool { true }
    override func accessibilityPerformPress() -> Bool { activate?(); return activate != nil }
    override func layout() {
        super.layout()
        let side = bounds.width
        updatePhoto()
        caption.frame = CGRect(x: 0, y: side + 2, width: side, height: GalleryMetrics.captionHeight - 2)
        dots.frame = CGRect(origin: CGPoint(x: 6, y: side - dots.intrinsicContentSize.height - 6), size: dots.intrinsicContentSize)
        check.frame = CGRect(x: side - 26, y: 6, width: 20, height: 20)
        guard !status.isHidden else { return }
        let overlay = photo.contents != nil
        let bottom = dots.frame.isEmpty ? side - 6 : dots.frame.minY - 4
        let y = overlay ? bottom - 26 : (side - 26) / 2 - (retry.isHidden ? 0 : 14)
        status.frame = CGRect(x: overlay ? 6 : (side - 26) / 2, y: y, width: 26, height: 26)
        guard !retry.isHidden else { return }
        let available = side - (overlay ? 42 : 12)
        retry.imagePosition = retryTitleWidth > available ? .imageOnly : .noImage
        let size = retry.fittingSize
        retry.frame = CGRect(origin: CGPoint(x: overlay ? side - size.width - 6 : (side - size.width) / 2,
                                            y: overlay ? status.frame.midY - size.height / 2 : status.frame.maxY + 4), size: size)
    }
}

final class ThumbnailGalleryItem: NSCollectionViewItem {
    static let reuse = NSUserInterfaceItemIdentifier("thumbnailGallery.item")
    private let tile = GalleryTile()
    private var unsubscribe: (() -> Void)?
    private var binding: UUID?
    private var dimensions = CGSize.zero
    private var requested: CGFloat = 0
    private var latestSize: (edge: CGFloat, fill: Bool) = (0, false)
    private var image: CGImage? {
        didSet {
            tile.photo.contents = image
            tile.previewSize = image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
            if image == nil { tile.photo.removeAnimation(forKey: "bounds") }
            tile.updatePhoto()
        }
    }
    private var retryPreview: (() -> Bool)?
    private var isVideo = false
    private var captionTitle = ""
    private var captionCurrent = false
    private var captionMarked = false
    private var captionDuration: Double?
    private var statusMessage: String?
    private(set) var position = -1

    override func loadView() {
        view = tile
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 7
        tile.layer?.cornerCurve = .continuous
        tile.photo.masksToBounds = true
        tile.photo.cornerRadius = 7
        tile.photo.cornerCurve = .continuous
        tile.photo.contentsGravity = .resizeAspectFill
        tile.photo.backgroundColor = NSColor.gray.withAlphaComponent(0.1).cgColor
        tile.photo.actions = ["contents": NSNull()]
        tile.layer?.addSublayer(tile.photo)
        tile.caption.alignment = .center
        tile.caption.lineBreakMode = .byTruncatingMiddle
        tile.caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        tile.check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        tile.check.contentTintColor = .white
        tile.check.wantsLayer = true
        tile.check.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        tile.check.layer?.cornerRadius = 10
        tile.status.wantsLayer = true
        tile.status.layer?.cornerRadius = 13
        tile.retry.bezelStyle = .rounded
        tile.retry.controlSize = .small
        tile.retry.title = L10n.t("photoLibrary.retry", "重试")
        tile.retry.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        tile.retry.imagePosition = .noImage
        tile.retry.setAccessibilityLabel(tile.retry.title)
        tile.retry.target = self
        tile.retry.action = #selector(retry)
        for subview in [tile.caption, tile.dots, tile.check, tile.status, tile.retry] as [NSView] { tile.addSubview(subview) }
        tile.setAccessibilityElement(true)
        tile.setAccessibilityRole(.button)
        // The tile already exposes the caption, status, selection and custom retry action.
        tile.setAccessibilityChildren([])
    }

    func bind(_ snapshot: GallerySnapshot, at index: Int, current: Int, activate: @escaping () -> Void) {
        clear()
        guard (0..<snapshot.count).contains(index) else { return }
        position = index
        tile.activate = activate
        let title: String, marked: Bool, duration: Double?
        switch snapshot {
        case .folder(let files, _):
            let file = files[index]
            title = file.url.lastPathComponent
            marked = file.marked
            isVideo = Video.isVideo(file.url)
            duration = isVideo ? Video.cachedMeta(file.url)?.duration : nil
            dimensions = file.pixelSize ?? .zero
            tile.dots.colors = file.tagColors.colors
            if let hit = ImageLoader.shared.cachedThumb(for: file.url, stamp: file.thumbnailStamp, minimum: 0) { show(hit) }
        case .photos(let assets, _, let picks):
            let asset = assets.item(at: index)
            isVideo = asset.isVideo
            title = String(index + 1)
            marked = picks.isPicked(asset.id)
            duration = asset.videoDuration
            dimensions = asset.pixelSize
            tile.dots.colors = picks.color(of: asset.id).map { [$0] } ?? []
        }
        captionTitle = title
        captionCurrent = current == index
        captionMarked = marked
        captionDuration = duration
        updateCaption()
        showLoading()
    }

    func setMarked(_ marked: Bool) {
        captionMarked = marked
        updateCaption()
        updateStatusDescription()
    }

    private func updateCaption() {
        tile.caption.stringValue = (captionCurrent ? "●  " : "") + (captionMarked ? "✓  " : "") + captionTitle
            + (captionDuration.map { "  " + Video.timeText($0) } ?? "")
    }

    func highlight(focused: Bool, selected: Bool, fill: Bool) {
        tile.check.isHidden = !selected
        tile.setAccessibilitySelected(selected)
        tile.layer?.borderWidth = focused ? 2 : 0
        tile.layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        tile.layer?.backgroundColor = selected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.15).cgColor : nil
        tile.fill = fill
        tile.updatePhoto()
    }

    func setFill(_ fill: Bool) {
        latestSize.fill = fill
        tile.fill = fill
        tile.updatePhoto(animated: image != nil)
    }

    static func targetPixels(edge: CGFloat, fill: Bool, dimensions: CGSize) -> CGFloat {
        let short = min(dimensions.width, dimensions.height), long = max(dimensions.width, dimensions.height)
        let ratio = fill && short > 0 && long.isFinite ? long / short : 1
        return min(ExtDiskCache.maxPreviewEdge, ceil(edge * ratio))
    }

    func load(using pool: ThumbnailGalleryRequests, edge: CGFloat, fill: Bool, force: Bool = false) {
        guard position >= 0, edge.isFinite, edge > 0 else { return }
        latestSize = (edge, fill)
        guard force || retryPreview == nil else { return }
        let pixels = Self.targetPixels(edge: edge, fill: fill, dimensions: dimensions)
        guard force || pixels > requested else { return }
        requested = pixels
        unsubscribe?()
        let token = UUID()
        binding = token
        if force { showLoading() }
        unsubscribe = pool.request(.init(index: position, pixels: pixels), force: force) { [weak self, weak pool] result in
            guard let self, self.binding == token else { return }
            switch result {
            case .cancelled:
                self.requested = 0
                self.status(nil, nil)
                return
            case .invalidated:
                self.binding = nil
                self.image = nil
                self.status("exclamationmark.triangle", L10n.t("gallery.previewFailed", "无法载入预览。"))
                return
            case .cloud, .failure, .timedOut:
                if case .timedOut = result {
                    self.image = nil
                }
                // Invalidate any queued fill upgrade and tie the action to this exact failure.
                let failure = UUID()
                self.binding = failure
                let retry = { [weak self, weak pool] () -> Bool in
                    guard let self, let pool, self.binding == failure else { return false }
                    self.load(using: pool, edge: self.latestSize.edge, fill: self.latestSize.fill, force: true)
                    return true
                }
                if case .cloud = result {
                    let message = self.isVideo ? L10n.t("photoLibrary.videoCloud", "此视频储存在 iCloud 中。")
                                               : L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")
                    self.status("icloud", message, retry: retry)
                } else {
                    self.status("exclamationmark.triangle", L10n.t("gallery.previewFailed", "无法载入预览。"), retry: retry)
                }
                return
            case let .image(preview, final):
                self.show(preview)
                if final { self.status(nil, nil) } else { self.showLoading() }
                guard self.dimensions == .zero else { return }
                self.dimensions = CGSize(width: preview.width, height: preview.height)
            }
            if fill {
                DispatchQueue.main.async { [weak self, weak pool] in
                    guard let self, let pool, self.binding == token else { return }
                    self.load(using: pool, edge: self.latestSize.edge, fill: self.latestSize.fill)
                }
            }
        }
    }

    @objc func retry() {
        if retryPreview?() == true, let collectionView { view.window?.makeFirstResponder(collectionView) }
    }

    private func showLoading() {
        status("clock", L10n.t("photoLibrary.loading", "正在载入…"))
    }

    private func status(_ symbol: String?, _ message: String?, retry: (() -> Bool)? = nil) {
        retryPreview = retry
        statusMessage = message
        updateStatusDescription()
        tile.status.isHidden = symbol == nil
        tile.status.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        tile.status.contentTintColor = image == nil ? .secondaryLabelColor : .white
        tile.status.layer?.backgroundColor = image == nil ? nil : NSColor.black.withAlphaComponent(0.65).cgColor
        tile.retry.isHidden = retry == nil
        tile.retry.toolTip = message.map { $0 + " · " + tile.retry.title }
        // A translucent dark bezel can leave white text over a bright photo.
        tile.retry.appearance = image != nil && retry != nil ? NSAppearance(named: .aqua) : nil
        tile.setAccessibilityCustomActions(retry.map { [NSAccessibilityCustomAction(name: tile.retry.title, handler: $0)] })
        tile.needsLayout = true
    }

    private func updateStatusDescription() {
        let label = tile.caption.stringValue + (statusMessage.map { " · " + $0 } ?? "")
        tile.toolTip = label
        tile.setAccessibilityLabel(label)
    }

    private func show(_ preview: CGImage) {
        if let image, max(image.width, image.height) > max(preview.width, preview.height) { return }
        image = preview
    }

    func clear() {
        binding = nil
        unsubscribe?()
        unsubscribe = nil
        position = -1
        requested = 0
        image = nil
        captionTitle = ""
        captionCurrent = false
        captionMarked = false
        captionDuration = nil
        statusMessage = nil
        tile.caption.stringValue = ""
        retryPreview = nil
        tile.setAccessibilityCustomActions(nil)
        tile.status.isHidden = true
        tile.retry.isHidden = true
        tile.retry.toolTip = nil
        tile.toolTip = nil
        tile.setAccessibilityLabel(nil)
        tile.activate = nil
        tile.dots.colors = []
        tile.check.isHidden = true
    }

    override func prepareForReuse() { super.prepareForReuse(); clear() }
}
