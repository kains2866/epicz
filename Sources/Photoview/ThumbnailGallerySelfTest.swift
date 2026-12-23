#if DEBUG
import AppKit
import AVFoundation

@MainActor
enum ThumbnailGallerySelfTest {
    static func run(in fixtures: URL) async -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ ok: Bool, _ message: String) {
            checks += 1
            if !ok { failures += 1; NSLog("GALLERY FAIL %@", message) }
        }
        check(NSApp.mainMenu != nil, "real main menu installed")
        check(abs(GallerySlider.snapped(0.38) - 0.4) < 1e-9 && GallerySlider.snapped(0.12) == 0.1,
              "mouse tracking snaps to the nearest grid increment")
        check(GallerySlider.snapped(1.0999) == 1 && GallerySlider.snapped(1.1) == 1.1,
              "snapping never opens a photo short of the endpoint")
        for name in ["pair.dng", "LIVE_0001.jpg", "LIVE_0001.mov", "independent-video.mp4"] {
            check(FileManager.default.isReadableFile(atPath: fixtures.appendingPathComponent(name).path), name)
        }
        for width: CGFloat in [0, .nan, .infinity, .greatestFiniteMagnitude, .leastNonzeroMagnitude] {
            check(GalleryMetrics(width: width, preferred: 180, count: 12) == nil, "invalid width")
        }
        for width: CGFloat in [60, 240, 721, 1260] {
            guard let grid = GalleryMetrics(width: width, preferred: 180, count: 29) else {
                check(false, "grid for valid viewport"); continue
            }
            check(grid.frame(28).maxY <= grid.height && grid.frame(grid.columns - 1).maxX <= width, "grid bounds")
            check(grid.frame(grid.columns).minX == grid.frame(0).minX, "row alignment")
        }
        var selection = GallerySelection(current: 1, selected: [])
        selection.pick(3, modifiers: .shift)
        check(selection.selected == IndexSet(integersIn: 1...3), "range selection")
        selection.pick(2, modifiers: .command)
        check(selection.committed(to: 3) == [1, 3] && selection.committed(to: 2) == [2], "open inside/outside group")
        var arrows = GallerySelection(current: 2, selected: [1, 2], anchor: 1)
        arrows.move(to: 3, extending: false)
        check(arrows.selected == [3] && arrows.focus == 3 && arrows.anchor == nil && arrows.committed(to: 3) == arrows.selected,
              "plain arrow selects its Return target immediately")
        arrows.move(to: 2, extending: true)
        arrows.move(to: 1, extending: true)
        check(arrows.anchor == 3 && arrows.focus == 1 && arrows.selected == [1, 2, 3], "Shift arrows keep a stable anchor")
        let files = (0...4).map { ImageItem(url: fixtures.appendingPathComponent(String($0)),
                                            modified: Date(timeIntervalSince1970: 100), fileID: UInt64($0 + 1)) }
        selection.selectAll(count: 4)
        let old = Array(files.prefix(4))
        let next = selection.reconcileFolder(from: old, to: [files[4], files[3], files[1]])
        check(next?.focus == 1 && next?.selected == [1, 2], "select all excludes inserts after reorder")
        let replaced = selection.reconcileFolder(from: old, to: [files[4]])
        check(replaced?.selected == [0] && replaced?.anchor == nil, "lost selection starts a fresh single selection at the fallback")
        var changed = files
        changed[3].fileID = 42
        changed[2].changed = Date()
        changed[0].modified = nil
        let survivors = selection.reconcileFolder(from: old, to: changed)
        check(survivors?.selected == [1] && survivors?.focus == 1 && survivors?.anchor == nil,
              "replacement, in-place edit and missing version lose membership and anchor")
        check(selection.reconcileFolder(from: changed, to: changed)?.selected.contains(0) == false,
              "two absent stamps do not prove identity")
        let many = (0..<50000).map { ImageItem(url: fixtures.appendingPathComponent("large-\($0)"),
                                                modified: files[0].modified, fileID: UInt64($0 + 1)) }
        let queue = OperationQueue()
        let unknown = GallerySnapshot.folder(changed, queue)
        check(!unknown.matches(0, in: unknown, at: 0), "commit rejects a pair of unknown versions")
        let filtered = ThumbnailGalleryView(snapshot: .folder(old, queue), selection: selection, offset: nil)
        filtered.replace(.folder([files[4], files[1]], queue), current: 1)
        check(hasCount(filtered, 1, 2), "filtered folder counts surviving members and visible items")
        filtered.replace(.folder([files[4]], queue), current: 0)
        check(hasCount(filtered, 1, 1), "the count reflects the new fallback selection")
        var exitedEmpty = false
        filtered.onExit = { exitedEmpty = $0 == nil }
        filtered.replace(.folder([], queue), current: 0)
        check(exitedEmpty, "an empty refresh exits instead of leaving the grid suspended")
        filtered.suspend()
        let stoppedQueue = OperationQueue()
        stoppedQueue.isSuspended = true
        let cancelledPool = ThumbnailGalleryRequests(.folder(old, stoppedQueue))
        let localKey = ThumbnailGalleryRequests.Key(index: 0, pixels: 128)
        _ = cancelledPool.request(localKey) { _ in }
        stoppedQueue.cancelAllOperations()
        stoppedQueue.isSuspended = false
        for _ in 0..<100 where cancelledPool.inFlight > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        stoppedQueue.isSuspended = true
        let releaseNew = cancelledPool.request(localKey) { _ in }
        check(cancelledPool.inFlight == 1 && stoppedQueue.operationCount == 1, "external cancellation leaves no cached failure")
        releaseNew()
        stoppedQueue.isSuspended = false
        let large = ThumbnailGalleryView(snapshot: .folder(many, queue), selection: .init(current: 1, selected: []), offset: nil)
        let reversed = Array(many.reversed())
        large.selectAll(nil)
        var release: CheckedContinuation<Void, Never>?
        large.debugBeforeInstall = { await withCheckedContinuation { release = $0 } }
        let start = CACurrentMediaTime()
        large.replace(.folder(reversed, queue), current: 0)
        let submitted = CACurrentMediaTime()
        let stale = large.debugReconciliation
        for _ in 0..<500 where release == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(release != nil, "old projection computed and paused before installation")
        large.debugBeforeInstall = nil
        let latest = CACurrentMediaTime()
        large.replace(.folder([files[0]] + many, queue), current: 2)
        check(large.selection.focus == 1, "large refresh returns before installing selection")
        await large.debugReconciliation?.value
        release?.resume()
        await stale?.value
        check(large.selection.focus == 2 && large.selection.selected == IndexSet(integersIn: 1...50000),
              "latest projection wins and excludes new item")
        NSLog("GALLERY 50k submit=%.3f ms latest installation=%.3f ms", (submitted-start)*1000, (CACurrentMediaTime()-latest)*1000)
        let expand = CACurrentMediaTime()
        let paths = Set(large.selection.committed(to: 2).map { IndexPath(item: $0, section: 0) })
        NSLog("GALLERY 50k expand paths=%.3f ms", (CACurrentMediaTime()-expand)*1000)
        check(paths.count == 50000 && !paths.contains(IndexPath(item: 0, section: 0)), "viewer batch excludes inserted file")
        var staleOpens = 0
        large.onExit = { _ in staleOpens += 1 }
        large.openFocused()
        let oldCommit = large.debugCommit
        large.replace(.folder(reversed, queue), current: 0)
        await oldCommit?.value
        check(staleOpens == 0, "a newer projection cancels a pending folder commit")
        let cancelled = large.debugReconciliation
        large.suspend()
        await cancelled?.value
        check(large.snapshot.count == 50001, "suspend invalidates pending refresh")
        let zoom = ThumbnailGalleryView(snapshot: .folder(many, queue), selection: .init(current: 1, selected: []), offset: nil)
        zoom.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        zoom.layoutSubtreeIfNeeded()
        var opened: Int?
        zoom.onExit = { opened = $0 }
        let savedSize = GalleryPreferences.size
        GalleryPreferences.size = 1
        SettingsWindowController.notify(.gallery)
        zoom.larger()
        zoom.larger()
        check(opened == nil && zoom.selection.focus == 1 && GalleryPreferences.size == 1,
              "repeated Plus at the grid limit preserves the selected thumbnail")
        zoom.smaller()
        check(GalleryPreferences.size < 1, "Minus works immediately after reaching the upper limit")
        zoom.larger()
        zoom.beginZoom(at: nil)
        zoom.replace(.folder(reversed, queue), current: 0)
        zoom.updateZoom(by: 0.2)
        zoom.larger()
        zoom.smaller()
        zoom.openFocused()
        check(zoom.trackingZoom && opened == nil, "keyboard zoom cannot release the active gesture")
        zoom.finishZoom()
        zoom.replace(.folder([files[0]] + many, queue), current: 2)
        for _ in 0..<500 where opened == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(opened == 2, "second refresh preserves validated endpoint intent")
        zoom.suspend()
        GalleryPreferences.size = savedSize
        SettingsWindowController.notify(.gallery)
        let source = FakeLibrary()
        let assets = FakeAssets(count: 10000)
        let initial = GallerySnapshot.photos(FakeAssets(count: 4), source, .init())
        let edited = GallerySnapshot.photos(FakeAssets(count: 4, modificationDate: Date()), source, .init())
        check(arrows.reconcileSmallLibrary(from: initial, to: edited)?.selected == [1],
              "same-ID Photos edits lose previous group membership")
        let emptySelection = GallerySnapshot.photos(FakeAssets(count: 1, offset: 20000), source, .init())
        let reselected = await arrows.reconcileLibrary(from: initial, to: emptySelection, batchSize: 1)
        check(reselected?.selected == [0] && arrows.reconcileSmallLibrary(from: initial, to: emptySelection)?.selected == [0],
              "small and batched Photos refreshes select the fallback")
        selection.selectAll(count: assets.count)
        let updated = await selection.reconcileLibrary(from: .photos(FakeAssets(count: 10000), source, .init()),
                                                      to: .photos(FakeAssets(count: 10000, offset: 2), source, .init()), batchSize: 128)
        check(updated?.selected == IndexSet(integersIn: 0..<9998), "large selection resolves against the new projection")
        let pool = ThumbnailGalleryRequests(.photos(assets, source, LibraryPicksState()))
        var callbacks = 0
        let subscriptions = (0..<100).map { index in
            pool.request(.init(index: index, pixels: 512)) { _ in callbacks += 1 }
        }
        let active = pool.inFlight
        check(active > 0 && active < subscriptions.count && assets.reads == active, "bounded native requests")
        check(source.requests.allSatisfy { !$0.network }, "no original downloads")
        let first = source.requests.first
        let unsubscribe = pool.request(.init(index: 0, pixels: 512)) { _ in callbacks += 1 }
        subscriptions[0]()
        check(source.requests.count == active && source.cancelled.isEmpty, "shared request remains subscribed")
        pool.preload([], edge: 512, fill: false, focus: 99)
        first?.finish(.cloud)
        check(source.requests.last?.asset == "99", "a newly focused queued item gets the next available slot")
        first?.finish(.failure)
        unsubscribe()
        check(callbacks == 1 && source.requests.count == active + 1, "single completion and slot release")
        pool.cancelAll()
        source.requests.last?.finish(.failure)
        check(pool.inFlight == 0 && callbacks == 1 && source.cancelled.count == active, "no stale delivery")
        let tile = ThumbnailGalleryItem()
        _ = tile.view
        tile.bind(.photos(assets, source, .init()), at: 0, current: 0, activate: {})
        let before = source.requests.count
        tile.load(using: pool, edge: 160, fill: false)
        tile.load(using: pool, edge: 160, fill: false)
        check(source.requests.count == before + 1, "same-size load coalesces while active")
        let failed = source.requests.last
        failed?.finish(.failure)
        tile.clear()
        tile.bind(.photos(assets, source, .init()), at: 0, current: 0, activate: {})
        tile.load(using: pool, edge: 160, fill: false)
        check(pool.inFlight == 0 && source.requests.count == before + 1, "redisplay keeps failure until manual retry")
        tile.retry()
        failed?.finish(.failure)
        check(source.requests.count == before + 2 && pool.inFlight == 1, "same-size retry survives stale failure")
        tile.clear()
        check(pool.inFlight == 0, "reuse cancels retry")
        let key = ThumbnailGalleryRequests.Key(index: 0, pixels: 160)
        var cancelRetry: (() -> Void)?
        let cancelOriginal = pool.request(key) { _ in cancelRetry = pool.request(key, force: true) { _ in } }
        source.requests.last?.finish(.failure)
        check(pool.inFlight == 1 && cancelRetry != nil, "synchronous retry starts a new ticket")
        cancelOriginal()
        cancelRetry?()
        check(pool.inFlight == 0, "shared retry cancellation releases the slot")
        let timeoutPool = ThumbnailGalleryRequests(.photos(assets, source, .init()), timeoutInterval: 0.01)
        tile.bind(.photos(assets, source, .init()), at: 0, current: 0, activate: {})
        tile.load(using: timeoutPool, edge: 160, fill: false)
        let timedOut = source.requests.last
        try? await Task.sleep(nanoseconds: 60_000_000)
        check(timeoutPool.inFlight == 0 && tile.view.accessibilityCustomActions()?.count == 1, "timeout releases slot and offers retry")
        tile.retry()
        timedOut?.finish(.failure)
        check(timeoutPool.inFlight == 1, "late completion cannot end timeout retry")
        tile.clear()
        await exercisePreviewStates(in: fixtures, check: check)
        await exerciseViewers(in: fixtures, check: check)
        NSLog("GALLERY summary checks=%d failures=%d skipped=0", checks, failures)
        return failures == 0 ? 0 : 1
    }

    private static func exercisePreviewStates(in fixtures: URL, check: (Bool, String) -> Void) async {
        guard let image = NSImage(contentsOf: fixtures.appendingPathComponent("LIVE_0001.jpg"))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil) else { check(false, "preview fixture"); return }
        let source = SynchronousThumbnailLibrary(), assets = FakeAssets(count: 2)
        let warmSource = FakeLibrary()
        let warmPool = ThumbnailGalleryRequests(.photos(assets, warmSource, .init()))
        warmPool.preload([0, 1], edge: 128, fill: true, focus: 0)
        let warmKey = ThumbnailGalleryRequests.Key(index: 0, pixels: 192)
        var hits = 0
        _ = warmPool.request(warmKey) { if case .image(_, final: true) = $0 { hits += 1 } }
        warmSource.requests.first?.finish(.image(image, final: true))
        _ = warmPool.request(warmKey) { if case .image(_, final: true) = $0 { hits += 1 } }
        check(hits == 2 && warmSource.requests.filter { $0.asset == "0" }.count == 1,
              "visible cells join pending preloads and reuse a completed preview")
        warmSource.staleAssetIDs.insert("0")
        var invalidated = false
        _ = warmPool.request(warmKey) { if case .invalidated = $0 { invalidated = true } }
        check(invalidated, "a cached preview still requires current asset identity")
        warmSource.requests.last?.finish(.cloud)
        _ = warmPool.request(.init(index: 1, pixels: 192)) { _ in }
        check(warmSource.requests.filter { $0.asset == "1" }.count == 2, "speculative failures do not poison visible requests")
        warmPool.cancelAll()
        let snapshot = GallerySnapshot.photos(assets, source, .init())
        let pool = ThumbnailGalleryRequests(snapshot)
        let tile = ThumbnailGalleryItem(), twin = ThumbnailGalleryItem()
        func hasPreview() -> Bool { tile.view.layer?.sublayers?.contains { $0.contents as AnyObject? === image } == true }
        func retry() -> NSAccessibilityCustomAction? { tile.view.accessibilityCustomActions()?.first }
        let title = L10n.t("photoLibrary.retry", "重试")
        let loading = L10n.t("photoLibrary.loading", "正在载入…")
        let cloud = L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")
        for item in [tile, twin] {
            _ = item.view
            item.bind(snapshot, at: 0, current: 0, activate: {})
            item.load(using: pool, edge: 140, fill: false)
        }
        check(source.requests.count == 1 && tile.view.accessibilityLabel()?.contains(loading) == true && retry() == nil,
              "shared pending request exposes loading without retry")
        let old = source.requests.first
        old?.finish(.image(image, final: false))
        check(hasPreview() && pool.inFlight == 1 && tile.view.accessibilityLabel()?.contains(loading) == true,
              "a degraded preview remains pending")
        tile.view.setFrameSize(NSSize(width: 160, height: 160 + GalleryMetrics.captionHeight))
        tile.view.layoutSubtreeIfNeeded()
        let photo = tile.view.layer?.sublayers?.first { $0.contents as AnyObject? === image }
        let fit = AVMakeRect(aspectRatio: CGSize(width: image.width, height: image.height),
                             insideRect: CGRect(x: 0, y: 0, width: 160, height: 160))
        check(photo?.frame == fit && photo?.masksToBounds == true, "rounded clip follows the actual fit preview")
        tile.setFill(true)
        check(photo?.frame == CGRect(x: 0, y: 0, width: 160, height: 160), "fill expands the same clip to the square")
        tile.setFill(false)
        check(photo?.frame == fit && hasPreview(), "reversing fill preserves the preview and restores its edges")
        old?.finish(.cloud)
        let action = retry()
        tile.load(using: pool, edge: 140, fill: false)
        tile.load(using: pool, edge: 180, fill: true)
        check(source.requests.count == 1 && retry() != nil, "scroll and resize preserve a cloud result")
        check(hasPreview() && tile.view.accessibilityLabel()?.contains(cloud) == true && action?.name == title &&
              twin.view.accessibilityLabel()?.contains(cloud) == true, "both subscribers retain the preview and distinguish iCloud")
        // A cached folder preview can have all seven Finder tags as well as a retry overlay.
        if let dots = tile.view.subviews.compactMap({ $0 as? TagDotsView }).first {
            dots.colors = TagColor.allCases
            tile.highlight(focused: true, selected: true, fill: false)
            tile.view.setFrameSize(NSSize(width: 96, height: 96 + GalleryMetrics.captionHeight))
            tile.view.layoutSubtreeIfNeeded()
            let badges = tile.view.subviews.filter { !$0.isHidden && ($0 is NSImageView || $0 is NSButton || $0 === dots) }
            let area = CGRect(x: 0, y: 0, width: 96, height: 96)
            check(badges.count == 4 && badges.allSatisfy { badge in
                !badge.frame.isEmpty && area.contains(badge.frame) && !badges.contains { $0 !== badge && $0.frame.intersects(badge.frame) }
            }, "minimum-size previews keep tags, selection, status and retry visible without overlap")
        } else { check(false, "gallery tile color labels") }
        let started = action?.handler?()
        check(source.requests.last?.size.width == 270, "manual retry uses the latest fill size")
        check(started == true && action?.handler?() == false && hasPreview() && retry() == nil &&
              source.requests.count == 2 && !source.requests.contains(where: \.network) && twin.view.accessibilityLabel()?.contains(cloud) == true,
              "accessible retry is local, single-use and scoped to one tile")
        old?.finish(.failure)
        source.requests.last?.finish(.failure)
        let unavailable = L10n.t("gallery.previewFailed", "无法载入预览。")
        tile.load(using: pool, edge: 280, fill: false)
        check(source.requests.count == 2 && retry() != nil, "resize preserves a failed preview until retry")
        check(hasPreview() && tile.view.accessibilityLabel()?.contains(unavailable) == true && retry()?.name == title,
              "failure preserves the existing preview and offers a new retry")
        let button = tile.view.subviews.compactMap { $0 as? NSButton }.first { !$0.isHidden }
        button?.performClick(nil)
        check(source.requests.count == 3 && pool.inFlight == 1, "retry button requests the same photo")
        source.requests.last?.finish(.image(image, final: true))
        check(hasPreview() && retry() == nil && button?.isHidden == true && tile.view.accessibilityLabel()?.contains(unavailable) == false,
              "final preview clears the retry controls")
        tile.load(using: pool, edge: 320, fill: false)
        source.permission = .denied
        source.requests.last?.finish(.image(image, final: false))
        check(!hasPreview() && pool.inFlight == 0 && retry() == nil, "permission loss removes pixels and retry")
        source.permission = .allowed
        source.earlyResult = .failure
        tile.bind(snapshot, at: 1, current: 0, activate: {})
        tile.load(using: pool, edge: 128, fill: false)
        source.earlyResult = nil
        check(pool.inFlight == 0 && retry()?.handler?() == true && pool.inFlight == 1,
              "synchronous failure leaves a usable retry after the request ID arrives")
        tile.clear()
        check(pool.inFlight == 0 && source.requests.last.map { source.cancelled.contains($0.token) } == true,
              "reuse cancels the replacement request after synchronous failure")
        tile.bind(snapshot, at: 1, current: 0, activate: {})
        tile.load(using: pool, edge: 128, fill: false)
        source.requests.last?.finish(.image(image, final: false))
        source.staleAssetIDs.insert("1")
        source.requests.last?.finish(.cloud)
        check(!hasPreview() && pool.inFlight == 0 && retry() == nil, "changed asset identity discards the draft even on a cloud result")
        let stale = twin.view.accessibilityCustomActions()?.first
        let folder = GallerySnapshot.folder([ImageItem(url: fixtures.appendingPathComponent("missing.jpg"))], OperationQueue())
        twin.bind(folder, at: 0, current: 0, activate: {})
        check(stale?.handler?() == false && twin.view.accessibilityCustomActions()?.isEmpty != false &&
              twin.view.accessibilityLabel()?.contains(cloud) == false, "a reused tile rejects the old source's retry action")
        let local = ThumbnailGalleryRequests(folder)
        twin.load(using: local, edge: 128, fill: false)
        for _ in 0..<200 where local.inFlight > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(twin.view.accessibilityLabel()?.contains(unavailable) == true && twin.view.accessibilityCustomActions()?.first?.handler?() == true &&
              local.inFlight == 1, "folder decode failures can retry the bound file")
        tile.clear()
        twin.clear()
        check(local.inFlight == 0, "clearing a folder tile cancels its retry")
    }

    private static func hasCount(_ panel: ThumbnailGalleryView, _ selected: Int, _ total: Int) -> Bool {
        let expected = L10n.f("mm.selectedCount", "已选 %1$d / %2$d 张", selected, total)
        let focus = panel.selection.focus + 1
        let text = selected == 1 ? L10n.f("photoLibrary.position", "%d / %d", focus, total) : expected
        let controls = panel.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
        let label = controls.compactMap { $0 as? NSTextField }.first { $0.stringValue == text }
        guard let label, label.isAccessibilityElement(), label.accessibilityRole() == .staticText,
              label.accessibilityValueDescription() == expected,
              label.accessibilityLabel() == L10n.f("gallery.focus", "焦点在第 %d 项", focus) else { return false }
        guard panel.window != nil else { return true }
        panel.layoutSubtreeIfNeeded()
        guard let slider = controls.compactMap({ $0 as? NSSlider }).first, slider.window != nil, slider.bounds.width >= 64 else { return false }
        return !label.isHiddenOrHasHiddenAncestor && label.window != nil && label.bounds.width >= floor(label.intrinsicContentSize.width)
    }

    private static func exerciseViewers(in fixtures: URL, check: (Bool, String) -> Void) async {
        func host(_ viewer: NSViewController) -> NSWindow {
            let window = NSWindow(contentViewController: viewer)
            window.setContentSize(NSSize(width: 840, height: 580))
            window.alphaValue = 0
            window.orderBack(nil)
            viewer.view.layoutSubtreeIfNeeded()
            return window
        }
        func capture(_ panel: ThumbnailGalleryView, named name: String) {
            guard let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { return }
            panel.cacheDisplay(in: panel.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: fixtures.appendingPathComponent(name + ".png"))
        }
        func waitForCells(_ panel: ThumbnailGalleryView) async {
            for _ in 0..<60 {
                if !panel.visibleIndices.isEmpty { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            check(!panel.visibleIndices.isEmpty, "collection shows cells")
        }
        func pressReturn(_ window: NSWindow) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: "\r",
                                               charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { return }
            window.firstResponder?.keyDown(with: event)
        }
        func right(_ window: NSWindow, shift: Bool = false) {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: "\u{f703}",
                                               charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124) else { return }
            window.firstResponder?.keyDown(with: event)
        }
        func click(_ index: Int, in window: NSWindow, flags: NSEvent.ModifierFlags, clicks: Int) {
            guard let grid = window.firstResponder as? NSCollectionView,
                  let tile = grid.item(at: IndexPath(item: index, section: 0))?.view else {
                check(false, "focused collection contains target cell"); return
            }
            let point = tile.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                     clickCount: clicks, pressure: 1) else { continue }
                window.sendEvent(event)
            }
        }
        let action = #selector(ViewerViewController.toggleThumbnailGallery(_:))
        let item = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.action == action }
        check(item?.keyEquivalent.lowercased() == "t" && item?.keyEquivalentModifierMask == [.command, .shift], "menu default binding")
        if let combo = ShortcutAction.thumbnailGallery.defaultCombo {
            Shortcuts.set(combo, for: .info)
            check(Shortcuts.combo(for: .thumbnailGallery) == nil && Shortcuts.owner(of: combo) == .info,
                  "existing customized shortcut wins")
            Shortcuts.set(ShortcutAction.info.defaultCombo, for: .info)
            check(Shortcuts.owner(of: combo) == .thumbnailGallery, "default owner restored")
        }
        // The fixture clicks adjacent cells even if a previous run ended at maximum zoom.
        GalleryPreferences.size = 0.25
        GalleryPreferences.fill = false
        let scrolling = FakeLibrary()
        let catalog = FakeAssets(count: 41_153)
        let viewport = ThumbnailGalleryView(snapshot: .photos(catalog, scrolling, .init()),
                                            selection: .init(current: 63, selected: []), offset: nil)
        let controller = NSViewController()
        controller.view = viewport
        let testWindow = host(controller)
        await waitForCells(viewport)
        for index in stride(from: 1000, through: 8000, by: 1000) {
            viewport.soakScroll(index)
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        check(scrolling.requests.contains { (Int($0.asset) ?? 0) > 900 }, "continuous scrolling starts previews before settling")
        viewport.soakScroll(40_000)
        try? await Task.sleep(nanoseconds: 150_000_000)
        let visible = Set(viewport.visibleIndices)
        let live = scrolling.requests.filter { !scrolling.cancelled.contains($0.token) }
        check(!live.isEmpty && live.allSatisfy { visible.contains(Int($0.asset) ?? -1) }, "jump prioritizes the landing viewport")
        var cursor = 0
        while cursor < scrolling.requests.count && cursor < 500 {
            scrolling.requests[cursor].finish(.cloud)
            cursor += 1
        }
        check(scrolling.requests.contains { (Int($0.asset) ?? 0) > (visible.max() ?? Int.max) }, "preload beyond the last visible row")
        let turn = scrolling.requests.count
        viewport.soakScroll(24_000)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let upper = viewport.visibleIndices.min() ?? 0
        while cursor < scrolling.requests.count && cursor < 500 {
            scrolling.requests[cursor].finish(.cloud)
            cursor += 1
        }
        check(scrolling.requests.dropFirst(turn).contains { (Int($0.asset) ?? Int.max) < upper }, "upward scroll preloads the preceding rows")
        check(catalog.reads < 2000 && scrolling.requests.allSatisfy { !$0.network }, "bounded local gallery reads")
        let landing = viewport.offset
        let landingItems = Set(viewport.visibleIndices)
        GalleryPreferences.fill = true
        SettingsWindowController.notify(.gallery)
        check(viewport.offset == landing && Set(viewport.visibleIndices) == landingItems, "fill keeps the scrolled viewport away from selection")
        GalleryPreferences.fill = false
        SettingsWindowController.notify(.gallery)
        viewport.suspend()
        testWindow.orderOut(nil)
        let folder = ViewerViewController()
        let window = host(folder)
        window.appearance = NSAppearance(named: .aqua)
        defer { folder.stopFolderSession(); window.orderOut(nil) }
        let dir = fixtures.appendingPathComponent("gallery")
        let markDir = fixtures.appendingPathComponent("gallery-mark")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 0..<40 {
                let widths = [640, 320, 1280, 480]
                let width = widths[i % widths.count]
                guard let ctx = CGContext(data: nil, width: width, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { check(false, "create fixture"); return }
                ctx.setFillColor(NSColor(calibratedHue: CGFloat(i) / 40, saturation: 0.5, brightness: 0.65, alpha: 1).cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: 480))
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fillEllipse(in: CGRect(x: width / 2 - 80, y: 160, width: 160, height: 160))
                ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
                guard let image = ctx.makeImage(), let bytes = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:])
                else { check(false, "encode fixture"); return }
                try bytes.write(to: dir.appendingPathComponent("Frame-\(i).jpg"))
            }
            try FileManager.default.createDirectory(at: markDir, withIntermediateDirectories: true)
            for i in 0..<3 {
                try FileManager.default.copyItem(at: dir.appendingPathComponent("Frame-\(i).jpg"),
                                                 to: markDir.appendingPathComponent("Mark-\(i).jpg"))
            }
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent("LIVE_0001.jpg"), to: fixtures.appendingPathComponent("pair.jpg"))
        } catch { check(false, "prepare fixture: \(error)"); return }
        folder.open(url: dir)
        folder.goTo(18)
        if !folder.filmstrip.isHidden { folder.toggleFilmstrip(nil) }
        let plain = KeyCombo(keyCode: 5, chars: "g")
        Shortcuts.set(plain, for: .thumbnailGallery)
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, characters: "g",
                                        charactersIgnoringModifiers: "g", isARepeat: false, keyCode: plain.keyCode) {
            folder.imageView.keyDown(with: event)
        }
        Shortcuts.set(nil, for: .thumbnailGallery)
        check(Shortcuts.combo(for: .thumbnailGallery) == nil && item?.keyEquivalent == "", "unbound menu")
        Shortcuts.set(ShortcutAction.thumbnailGallery.defaultCombo, for: .thumbnailGallery)
        guard let grid = folder.gallery.panel else { check(false, "folder enters gallery"); return }
        await waitForCells(grid)
        check(grid.visibleIndices.contains(18), "current frame visible on entry")
        check(hasCount(grid, 1, 40), "initial folder count is independent of position")
        if let extend = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{F703}",
                                          charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124) {
            window.firstResponder?.keyDown(with: extend)
        }
        check(hasCount(grid, 2, 40), "Shift-Right updates the accessible range count")
        grid.click(18, flags: .command, double: false)
        check(hasCount(grid, 1, 40), "Command-click removes a member without losing position")
        grid.click(18, flags: [], double: false)
        check(!folder.validateMenuItem(NSMenuItem(title: "", action: #selector(folder.trashCurrent(_:)), keyEquivalent: "")),
              "hidden folder commands disabled")
        click(19, in: window, flags: .command, clicks: 1)
        check(folder.folder.index == 18 && grid.selection.selected == [18, 19], "temporary selection")
        grid.beginZoom(at: nil)
        folder.folderDidChange()
        folder.zoomIn(nil)
        folder.zoomOut(nil)
        check(grid.trackingZoom, "unchanged rescan preserves zoom")
        grid.finishZoom()
        grid.beginZoom(at: nil)
        guard case .folder(let originals, let queue) = grid.snapshot else { check(false, "folder snapshot"); return }
        grid.replace(.folder(Array(originals.reversed()), queue), current: 21)
        grid.replace(.folder(originals, queue), current: 18)
        grid.openFocused()
        check(grid.trackingZoom && folder.gallery.active, "pending zoom cannot commit a stale position")
        grid.finishZoom()
        check(grid.selection.selected == [18, 19] && !grid.trackingZoom, "zoom release applies latest snapshot")
        grid.beginZoom(at: nil)
        grid.updateZoom(by: 2)
        grid.replace(.folder(Array(originals.reversed()), queue), current: 21)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        grid.finishZoom()
        check(!grid.trackingZoom && folder.gallery.active && grid.selection.focus == 20, "focus loss applies refresh and cancels endpoint")
        grid.replace(.folder(originals, queue), current: 18)
        folder.open(url: fixtures.appendingPathComponent("missing-folder"))
        check(folder.gallery.panel === grid && grid.selection.selected == [18, 19], "failed source switch preserves the session")
        try? await Task.sleep(nanoseconds: 350_000_000)
        capture(grid, named: "gallery-fit")
        for width in [440, 720, 1260] {
            window.setContentSize(NSSize(width: width, height: 500))
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                folder.view.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 90_000_000)
                check(hasCount(grid, 2, 40), "selection count fits at \(width) pt in \(appearance.rawValue)")
                if let scroll = grid.subviews.compactMap({ $0 as? NSScrollView }).first,
                   let collection = scroll.documentView as? NSCollectionView,
                   let cell = collection.item(at: IndexPath(item: 19, section: 0))?.view {
                    let gap = GalleryMetrics.gap
                    let columns = Set(collection.visibleItems().map { $0.view.frame.minX })
                    let expected = Int((scroll.contentSize.width - gap) / (cell.frame.width + gap))
                    check(columns.count == expected && grid.columns == expected && grid.visibleIndices.contains(19),
                          "resize to \(width) pt keeps focus visible and uses \(expected) columns (clip \(scroll.contentSize.width), grid \(collection.bounds.width), layout \(grid.columns), visible \(columns.count))")
                } else { check(false, "focused cell remains visible at \(width) pt") }
                capture(grid, named: "gallery-\(width)-\(appearance.rawValue)")
            }
        }
        let toolbar = grid.subviews.compactMap { $0 as? NSStackView }.first
        let fillButton = toolbar?.arrangedSubviews.flatMap(\.subviews).flatMap(\.subviews)
            .compactMap { $0 as? ToolbarButton }.first { $0.toolTip == GalleryPreferences.fillTitle }
        let beforeFill = grid.offset
        fillButton?.performClick(nil)
        check(GalleryPreferences.fill && grid.offset == beforeFill && grid.selection.selected == [18, 19],
              "fill button changes mode without moving the viewport or selection")
        try? await Task.sleep(nanoseconds: 260_000_000)
        capture(grid, named: "gallery-fill-wide")
        window.setContentSize(NSSize(width: 440, height: 500))
        window.appearance = NSAppearance(named: .darkAqua)
        folder.view.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 250_000_000)
        capture(grid, named: "gallery-fill")
        check(hasCount(grid, 2, 40), "narrow gallery retains the full selection count")
        check(folder.gallery.active && grid.visibleIndices.contains(19), "resize retains focus")
        click(19, in: window, flags: [], clicks: 1)
        click(19, in: window, flags: [], clicks: 2)
        check(!folder.gallery.active && folder.folder.index == 19 && folder.stripPicked.count == 2, "open group")
        check(folder.filmstrip.isHidden, "hidden strip stays hidden")
        folder.toggleThumbnailGallery(nil)
        folder.gallery.panel?.selectAll(nil)
        folder.gallery.panel?.cancelOperation(nil)
        check(!folder.gallery.active && folder.stripPicked.count == 2, "escape discards all")
        folder.toggleThumbnailGallery(nil)
        right(window)
        check(folder.gallery.panel.map { $0.selection.selected == [20] && hasCount($0, 1, 40) } == true,
              "folder arrow replaces a multiselection and updates the counter")
        pressReturn(window)
        check(folder.folder.index == 20 && folder.filmstrip.collectionView.selectionIndexPaths == [IndexPath(item: 20, section: 0)],
              "folder Return commits exactly the arrow selection")
        folder.toggleThumbnailGallery(nil)
        folder.gallery.panel?.click(20, flags: [], double: false)
        GalleryPreferences.size = 1
        SettingsWindowController.notify(.gallery)
        check(folder.gallery.active, "restored maximum grid size never commits")
        folder.zoomIn(nil)
        let plus = NSMenuItem(title: "", action: #selector(folder.zoomIn(_:)), keyEquivalent: "")
        let minus = NSMenuItem(title: "", action: #selector(folder.zoomOut(_:)), keyEquivalent: "")
        check(folder.gallery.active && !folder.validateMenuItem(plus) && folder.validateMenuItem(minus),
              "maximum grid size disables the Zoom In command and leaves Zoom Out available")
        if let slider = folder.gallery.panel?.subviews.compactMap({ $0 as? NSStackView }).first?.arrangedSubviews.compactMap({ $0 as? NSSlider }).first {
            slider.doubleValue = slider.maxValue
            slider.sendAction(slider.action, to: slider.target)
            check(folder.gallery.active && slider.doubleValue == 1, "a keyboard slider step cannot open a photo")
            folder.view.layoutSubtreeIfNeeded()
            func mouse(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent? {
                let point = slider.convert(CGPoint(x: x, y: slider.bounds.midY), to: nil)
                return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            }
            if let cell = slider.cell as? NSSliderCell,
               let down = mouse(.leftMouseDown, x: cell.knobRect(flipped: slider.isFlipped).midX),
               let drag = mouse(.leftMouseDragged, x: slider.bounds.midX * 0.92),
               let up = mouse(.leftMouseUp, x: slider.bounds.midX * 0.92) {
                NSApp.postEvent(up, atStart: true)
                NSApp.postEvent(drag, atStart: true)
                slider.mouseDown(with: down)
                check(folder.gallery.active && abs(GalleryPreferences.size - 0.5) < 1e-9 && slider.doubleValue == GalleryPreferences.size,
                      "native drag commits 0.5 on release (width \(slider.bounds.width), value \(slider.doubleValue), saved \(GalleryPreferences.size))")
                GalleryPreferences.size = 1
                SettingsWindowController.notify(.gallery)
            } else { check(false, "native slider drag events") }
        } else { check(false, "gallery slider available") }
        folder.gallery.panel?.beginZoom(at: nil)
        folder.gallery.panel?.updateZoom(by: 0.2)
        folder.gallery.panel?.finishZoom()
        check(!folder.gallery.active && folder.folder.index == 20, "an intentional release beyond the grid opens the selected photo")
        folder.toggleThumbnailGallery(nil)
        if let panel = folder.gallery.panel {
            panel.click(21, flags: .command, double: false)
            let target = folder.folder.items[20].url
            do {
                try Data(contentsOf: folder.folder.items[22].url).write(to: target, options: .atomic)
                folder.folderDidChange()
                check(panel.selection.selected == [21] && hasCount(panel, 1, 40), "atomic overwrite drops nonfocused member and updates count")
                panel.openFocused()
                check(!folder.gallery.active && !folder.stripPicked.contains(target) && folder.folder.index == 21,
                      "viewer excludes replacement from batch")
                folder.toggleThumbnailGallery(nil)
                let missing = folder.folder.items[21].url
                try FileManager.default.moveItem(at: missing, to: fixtures.appendingPathComponent("missing.jpg"))
                folder.folderDidChange()
                folder.gallery.panel?.openFocused()
                check(folder.gallery.active, "missing target cannot open during removal confirmation")
                folder.gallery.panel?.cancelOperation(nil)
                folder.toggleThumbnailGallery(nil)
                if let gallery = folder.gallery.panel {
                    gallery.click(22, flags: [], double: false)
                    gallery.click(21, flags: .command, double: false)
                    gallery.click(21, flags: .command, double: false)
                    check(gallery.selection.anchor == 21 && gallery.selection.selected == [22], "independent Shift anchor")
                    gallery.openFocused()
                    check(!folder.gallery.active, "valid selection opens without the missing anchor")
                    if !folder.gallery.active {
                        folder.filmstripClicked(23, .shift)
                        check(!folder.actionURLs.contains(missing), "Shift cannot extend from a pending removal")
                    } else { gallery.cancelOperation(nil) }
                } else { check(false, "gallery available to verify Shift anchor") }
            } catch { check(false, "atomic overwrite fixture: \(error)") }
        } else { check(false, "enter gallery for replacement") }

        folder.open(url: dir)
        folder.debugStopFolderWatcher()
        for notify in [false, true] {
            folder.goTo(1)
            folder.toggleThumbnailGallery(nil)
            guard let group = folder.gallery.panel else { check(false, "enter gallery for in-place edit"); return }
            group.click(2, flags: .command, double: false)
            group.click(3, flags: .command, double: false)
            group.openFocused()
            let edit = folder.folder.items[1].url
            do {
                let handle = try FileHandle(forWritingTo: edit)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([1]))
                try handle.close()
                folder.filmstripClicked(3, .command)
                check(folder.stripPicked.count == 2, "deselecting a third item keeps the original pair")
                if notify { NotificationCenter.default.post(name: .init("FlipicPhotosOverwritten"), object: [edit]) }
                else { folder.folderDidChange() }
                check(folder.actionURLs == [folder.folder.items[2].url], "published in-place edit leaves the gallery batch, notification=\(notify)")
            } catch { check(false, "in-place edit: \(error)") }
        }
        let needed = 50000 - folder.folder.count
        let synthetic = (0..<needed).map { ImageItem(url: dir.appendingPathComponent($0 == 0 ? "zz-0.mp4" : "zz-\($0).jpg"),
                                                    modified: Date(timeIntervalSince1970: 1), fileID: UInt64($0 + 1)) }
        folder.folder.applyMembership(.init(added: synthetic), removing: [])
        folder.filmstrip.collectionView.reloadData()
        folder.syncFilmstripSelection()
        let originalFocus = folder.folder.index, originalSelection = folder.filmstrip.collectionView.selectionIndexPaths
        folder.toggleThumbnailGallery(nil)
        if let pending = folder.gallery.panel {
            pending.selectAll(nil)
            check(hasCount(pending, 50000, 50000), "narrow window fits a five-digit select-all count")
            pending.openFocused()
            let task = pending.debugCommit
            check(folder.gallery.active && task != nil, "large folder commit returns before changing the viewer")
            pending.cancelOperation(nil)
            await task?.value
            check(!folder.gallery.active && folder.folder.index == originalFocus &&
                  folder.filmstrip.collectionView.selectionIndexPaths == originalSelection, "Escape cancels large folder commit without changing selection")
        } else { check(false, "enter gallery for folder commit cancellation") }
        folder.toggleThumbnailGallery(nil)
        if let bulk = folder.gallery.panel {
            bulk.selectAll(nil)
            bulk.openFocused()
            let changed = synthetic[1].url
            folder.folder.applyStamps([changed: FolderWatcher.Stamp(modified: Date(timeIntervalSince1970: 2), size: 1, fileID: 2)!])
            await bulk.debugCommit?.value
            await bulk.debugReconciliation?.value
            check(folder.gallery.panel === bulk && bulk.selection.selected.count == 49999 &&
                  folder.filmstrip.collectionView.selectionIndexPaths == originalSelection,
                  "version change during preparation keeps the gallery open and excludes the changed item")
            bulk.selectAll(nil)
            let finish = bulk.onExit
            var installation = 0.0
            bulk.onExit = { target in
                let begin = CACurrentMediaTime()
                finish?(target)
                installation = (CACurrentMediaTime() - begin) * 1000
            }
            let start = CACurrentMediaTime()
            bulk.openFocused()
            let submission = (CACurrentMediaTime() - start) * 1000
            await bulk.debugCommit?.value
            let elapsed = (CACurrentMediaTime() - start) * 1000
            check(!folder.gallery.active && folder.filmstrip.collectionView.selectionIndexPaths.count == 50000,
                  "window commits all 50k selections to the filmstrip")
            let bar = folder.view.subviews.compactMap { $0 as? ViewerActionBar }.first
            let export = bar?.browseButtons.first { $0.action == #selector(ViewerViewController.exportAs(_:)) }
            let expected = ViewerExportCommands(selection: .folder(49999), isReady: true).title(for: .export)
            check(export?.accessibilityLabel() == expected && export?.isEnabled == true, "prepared export count excludes selected video")
            check(folder.actionURLs == folder.folder.items.map(\.url), "committed actions target every reviewed member in display order")
            NSLog("GALLERY 50k window submit=%.3f ms install=%.3f ms total=%.3f ms", submission, installation, elapsed)

            folder.toggleThumbnailGallery(nil)
            let switching = folder.gallery.panel
            switching?.openFocused()
            let pending = switching?.debugCommit
            let destination = fixtures.appendingPathComponent("LIVE_0001.jpg")
            folder.open(url: destination)
            await pending?.value
            check(pending != nil && !folder.gallery.active && folder.actionURLs == [destination],
                  "switching directories cancels a pending commit without transferring selection")
        } else { check(false, "enter 50k gallery in viewer window") }

        folder.open(url: markDir)
        folder.goTo(1)
        folder.toggleThumbnailGallery(nil)
        if let markGrid = folder.gallery.panel {
            await waitForCells(markGrid)
            let markCommand = NSMenuItem(title: "", action: #selector(ViewerViewController.toggleMark(_:)), keyEquivalent: "")
            check(folder.validateMenuItem(markCommand), "gallery enables direct mark command")
            func settleMarks() async {
                folder.ratingQueue.sync {}
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            func pressMark() {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: "p",
                                                   charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35) else { return }
                window.firstResponder?.keyDown(with: event)
            }
            markGrid.click(2, flags: .command, double: false)
            folder.toggleMark(markCommand)
            check(folder.folder.items[1].marked && folder.folder.items[2].marked &&
                  markGrid.snapshot.marked(1) && markGrid.snapshot.marked(2),
                  "the mark menu uses the grid multi-selection")
            await settleMarks()
            check(Marks.isMarked(markDir.appendingPathComponent("Mark-1.jpg")) &&
                  Marks.isMarked(markDir.appendingPathComponent("Mark-2.jpg")),
                  "the grid mark menu persists both selected Finder marks")
            folder.toggleMark(markCommand)
            check(!folder.folder.items[1].marked && !folder.folder.items[2].marked &&
                  !markGrid.snapshot.marked(1) && !markGrid.snapshot.marked(2),
                  "the mark menu toggles the same grid selection off")
            await settleMarks()
            check(!Marks.isMarked(markDir.appendingPathComponent("Mark-1.jpg")) &&
                  !Marks.isMarked(markDir.appendingPathComponent("Mark-2.jpg")),
                  "the grid mark menu persists removing both Finder marks")
            markGrid.click(1, flags: [], double: false)
            pressMark()
            check(folder.folder.items[1].marked && markGrid.snapshot.marked(1),
                  "P marks the focused grid photo and refreshes its tile")
            await settleMarks()
            check(Marks.isMarked(markDir.appendingPathComponent("Mark-1.jpg")), "P persists the focused Finder mark")
            markGrid.click(2, flags: .command, double: false)
            pressMark()
            check(folder.folder.items[1].marked && folder.folder.items[2].marked &&
                  markGrid.snapshot.marked(1) && markGrid.snapshot.marked(2), "P marks every selected grid photo")
            await settleMarks()
            pressMark()
            check(!folder.folder.items[1].marked && !folder.folder.items[2].marked &&
                  !markGrid.snapshot.marked(1) && !markGrid.snapshot.marked(2),
                  "P removes marks from an all-marked grid selection")
            await settleMarks()
            check(!Marks.isMarked(markDir.appendingPathComponent("Mark-1.jpg")) &&
                  !Marks.isMarked(markDir.appendingPathComponent("Mark-2.jpg")),
                  "P persists removing all selected Finder marks")
            markGrid.cancelOperation(nil)
        } else { check(false, "enter gallery for direct mark test") }

        folder.open(url: markDir)
        folder.goTo(1)
        folder.toggleThumbnailGallery(nil)
        if let exportGrid = folder.gallery.panel {
            await waitForCells(exportGrid)
            let exportDir = fixtures.appendingPathComponent("gallery-direct-export")
            try? FileManager.default.removeItem(at: exportDir)
            try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            folder.debugExportTarget = exportDir
            let exportCommand = NSMenuItem(title: "", action: #selector(ViewerViewController.exportToFolder(_:)), keyEquivalent: "")
            exportGrid.click(1, flags: [], double: false)
            exportGrid.click(2, flags: .command, double: false)
            check(exportGrid.canExportSelection, "gallery export enables for a selected set")
            folder.exportToFolder(exportCommand)
            for _ in 0..<40 where folder.isProcessing {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            let exported = (try? FileManager.default.contentsOfDirectory(at: exportDir, includingPropertiesForKeys: nil)) ?? []
            let exportedNames = exported.map(\.lastPathComponent).sorted()
            check(exportedNames == ["Mark-1.jpg", "Mark-2.jpg"],
                  "gallery exports the selected files in display order")
            folder.debugExportTarget = nil
            try? FileManager.default.removeItem(at: exportDir)
            exportGrid.cancelOperation(nil)
        } else { check(false, "enter gallery for direct export test") }

        let staleURL = markDir.appendingPathComponent("Mark-0.jpg")
        folder.goTo(0)
        let markGate = DispatchSemaphore(value: 0)
        let markStarted = DispatchSemaphore(value: 0)
        folder.ratingQueue.async {
            markStarted.signal()
            markGate.wait()
        }
        markStarted.wait()
        folder.toggleMark(nil)
        do {
            try FileManager.default.removeItem(at: staleURL)
            try FileManager.default.copyItem(at: dir.appendingPathComponent("Frame-0.jpg"), to: staleURL)
            folder.folderDidChange()
        } catch {
            check(false, "replace queued mark fixture: \(error)")
        }
        markGate.signal()
        folder.ratingQueue.sync {}
        try? await Task.sleep(nanoseconds: 50_000_000)
        check(!Marks.isMarked(staleURL) && folder.folder.items.first(where: { $0.url == staleURL })?.marked == false,
              "a queued mark does not affect a replacement at the same path")

        GalleryPreferences.size = 0.25
        GalleryPreferences.fill = false
        let source = FakeLibrary()
        let photos = SystemPhotoLibraryViewController(source: source)
        let suite = "gallery-preview-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "isolated library labels"); return }
        defer { defaults.removePersistentDomain(forName: suite) }
        photos.picksStore = LibraryPicksStore(libraryIdentifier: suite, defaults: defaults)
        photos.picksStore.setColor(.green, ids: ["0", "1"])
        let owner = ViewerWindowController()
        guard let libraryWindow = owner.window else { check(false, "library window"); return }
        owner.contentViewController = photos
        libraryWindow.alphaValue = 0
        libraryWindow.orderBack(nil)
        defer { photos.stop(); owner.close() }
        libraryWindow.setContentSize(NSSize(width: 720, height: 440))
        source.loads.last?.finish([], FakeAssets(count: 10000))
        photos.view.layoutSubtreeIfNeeded()
        let boundary = source.requests.count
        photos.toggleThumbnailGallery(nil)
        guard let panel = photos.gallery.panel else { check(false, "Photos enters gallery"); return }
        await waitForCells(panel)
        panel.click(1, flags: .command, double: false)
        check(hasCount(panel, 2, 10000), "Photos counts the Command-click selection")
        try? await Task.sleep(nanoseconds: 150_000_000)
        check(source.requests.count > boundary && source.requests.dropFirst(boundary).allSatisfy { !$0.network }, "Photos only requests local previews")
        if let collection = libraryWindow.firstResponder as? NSCollectionView,
           let draft = NSImage(contentsOf: dir.appendingPathComponent("Frame-0.jpg"))?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            // Drain the bounded pool in request order, leaving one pending and three retry states.
            var cursor = boundary
            while cursor < source.requests.count {
                let request = source.requests[cursor]
                cursor += 1
                switch request.asset {
                case "0": request.finish(.image(draft, final: false)); request.finish(.cloud)
                case "1": request.finish(.failure)
                case "2": request.finish(.cloud)
                case "3": break
                default: request.finish(.image(draft, final: true))
                }
            }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                libraryWindow.appearance = NSAppearance(named: appearance)
                photos.view.layoutSubtreeIfNeeded()
                capture(panel, named: "gallery-status-\(appearance.rawValue)")
            }
            let before = source.requests.count
            if let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: libraryWindow.windowNumber, context: nil, characters: " ",
                                           charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                Shortcuts.set(KeyCombo(keyCode: 49, chars: " "), for: .info)
                collection.keyDown(with: space)
                check(source.requests.count == before, "a custom Space binding takes precedence over retry")
                Shortcuts.set(ShortcutAction.info.defaultCombo, for: .info)
                collection.keyDown(with: space)
                collection.keyDown(with: space)
            }
            check(source.requests.count == before + 1 && source.requests.last?.asset == "1" && source.requests.last?.network == false,
                  "Space retries the focused preview once")
            source.requests.last?.finish(.image(draft, final: true))
            let cloud = collection.item(at: IndexPath(item: 2, section: 0))?.view
            if let button = cloud?.subviews.compactMap({ $0 as? NSButton }).first(where: { !$0.isHidden }) {
                let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: panel.superview)
                check(panel.hitTest(point) === button, "retry button receives mouse clicks")
                button.performClick(nil)
            } else { check(false, "cloud tile exposes retry") }
            check(source.requests.count == before + 2 && source.requests.last?.asset == "2" && source.requests.last?.network == false &&
                  panel.selection.selected == [0, 1] && panel.selection.focus == 1 && libraryWindow.firstResponder === collection,
                  "retrying another cell preserves focus, selection and local-only access")
        } else { check(false, "preview keyboard and pointer fixture") }
        check(!photos.canDeleteFromPhotosLibrary(nil), "Photos deletion blocked during gallery")
        let empty = fixtures.appendingPathComponent("empty-gallery-source")
        do { try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true) }
        catch { check(false, "create empty folder"); return }
        owner.open(empty)
        check(owner.contentViewController === photos && photos.gallery.panel === panel, "empty folder preserves Photos session")
        let loads = source.loads.count
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        check(source.loads.count == loads + 1, "activation revalidates access")
        source.loads.last?.finish([], FakeAssets(count: 10000))
        check(photos.gallery.panel === panel && panel.selection.selected == [0, 1] && panel.selection.focus == 1,
              "activation preserves temporary selection and focus")
        pressReturn(libraryWindow)
        check(!photos.gallery.active && photos.displayedAsset?.id == "1" && photos.orderedSelectionIDs == ["0", "1"], "Photos group commit")
        photos.toggleThumbnailGallery(nil)
        photos.selectAll(nil)
        photos.gallery.panel?.openFocused()
        photos.gallery.panel?.cancelOperation(nil)
        await Task.yield()
        check(!photos.gallery.active && photos.orderedSelectionIDs == ["0", "1"], "cancelling large commit leaves the host selection unchanged")
        photos.toggleThumbnailGallery(nil)
        right(libraryWindow)
        right(libraryWindow, shift: true)
        check(photos.gallery.panel.map { $0.selection.selected == [2, 3] && $0.selection.anchor == 2 && hasCount($0, 2, 10000) } == true,
              "Photos Shift extends from the last arrow destination")
        pressReturn(libraryWindow)
        check(photos.displayedAsset?.id == "3" && photos.orderedSelectionIDs == ["2", "3"], "Photos commits the visible range")
        photos.select(1)
        photos.toggleThumbnailGallery(nil)
        photos.gallery.panel?.beginZoom(at: nil)
        source.changed?()
        source.loads.last?.finish([], FakeAssets(count: 20, offset: 1))
        check(photos.gallery.panel?.trackingZoom == false, "replacement invalidates pending zoom")
        check(photos.gallery.panel?.selection.focus == 0, "Photos refresh by id")
        check(photos.gallery.panel.map { hasCount($0, 1, 20) } == true, "Photos refresh changes both selected and total counts")
        source.permission = .denied
        source.changed?()
        check(!photos.gallery.active, "permission loss clears gallery")

        let replacementSource = FakeLibrary()
        let replacement = SystemPhotoLibraryViewController(source: replacementSource)
        owner.contentViewController = replacement
        replacementSource.loads.last?.finish([], FakeAssets(count: 3))
        replacement.toggleThumbnailGallery(nil)
        let files = ["Mark-1.jpg", "Mark-2.jpg"].map { markDir.appendingPathComponent($0) }
        owner.open(urls: files)
        check(owner.contentViewController === replacement && replacement.gallery.active,
              "the library stays visible while the folder is prepared asynchronously")
        for _ in 0..<200 where owner.contentViewController === replacement {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let opened = owner.contentViewController as? ViewerViewController
        check(Set(opened?.actionURLs ?? []) == Set(files), "opening a folder from Photos preserves multiple selections")
    }
}
#endif
