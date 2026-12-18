#if DEBUG
import AppKit
import Photos

final class SynchronousThumbnailLibrary: FakeLibrary {
    var earlyResult: LibraryImageResult?
    override func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                          resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        let id = super.request(item: item, size: size, version: version, resize: resize, network: network,
                               progress: progress, completion: completion)
        if let earlyResult {
            if case .image = earlyResult { staleAssetIDs.insert(item.id) }
            completion(earlyResult, nil)
        }
        return id
    }
}

extension FilmstripCenterSelfTest {
    private static func exerciseThumbnailOrdering(url: URL, fixtures: URL, check: (Bool, String) -> Void) {
        func image(_ edge: Int) -> CGImage {
            CGContext(data: nil, width: edge, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        }
        let small = image(128), large = image(512)
        let source = SynchronousThumbnailLibrary()
        let pool = ThumbnailGalleryRequests(.photos(FakeAssets(count: 2), source, LibraryPicksState()))
        var callbacks = 0
        let key = ThumbnailGalleryRequests.Key(index: 0, pixels: 512)
        _ = pool.request(key) { _ in callbacks += 1 }
        let first = source.requests[0]
        source.staleAssetIDs.insert(first.asset)
        first.finish(.image(small, final: false))
        check(source.cancelled == [first.token] && pool.inFlight == 0 && callbacks == 1,
              "invalid degraded callback cancels the native request")
        source.staleAssetIDs.removeAll()
        source.earlyResult = .image(small, final: false)
        _ = pool.request(key) { _ in callbacks += 1 }
        check(source.cancelled == [first.token, source.requests[1].token] && pool.inFlight == 0 && callbacks == 2,
              "synchronous invalidation cancels the ID returned afterwards")
        source.earlyResult = nil
        source.staleAssetIDs.removeAll()
        _ = pool.request(key) { _ in callbacks += 1 }
        first.finish(.image(large, final: true))
        check(callbacks == 2 && pool.inFlight == 1, "late final cannot finish a replacement ticket")
        source.requests[2].finish(.image(large, final: true))
        check(callbacks == 3 && pool.inFlight == 0 && source.cancelled.count == 2, "normal final releases without cancellation")

        let original = CGSize(width: 4096, height: 128)
        let diskHit = CGBox(image: large, px: 0, original: original)
        let attempted = CGBox(image: small, px: 640, original: original)
        check(diskHit.satisfiesThumbnail(512) && !diskHit.satisfiesThumbnail(513), "disk hit retains actual pixels")
        check(!CGBox(image: small, px: 0, original: original).satisfiesThumbnail(160), "undersized draft misses")
        for order in [[attempted, diskHit], [diskHit, attempted]] {
            let memory = KeyedCache()
            for box in order { memory.set(box, for: url, cost: 1, preferLarger: true) }
            let hit = memory.object(url)
            check(hit?.image === large && hit?.satisfiesThumbnail(640) == true && hit?.satisfiesThumbnail(641) == false,
                  "retain best pixels and attempted tier in either completion order")
        }
        guard let volume = Volumes.cachedInfo(for: url), let stamp = FolderWatcher.stamp(of: url) else {
            check(false, "missing disk fixture version"); return
        }
        let version = ExtDiskCache.SourceVersion(url: url, volume: volume, stamp: stamp)
        let disk = ExtDiskCache(directory: fixtures.appendingPathComponent(UUID().uuidString))
        disk.debugWhileWritesSuspended {
            for candidate in [small, large, image(3000), image(4000), small] {
                disk.store(candidate, origSize: original, for: version, kind: .thumb)
            }
        }
        disk.debugFlushWrites()
        let cap = ExtDiskCache.maxPreviewEdge
        check(disk.debugScheduledWrites == 1 && disk.debugWrites == 1 &&
              disk.load(for: version, kind: .thumb, minLongEdge: cap)?.encodedLongEdge == Int(cap),
              "one queued writer takes the best capped candidate")
        disk.store(image(3500), origSize: original, for: version, kind: .thumb)
        disk.store(small, origSize: original, for: version, kind: .thumb)
        disk.debugFlushWrites()
        check(disk.debugWrites == 1 && disk.load(for: version, kind: .thumb, minLongEdge: cap + 1) == nil,
              "late smaller and equal capped images cannot replace or overstate disk pixels")
    }

    static func exerciseFolderThumbnails(in fixtures: URL, host: (NSViewController) -> NSWindow,
                                         check: (Bool, String) -> Void) {
        let viewer = ViewerViewController()
        let window = host(viewer)
        defer { window.orderOut(nil) }
        if viewer.filmstripHeight.constant == 0 { viewer.toggleFilmstrip(nil) }
        let collection = viewer.filmstrip.collectionView
        let model = viewer.folder
        let defaults = UserDefaults.standard
        let savedSort = ["sortKey", "sortReversed", "sortFollowsFinder"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedSort { defaults.set(value, forKey: key) } }
        model.sortKey = .name
        model.sortReversed = false
        let dir = fixtures.appendingPathComponent(UUID().uuidString)
        var images: [URL: CGImage] = [:]
        var pending: [() -> Void] = []
        var failDecode = false
        viewer.debugRequestThumb = { url, finish in
            let image = failDecode ? nil : images[url]
            pending.append { finish(image) }
        }
        func write(_ n: Int, _ color: NSColor, in directory: URL? = nil) throws {
            let url = (directory ?? dir).appendingPathComponent("\(n).png")
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: (color.alphaComponent < 1 ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            let image = context.makeImage()!
            let bitmap = NSBitmapImageRep(cgImage: image)
            try bitmap.representation(using: .png, properties: [:])!.write(to: url, options: .atomic)
            images[url] = image
        }
        func reload() {
            collection.reloadData()
            viewer.view.layoutSubtreeIfNeeded()
            collection.layoutSubtreeIfNeeded()
        }
        func deliver(_ step: String) {
            let batch = pending
            pending.removeAll()
            for finish in batch.reversed() {
                finish()
                for case let cell as FilmstripItem in collection.visibleItems() {
                    guard let image = cell.debugThumbnail else { continue }
                    let i = cell.itemIndex
                    check(collection.indexPath(for: cell)?.item == i && model.items.indices.contains(i) &&
                          cell.representedURL == model.items[i].url && cell.representedStamp == model.items[i].thumbnailStamp &&
                          image === images[model.items[i].url], "\(step) stale thumbnail at \(i)")
                }
            }
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try write(1, .red)
            try write(2, .green)
            try write(3, .blue)
            check(model.open(url: dir), "open thumbnail fixtures")
            reload()
            check(pending.count == 3, "queued three thumbnails (\(pending.count))")
            try write(0, .yellow)
            _ = model.syncWithDisk(removing: false)
            check(model.items.map { $0.url.lastPathComponent } == ["0.png", "1.png", "2.png", "3.png"],
                  "insertion shifts every original row")
            deliver("insert")
            check(pending.count == 3, "retry each shifted visible cell once (\(pending.count))")
            deliver("retry")
            func filled(_ step: String) {
                let cells = collection.visibleItems().compactMap { $0 as? FilmstripItem }
                check(!cells.isEmpty && cells.allSatisfy {
                    model.items.indices.contains($0.itemIndex) && $0.debugThumbnail != nil
                } && pending.isEmpty, "\(step) visible cells filled (\(cells.count) visible, \(model.count) photos, \(pending.count) pending)")
            }
            filled("insert")
            reload()
            model.sortReversed.toggle()
            model.resort(keeping: nil)
            deliver("reverse")
            check(pending.count == 4, "reverse retries four requests")
            deliver("reverse retry")
            filled("reverse")
            reload()
            let replaced = dir.appendingPathComponent("2.png")
            try write(2, .purple)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12345)],
                                                  ofItemAtPath: replaced.path)
            check(model.takeModifiedOutside().changed.contains(replaced), "detect same-path replacement")
            deliver("replace")
            check(pending.count == 1, "only replaced thumbnail retries")
            deliver("replace retry")
            filled("replace")
            reload()
            let originalStamp = FolderWatcher.stamp(of: replaced)
            let previousBytes = try Data(contentsOf: replaced)
            let previousPixels = images[replaced]
            try write(2, .orange)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12345)],
                                                  ofItemAtPath: replaced.path)
            let replacementStamp = FolderWatcher.stamp(of: replaced)
            check(originalStamp?.size == replacementStamp?.size && originalStamp?.modified == replacementStamp?.modified &&
                  originalStamp?.fileID != replacementStamp?.fileID && model.takeModifiedOutside().replaced.contains(replaced),
                  "same-size replacement with preserved modification time changes file identity")
            deliver("preserved timestamp")
            check(pending.count == 1, "only the replaced file identity retries")
            deliver("preserved timestamp retry")
            filled("preserved timestamp")
            reload()
            let priorPixels = images[replaced]
            let handle = try FileHandle(forWritingTo: replaced)
            try handle.write(contentsOf: previousBytes)
            try handle.close()
            images[replaced] = previousPixels
            check(images[replaced] !== priorPixels, "in-place edit uses different pixels")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12345)],
                                                  ofItemAtPath: replaced.path)
            let edits = model.takeModifiedOutside()
            check(FolderWatcher.stamp(of: replaced)?.fileID == replacementStamp?.fileID &&
                  edits.changed.contains(replaced) && !edits.replaced.contains(replaced),
                  "in-place rewrite invalidates pixels without dropping selection")
            deliver("in-place")
            check(pending.count == 1, "only the rewritten photo retries")
            deliver("in-place retry")
            filled("in-place")
            reload()
            let partner = dir.appendingPathComponent("1.png")
            let selected = Set(model.items.indices.compactMap { index in
                [replaced, partner].contains(model.items[index].url) ? IndexPath(item: index, section: 0) : nil
            })
            collection.selectionIndexPaths = selected
            try write(2, .magenta)
            try write(1, .clear)
            NotificationCenter.default.post(name: Notification.Name("FlipicPhotosOverwritten"), object: [replaced, partner])
            collection.layoutSubtreeIfNeeded()
            check([replaced, partner].allSatisfy { url in
                model.items.first { $0.url == url }?.thumbnailStamp == FolderWatcher.stamp(of: url)
            }, "overwrite updates both versions before reloading cells")
            check(selected.count == 2 && collection.selectionIndexPaths == selected,
                  "overwriting selected photos preserves the export selection")
            deliver("overwrite")
            filled("overwrite")
            let savedGrid = ZoomableImageView.showsTransparencyGrid
            let current = model.current?.url
            for enabled in [!savedGrid, savedGrid] {
                ZoomableImageView.showsTransparencyGrid = enabled
                SettingsWindowController.notify(.transparencyGrid)
                collection.layoutSubtreeIfNeeded()
                deliver("transparency grid")
                let cells = collection.visibleItems().compactMap { $0 as? FilmstripItem }
                check(cells.first { $0.representedURL == partner }?.debugChecker == enabled &&
                      cells.first { $0.representedURL == replaced }?.debugChecker == false,
                      "transparency grid \(enabled) updates only the transparent thumbnail")
                check(collection.selectionIndexPaths == selected && model.current?.url == current &&
                      Set(viewer.actionURLs) == [partner, replaced], "transparency grid \(enabled) preserves the selected photos and current image")
            }
            reload()
            try FileManager.default.removeItem(at: dir.appendingPathComponent("3.png"))
            _ = model.syncWithDisk(removing: true)
            deliver("delete")
            reload()
            deliver("delete retry")
            filled("delete")

            failDecode = true
            reload()
            deliver("failed decode")
            check(pending.count == 3, "each missing cell retries once")
            deliver("failed retry")
            check(pending.isEmpty, "permanent failures do not loop")
            failDecode = false
            reload()
            let first = IndexPath(item: 0, section: 0)
            if let cell = collection.item(at: first) as? FilmstripItem, let oldRequest = cell.thumbnailRequest {
                model.sortReversed.toggle()
                model.resort(keeping: nil)
                viewer.collectionView(collection, didEndDisplaying: cell, forRepresentedObjectAt: first)
                check(oldRequest.isCancelled && cell.representedURL == nil && cell.thumbnailRequest == nil,
                      "leaving the screen cancels the cell's original request after reorder")
                viewer.collectionView(collection, willDisplay: cell, forRepresentedObjectAt: first)
                deliver("redisplay")
                deliver("redisplay retry")
                filled("redisplay")
            } else { check(false, "missing pending cell for display lifecycle") }

            for i in 4...32 { try write(i, .brown) }
            _ = model.syncWithDisk(removing: false)
            reload()
            deliver("before fast scroll")
            let strip = viewer.filmstrip
            strip.scrollTo(index: 0)
            strip.contentView.scroll(to: NSPoint(x: 720, y: 0))
            strip.contentView.scroll(to: NSPoint(x: 600, y: 0))
            reload()
            check(strip.isFastScrolling && pending.isEmpty, "fast scroll defers uncached visible cells")
            let deadline = Date(timeIntervalSinceNow: 2)
            while strip.isFastScrolling && Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            check(!strip.isFastScrolling && pending.count == collection.visibleItems().count,
                  "settling requests each missing visible thumbnail once")
            deliver("settled scroll")
            filled("settled scroll")

            reload()
            let other = fixtures.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try write(0, .orange, in: other)
            strip.scrollTo(index: 0)
            viewer.open(url: other)
            viewer.view.layoutSubtreeIfNeeded()
            collection.layoutSubtreeIfNeeded()
            deliver("switch folder")
            filled("switch folder")

            let url = dir.appendingPathComponent("0.png")
            let loader = ImageLoader.shared
            let before = FolderWatcher.stamp(of: url)
            let original = loader.thumb(for: url, stamp: before)
            try write(0, .cyan)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 54321)],
                                                  ofItemAtPath: url.path)
            let after = FolderWatcher.stamp(of: url)
            check(before != after && original != nil && loader.cachedThumb(for: url, stamp: before) === original,
                  "cached pixels carry the version used to decode them")
            check(loader.cachedThumb(for: url, stamp: after) == nil, "replacement misses the old memory thumbnail")
            let fresh = loader.thumb(for: url, stamp: after)
            check(loader.cachedThumb(for: url, stamp: after, minimum: 1024) === fresh && fresh != nil,
                  "full-size tiny original satisfies larger tiers")
            exerciseThumbnailOrdering(url: url, fixtures: fixtures, check: check)
            if let original, let fresh {
                let cache = KeyedCache()
                cache.set(CGBox(image: fresh, px: 128, thumbnailStamp: after), for: url, cost: 4)
                cache.set(CGBox(image: original, px: 128, thumbnailStamp: before), for: url, cost: 4)
                check(cache.object(url, stamp: after)?.image === fresh && cache.object(url, stamp: before) == nil,
                      "late decode cannot displace the replacement in memory")
            }
            let pixel = fresh.flatMap { NSBitmapImageRep(cgImage: $0).colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) }
            check((pixel?.greenComponent ?? 0) > 0.9 && (pixel?.blueComponent ?? 0) > 0.9 &&
                  (pixel?.redComponent ?? 1) < 0.1, "replacement decodes cyan pixels at the same path")
        } catch { check(false, "thumbnail fixtures: \(error)") }
    }
}
#endif
