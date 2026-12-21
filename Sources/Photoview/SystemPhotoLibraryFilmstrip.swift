import AppKit

/// PhotoKit requests follow the lifetime of displayed collection items. Only the current
/// snapshot and visible thumbnails are retained by the viewer.
final class SystemPhotoLibraryFilmstrip: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onNativeSelection: ((Set<IndexPath>, Int?) -> Void)?
    var onPermissionChanged: (() -> Void)?
    var onTimelineNavigate: ((Int) -> Void)?
    private(set) var dateGroups: [LibraryDateGroup] = []
    private let strip: FilmstripView
    private let source: SystemLibraryProviding
    private var assets: LibraryAssets?
    private var picks = LibraryPicksState()
    private var viewportBeforeValidation: CGFloat?
    private var pendingChanges: Set<String>?
    private static let identifier = NSUserInterfaceItemIdentifier("LibraryThumbnail")

    private final class Thumbnail {
        var request: Int32?
        var validation: DispatchWorkItem?
        var receivedImage = false
    }
    private var pending: [ObjectIdentifier: Thumbnail] = [:]

    @MainActor
    init(strip: FilmstripView, source: SystemLibraryProviding) {
        self.strip = strip
        self.source = source
        super.init()
        strip.onTimelineNavigate = { [weak self] index in self?.onTimelineNavigate?(index) }
        let collection = strip.collectionView
        collection.register(FilmstripItem.self, forItemWithIdentifier: Self.identifier)
        collection.dataSource = self
        collection.delegate = self
    }

    @MainActor
    func beginValidation(changedIDs: Set<String>?, at index: Int) {
        guard let changedIDs, assets != nil, source.permission == .allowed else {
            replace(with: nil, preservingViewportAt: index)
            return
        }
        strip.collectionView.invalidatePendingDrag(keepingPlainClickAt: index)
        pendingChanges = (pendingChanges ?? []).union(changedIDs)
    }

    @MainActor @discardableResult
    func replace(with assets: LibraryAssets?, preservingViewportAt index: Int? = nil) -> Bool {
        let changes = pendingChanges
        pendingChanges = nil
        if let changes, let old = self.assets, let assets, old.count == assets.count {
            self.assets = assets
            let collection = strip.collectionView
            collection.invalidatePendingDrag(keepingPlainClickAt: index)
            for case let cell as FilmstripItem in collection.visibleItems() {
                let i = cell.itemIndex
                guard (0..<assets.count).contains(i) else { continue }
                let item = assets.item(at: i)
                let previous = old.item(at: i)
                guard changes.contains(item.id) || previous != item else { continue }
                // Keep the same asset's pixels until its replacement arrives, never across a reorder.
                if previous.id != item.id { cell.setThumbnail(nil) }
                requestThumbnail(for: cell, asset: item, index: i)
            }
            return index != nil
        }
        if index != nil, self.assets != nil {
            viewportBeforeValidation = strip.contentView.bounds.minX
        } else if index == nil {
            viewportBeforeValidation = nil
        }
        strip.collectionView.invalidatePendingDrag(keepingPlainClickAt: index)
        discardThumbnails()
        self.assets = assets
        dateGroups = []
        strip.setTimelineGroups([])
        strip.collectionView.selectionIndexPaths = []
        strip.collectionView.reloadData()
        if assets != nil, let index, let offset = viewportBeforeValidation {
            strip.restoreViewport(offset, for: index)
            viewportBeforeValidation = nil
            return true
        }
        return false
    }

    @MainActor
    func updateDateGroups(_ groups: [LibraryDateGroup]) {
        dateGroups = groups
        strip.setTimelineGroups(groups.map { FolderDateGroup(date: $0.date, indices: $0.indices, title: $0.title) })
    }

    @MainActor
    func reloadThumbnails() {
        let collection = strip.collectionView
        let selection = collection.selectionIndexPaths
        discardThumbnails()
        collection.reloadData()
        collection.selectionIndexPaths = selection
    }

    @MainActor
    private func discardThumbnails() {
        let previous = pending
        pending.removeAll()
        for thumbnail in previous.values {
            thumbnail.validation?.cancel()
            thumbnail.validation = nil
            if let request = thumbnail.request { source.cancel(request) }
        }
        for case let item as FilmstripItem in strip.collectionView.visibleItems() {
            item.setThumbnail(nil)
        }
    }

    @MainActor func updatePicks(_ state: LibraryPicksState) {
        picks = state
        guard let assets else { return }
        for case let cell as FilmstripItem in strip.collectionView.visibleItems() {
            guard (0..<assets.count).contains(cell.itemIndex) else { continue }
            applyPicks(to: cell, id: assets.item(at: cell.itemIndex).id)
        }
    }

    private func applyPicks(to cell: FilmstripItem, id: String) {
        cell.setMarked(picks.isPicked(id))
        cell.setTagColors(TagColorSet(picks.color(of: id).map { [$0] } ?? []))
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        assets?.count ?? 0
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.identifier, for: path)
        if let cell = item as? FilmstripItem {
            cell.itemIndex = path.item
            cell.setThumbnail(nil)
            cell.setDuration(nil)
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        guard let cell = item as? FilmstripItem, let assets, path.item < assets.count else { return }
        guard source.permission == .allowed else {
            // Reloading a collection inside its own display delegate would be reentrant.
            DispatchQueue.main.async { [weak self] in self?.onPermissionChanged?() }
            return
        }
        requestThumbnail(for: cell, asset: assets.item(at: path.item), index: path.item)
    }

    @MainActor
    private func requestThumbnail(for cell: FilmstripItem, asset: LibraryImageItem, index: Int) {
        let key = ObjectIdentifier(cell)
        cancelThumbnail(key)
        let thumbnail = Thumbnail()
        pending[key] = thumbnail
        let size = FilmstripView.thumbPixel
        applyPicks(to: cell, id: asset.id)
        cell.setDuration(asset.videoDuration)
        thumbnail.request = source.request(item: asset, size: CGSize(width: size, height: size),
                                           network: false, progress: { _ in }) { [weak self, weak cell] result in
            guard let self, self.pending[key] === thumbnail, let cell, cell.itemIndex == index else { return }
            guard self.source.permission == .allowed else {
                self.pending.removeValue(forKey: key)
                self.onPermissionChanged?()
                return
            }
            let isFinal = if case let .image(_, final) = result { final } else { true }
            let apply: (Bool) -> Void = { [weak self, weak cell] valid in
                guard let self, let cell, self.pending[key] === thumbnail, cell.itemIndex == index else { return }
                guard self.source.permission == .allowed else {
                    self.pending.removeValue(forKey: key)
                    cell.setThumbnail(nil)
                    self.onPermissionChanged?()
                    return
                }
                guard let assets = self.assets, index < assets.count, assets.item(at: index) == asset,
                      self.pendingChanges?.contains(asset.id) != true else {
                    self.pending.removeValue(forKey: key)
                    return
                }
                guard valid else {
                    self.pending.removeValue(forKey: key)
                    cell.setThumbnail(nil)
                    return
                }
                if case let .image(image, final) = result {
                    cell.setThumbnail(image)
                    thumbnail.receivedImage = true
                    if !final { return }
                } else if !thumbnail.receivedImage {
                    cell.setThumbnail(nil)
                }
                self.pending.removeValue(forKey: key)
            }
            if asset.isVideo, !isFinal {
                if case let .image(image, _) = result {
                    cell.setThumbnail(image)
                    thumbnail.receivedImage = true
                }
            } else if asset.isVideo {
                thumbnail.validation = self.source.validateGalleryItem(asset, completion: { valid in
                    thumbnail.validation = nil
                    apply(valid)
                })
            } else {
                apply(true)
            }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt path: IndexPath) {
        cancelThumbnail(ObjectIdentifier(item))
        (item as? FilmstripItem)?.setThumbnail(nil)
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        onNativeSelection?(collectionView.selectionIndexPaths, indexPaths.map(\.item).min())
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        onNativeSelection?(collectionView.selectionIndexPaths, indexPaths.map(\.item).min())
    }

    private func cancelThumbnail(_ key: ObjectIdentifier) {
        if let thumbnail = pending.removeValue(forKey: key) {
            if let request = thumbnail.request { source.cancel(request) }
            thumbnail.validation?.cancel()
            thumbnail.validation = nil
        }
    }
}
