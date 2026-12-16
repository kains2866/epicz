import AppKit

private final class GalleryTile: NSView {
    let photo = CALayer()
    let caption = NSTextField(labelWithString: "")
    let dots = TagDotsView()
    let check = NSImageView()
    var activate: (() -> Void)?
    override var isFlipped: Bool { true }
    override func accessibilityPerformPress() -> Bool { activate?(); return activate != nil }
    override func layout() {
        super.layout()
        let side = bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        photo.frame = CGRect(x: 0, y: 0, width: side, height: side)
        CATransaction.commit()
        caption.frame = CGRect(x: 0, y: side + 2, width: side, height: GalleryMetrics.captionHeight - 2)
        dots.frame = CGRect(origin: CGPoint(x: 6, y: side - dots.intrinsicContentSize.height - 6), size: dots.intrinsicContentSize)
        check.frame = CGRect(x: side - 26, y: 6, width: 20, height: 20)
    }
}

final class ThumbnailGalleryItem: NSCollectionViewItem {
    static let reuse = NSUserInterfaceItemIdentifier("thumbnailGallery.item")
    private let tile = GalleryTile()
    private var unsubscribe: (() -> Void)?
    private var binding: UUID?
    private var dimensions = CGSize.zero
    private var requested: CGFloat = 0
    private var image: CGImage?
    private(set) var position = -1

    override func loadView() {
        view = tile
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 6
        tile.photo.masksToBounds = true
        tile.photo.cornerRadius = 5
        tile.photo.backgroundColor = NSColor.gray.withAlphaComponent(0.1).cgColor
        tile.photo.actions = ["contents": NSNull(), "contentsGravity": NSNull()]
        tile.layer?.addSublayer(tile.photo)
        tile.caption.alignment = .center
        tile.caption.lineBreakMode = .byTruncatingMiddle
        tile.caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        tile.check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        tile.check.contentTintColor = .white
        tile.check.wantsLayer = true
        tile.check.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        tile.check.layer?.cornerRadius = 10
        for subview in [tile.caption, tile.dots, tile.check] as [NSView] { tile.addSubview(subview) }
        tile.setAccessibilityElement(true)
        tile.setAccessibilityRole(.button)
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
            duration = Video.isVideo(file.url) ? Video.cachedMeta(file.url)?.duration : nil
            dimensions = file.pixelSize ?? .zero
            tile.dots.colors = file.tagColors.colors
            if let hit = ImageLoader.shared.cachedThumb(for: file.url, stamp: file.thumbnailStamp, minimum: 0) { show(hit) }
        case .photos(let assets, _, let picks):
            let asset = assets.item(at: index)
            title = String(index + 1)
            marked = picks.isPicked(asset.id)
            duration = asset.videoDuration
            dimensions = asset.pixelSize
            tile.dots.colors = picks.color(of: asset.id).map { [$0] } ?? []
        }
        let label = (current == index ? "●  " : "") + (marked ? "✓  " : "") + title + (duration.map { "  " + Video.timeText($0) } ?? "")
        tile.caption.stringValue = label
        tile.toolTip = title
        tile.setAccessibilityLabel(label)
        tile.needsLayout = true
    }

    func highlight(focused: Bool, selected: Bool, fill: Bool) {
        tile.check.isHidden = !selected
        tile.setAccessibilitySelected(selected)
        tile.layer?.borderWidth = focused ? 3 : 0
        tile.layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        tile.layer?.backgroundColor = selected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25).cgColor : nil
        tile.photo.contentsGravity = fill ? .resizeAspectFill : .resizeAspect
    }

    func load(using pool: ThumbnailGalleryRequests, edge: CGFloat, fill: Bool) {
        guard position >= 0, edge.isFinite, edge > 0 else { return }
        let short = min(dimensions.width, dimensions.height), long = max(dimensions.width, dimensions.height)
        let ratio = fill && short > 0 && long.isFinite ? long / short : 1
        let pixels = min(ExtDiskCache.maxPreviewEdge, ceil(edge * ratio))
        guard pixels > requested else { return }
        requested = pixels
        unsubscribe?()
        let token = UUID()
        binding = token
        unsubscribe = pool.request(.init(index: position, pixels: pixels)) { [weak self, weak pool] preview in
            guard let self, self.binding == token else { return }
            guard let preview else {
                self.binding = nil
                self.requested = 0
                return
            }
            self.show(preview)
            if self.dimensions == .zero {
                self.dimensions = CGSize(width: preview.width, height: preview.height)
                if fill {
                    DispatchQueue.main.async { [weak self, weak pool] in
                        guard let self, let pool, self.binding == token else { return }
                        self.load(using: pool, edge: edge, fill: fill)
                    }
                }
            }
        }
    }

    private func show(_ preview: CGImage) {
        if let image, max(image.width, image.height) > max(preview.width, preview.height) { return }
        image = preview
        tile.photo.contents = preview
    }

    func clear() {
        binding = nil
        unsubscribe?()
        unsubscribe = nil
        position = -1
        requested = 0
        image = nil
        tile.photo.contents = nil
        tile.caption.stringValue = ""
        tile.toolTip = nil
        tile.setAccessibilityLabel(nil)
        tile.activate = nil
        tile.dots.colors = []
        tile.check.isHidden = true
    }

    override func prepareForReuse() { super.prepareForReuse(); clear() }
}
