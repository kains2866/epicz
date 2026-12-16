import AppKit

struct GalleryMetrics {
    static let gap: CGFloat = 12
    static let captionHeight: CGFloat = ceil(NSFont.smallSystemFontSize * 2)
    let width: CGFloat
    let columns: Int
    let count: Int
    let edge: CGFloat
    let inset: CGFloat
    let pitch: CGFloat
    let height: CGFloat

    init?(width: CGFloat, preferred: CGFloat, count: Int) {
        let gap = Self.gap
        guard count > 0, width.isFinite, width > gap * 2, preferred.isFinite, preferred >= 1,
              let capacity = Int(exactly: floor((width - gap) / (preferred + gap))) else { return nil }
        self.width = width
        columns = min(count, max(1, capacity))
        self.count = count
        edge = min(preferred, width - gap * 2)
        inset = (width - CGFloat(columns) * (edge + gap) + gap) / 2
        pitch = edge + Self.captionHeight + gap
        height = CGFloat((count - 1) / columns + 1) * pitch + gap
        guard height.isFinite, height < CGFloat(Int.max) else { return nil }
    }

    func frame(_ index: Int) -> CGRect {
        CGRect(x: inset + CGFloat(index % columns) * (edge + Self.gap),
               y: Self.gap + CGFloat(index / columns) * pitch,
               width: edge, height: edge + Self.captionHeight)
    }

    func indices(in rect: CGRect) -> Range<Int> {
        let region = rect.intersection(CGRect(x: rect.minX, y: 0, width: rect.width, height: height))
        guard !region.isEmpty, let first = Int(exactly: floor(region.minY / pitch)),
              let last = Int(exactly: floor(region.maxY / pitch)) else { return 0..<0 }
        let finalRow = (count - 1) / columns
        guard first <= finalRow else { return 0..<0 }
        return first * columns ..< (last >= finalRow ? count : (last + 1) * columns)
    }
}

final class ThumbnailGalleryLayout: NSCollectionViewLayout {
    private(set) var metrics: GalleryMetrics?
    var preferred: CGFloat = 0 { didSet { if preferred != oldValue { invalidateLayout() } } }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        metrics = GalleryMetrics(width: cv.bounds.width, preferred: preferred,
                                 count: cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0)
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: collectionView?.bounds.width ?? 0, height: metrics?.height ?? 0)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        // AppKit can already have resized the collection when it asks about the new bounds.
        metrics?.width != newBounds.width
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard let metrics else { return [] }
        return metrics.indices(in: rect).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at path: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard let metrics, path.section == 0, (0..<metrics.count).contains(path.item) else { return nil }
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: path)
        attributes.frame = metrics.frame(path.item)
        return attributes
    }
}
