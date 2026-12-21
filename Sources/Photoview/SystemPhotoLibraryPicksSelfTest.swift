#if DEBUG
import AppKit
import Photos

/// Issue #39: library picks, local ratings and color labels for Photos assets.
/// All system writes are injected through fakes; storage uses an isolated,
/// temporary UserDefaults suite. Nothing here touches a real Photos library.
@MainActor
enum SystemPhotoLibraryPicksSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message) }
    }

    private static func wait(_ message: String, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure(message) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func drainMainQueue() throws {
        var drained = false
        DispatchQueue.main.async { drained = true }
        try wait("main queue did not drain") { drained }
    }

    /// Isolated, temporary UserDefaults suite deleted after the run.
    private static func isolatedDefaults() throws -> (UserDefaults, String) {
        let name = "picks-selftest-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { throw Failure("no isolated defaults") }
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    /// Keeps one test window key without stealing focus from the user, mirroring the host test.
    @MainActor
    private final class KeyWindowShim: NSObject {
        static var simulated: NSWindow?
        static func withKey(_ window: NSWindow, check: () throws -> Void) throws {
            window.makeKeyAndOrderFront(nil)
            if NSApp.keyWindow === window { try check(); return }
            guard QuietTest.on,
                  let getter = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.keyWindow)),
                  let substitute = class_getInstanceMethod(KeyWindowShim.self, #selector(KeyWindowShim.shimKeyWindow))
            else { throw Failure("could not focus test window") }
            simulated = window
            method_exchangeImplementations(getter, substitute)
            defer {
                method_exchangeImplementations(getter, substitute)
                simulated = nil
            }
            try expect(NSApp.keyWindow === window, "key window simulation unavailable")
            try check()
        }
        @objc private func shimKeyWindow() -> NSWindow? { Self.simulated }
    }

    private final class Assets: LibraryAssets {
        let ids: [String]
        let natives: [String: Int]
        let favorites: Set<String>
        private(set) var reads = 0
        var count: Int { ids.count }
        init(_ ids: [String], natives: [String: Int] = [:], favorites: Set<String> = []) {
            self.ids = ids
            self.natives = natives
            self.favorites = favorites
        }
        func item(at index: Int) -> LibraryImageItem {
            reads += 1
            return LibraryImageItem(id: ids[index], pixelSize: CGSize(width: 24, height: 16),
                                    modificationDate: nil, isFavorite: favorites.contains(ids[index]),
                                    nativeRating: natives[ids[index]])
        }
        func index(of id: String) -> Int? { ids.firstIndex(of: id) }
    }

    private static func makeViewer(library: String, defaults: UserDefaults,
                                   assets: Assets = Assets(["a", "b", "c"])) throws
        -> (SystemPhotoLibraryViewController, FakeLibrary, NSWindow) {
        let source = FakeLibrary()
        source.libraryIdentifier = library
        let viewer = SystemPhotoLibraryViewController(source: source, details: SystemPhotoLibraryToolsSelfTest.Details())
        viewer.picksStore = LibraryPicksStore(libraryIdentifier: library, defaults: defaults)
        let window = NSWindow(contentViewController: viewer)
        window.orderBack(nil)
        try drainMainQueue()
        source.loads.last?.finish([], assets)
        try drainMainQueue()
        try drainMainQueue()
        return (viewer, source, window)
    }

    private static func findItem(_ menu: NSMenu, action: Selector, tag: Int) -> NSMenuItem? {
        for item in menu.items {
            if item.action == action, item.tag == tag { return item }
            if let submenu = item.submenu, let found = findItem(submenu, action: action, tag: tag) { return found }
        }
        return nil
    }

    private static func expectMenuReason(_ item: NSMenuItem?, _ reason: String, _ surface: String) throws {
        let accessibleTitle = item?.accessibilityTitle()
        try expect(accessibleTitle?.contains(reason) == true && item?.title.contains(reason) == true && item?.toolTip == reason
                   && item?.accessibilityLabel()?.contains(reason) == true && item?.accessibilityHelp() == reason,
                   "\(surface) exposes the reason in its native title, tooltip and accessibility text")
    }

    private static func prepareMenu(_ menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
    }

    static func run() -> Int32 {
        var failures: Int32 = 0
        let cases: [(String, () throws -> Void)] = [
            ("filter selection toggles one criterion and maps legacy tags", filterSelection),
            ("local rating backs an asset when the runtime lacks native ratings", localFallback),
            ("a pre-existing local rating survives an upgrade and migrates on user write", upgradePreservation),
            ("ordinary browsing shows local thumbnail badges and the current effective rating", browseFeedback),
            ("bulk commands cover the ordered selection", bulkSelection),
            ("a filmstrip context command targets only the clicked asset", contextTargeting),
            ("Photos picking menus explain unavailable writes and show stored ratings", pickingMenus),
            ("picks stay distinct from the Photos favorite", favoriteDistinction),
            ("the app menu dispatches only writable Photos commands", appMenu),
            ("inactive viewers reject retained actions and shortcuts", inactiveViewer),
            ("filters narrow the visible assets and reconcile the selection", filtering),
            ("pick changes reapply an active filter", pickNotification),
            ("a change from another window refreshes an active filter", crossWindow),
            ("denied permission blocks every pick command", deniedPermission),
            ("a failed native write reports failure and preserves local data", failedWrite),
            ("pick, rating and filter shortcuts reach the library window", shortcutRouting),
        ]
        for (name, test) in cases {
            do {
                try test()
                NSLog("LIBPICKSTEST ok %@", name)
            } catch {
                failures += 1
                NSLog("LIBPICKSTEST FAIL %@: %@", name, String(describing: error))
            }
        }
        NSLog("LIBPICKSTEST summary %d checks, %d failures", cases.count, failures)
        return failures
    }

    // MARK: - Cases

    private static func filterSelection() throws {
        var selection = LibraryPickFilterSelection()
        let all = LibraryPickFilterTag.all
        let picked = LibraryPickFilterTag.picked
        let rating = LibraryPickFilterTag.rating(3)
        try expect(selection.select(tag: all) && !selection.filter.isActive,
                   "All Photos is accepted while nothing is filtered and keeps the filter empty")
        try expect(!selection.select(tag: 99) && !selection.filter.isActive, "an unknown tag is rejected and leaves the filter alone")
        try expect(selection.select(tag: picked) && selection.matches(tag: picked), "selecting Picks activates the picks filter")
        try expect(selection.select(tag: rating) && selection.matches(tag: rating) && !selection.matches(tag: picked),
                   "selecting a rating replaces the picks filter")
        try expect(selection.select(tag: rating) && selection.matches(tag: all), "selecting the same rating clears the filter")
        let orange = TagColor.orange.index
        try expect(LibraryPickFilterSelection.tag(3, from: .legacyRating) == rating &&
                   LibraryPickFilterSelection.tag(orange, from: .legacyColor) == LibraryPickFilterTag.color(orange) &&
                   LibraryPickFilterSelection.tag(0, from: .legacyMarkedOnly) == picked,
                   "legacy rating, color and marked-only selectors resolve to their filter tags")
        try expect(LibraryPickFilterSelection.tag(0, from: .legacyRating) == all &&
                   LibraryPickFilterSelection.tag(0, from: .legacyColor) == all &&
                   LibraryPickFilterSelection.tag(6, from: .legacyRating) == nil &&
                   LibraryPickFilterSelection.tag(-1, from: .legacyColor) == nil,
                   "legacy rating and color tags clear at zero and reject invalid values")
    }

    private static func localFallback() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "fallback", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = false
        viewer.picksStore.setLocalRating(3, ids: ["a"])
        try KeyWindowShim.withKey(window) {
            viewer.setRatingSelection(5)
            _ = viewer.applyShortcut(.rate0)
        }
        try expect(source.ratingWrites.isEmpty && viewer.picksStore.localRating(of: "a") == 3,
                   "unsupported rating commands preserve legacy data")
        try expect(viewer.effectiveRating(for: viewer.displayedAsset!) == 3,
                   "without native ratings the local rating is shown")
        try expect(viewer.effectiveRating(for: viewer.assets?.item(at: 1)) == nil,
                   "an unmarked asset shows no rating")
    }

    private static func upgradePreservation() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(["4\na", "0\ne"], forKey: "library.picks.upgrade.ratings")
        // The runtime gains native ratings (macOS 27); the local value must remain visible.
        let (viewer, source, window) = try makeViewer(library: "upgrade", defaults: defaults,
            assets: Assets(["a", "b", "c", "d", "e"], natives: ["a": 0, "b": 5, "c": 0, "e": 5]))
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        try expect(viewer.effectiveRating(for: viewer.displayedAsset) == 4,
                   "the preserved local rating wins until the user rewrites it")
        guard let assets = viewer.assets else { throw Failure("missing rating fixture assets") }
        try expect(viewer.effectiveRating(for: assets.item(at: 2)) == 0
                   && viewer.picksSummary(for: assets.item(at: 2)) == L10n.t("rating.none", "未评分")
                   && viewer.effectiveRating(for: assets.item(at: 3)) == nil
                   && viewer.picksSummary(for: assets.item(at: 3)).isEmpty,
                   "native zero is shown as No Rating while an absent rating has no summary entry")
        try expect(viewer.effectiveRating(for: assets.item(at: 4)) == 0,
                   "an explicit legacy zero takes precedence over native stars")
        try KeyWindowShim.withKey(window) { viewer.setRatingSelection(2) }
        try drainMainQueue()
        try expect(source.ratingWrites.map(\.rating) == [2] && source.ratingWrites[0].ids == ["a"],
                   "rewriting moves the rating to the native store")
        try expect(viewer.picksStore.localRating(of: "a") == nil, "a migrated local rating is removed")
        try expect(viewer.effectiveRating(for: viewer.assets?.item(at: 1)) == 5,
                   "assets without local data use the native rating")
    }

    private static func browseFeedback() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let oldRatingSetting = ViewerViewController.showRatingBadge
        defer { ViewerViewController.showRatingBadge = oldRatingSetting }
        ViewerViewController.showRatingBadge = true
        let writer = LibraryPicksStore(libraryIdentifier: "browse", defaults: defaults)
        writer.setPicked(true, ids: ["0"])
        writer.setColor(.blue, ids: ["0"])
        writer.setLocalRating(4, ids: ["0"])
        let ids = (0..<10_000).map(String.init)
        let assets = Assets(ids, natives: ["0": 2, "1": 3], favorites: ["1"])
        let (viewer, source, window) = try makeViewer(library: "browse", defaults: defaults, assets: assets)
        defer { viewer.stop(); window.orderOut(nil) }
        window.setContentSize(NSSize(width: 640, height: 420))
        viewer.view.layoutSubtreeIfNeeded()
        let collection = viewer.strip.collectionView
        try wait("the filmstrip did not lay out two visible items") {
            collection.item(at: IndexPath(item: 0, section: 0)) != nil && collection.item(at: IndexPath(item: 1, section: 0)) != nil
        }
        guard let picked = collection.item(at: IndexPath(item: 0, section: 0)),
              let favorite = collection.item(at: IndexPath(item: 1, section: 0)) else { throw Failure("missing filmstrip items") }
        func showsMark(_ item: NSCollectionViewItem) -> Bool {
            item.view.subviews.contains { ($0 as? NSImageView)?.contentTintColor == ViewerViewController.markColor && !$0.isHidden }
        }
        func visibleColors(_ item: NSCollectionViewItem) -> [TagColor] {
            item.view.subviews.compactMap { $0.isHidden ? nil : ($0 as? TagDotsView)?.colors }.flatMap { $0 }
        }
        func descendants(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + descendants($0) } }
        func showsStars(_ count: Int) -> Bool {
            descendants(viewer.view).contains { view in
                !view.isHiddenOrHasHiddenAncestor && (view as? NSTextField)?.stringValue == String(repeating: "★", count: count)
            }
        }
        try expect(showsMark(picked) && visibleColors(picked) == [.blue], "local pick and color appear on the existing thumbnail")
        try expect(!showsMark(favorite) && visibleColors(favorite).isEmpty, "Photos favorite has no local pick or color badge")
        try expect(showsStars(4), "the displayed asset shows its preserved local rating over native stars")
        let reads = assets.reads
        let requests = source.requests.count
        writer.setPicked(false, ids: ["0"])
        writer.setColor(nil, ids: ["0"])
        try drainMainQueue()
        try expect(!showsMark(picked) && visibleColors(picked).isEmpty, "a store change clears both visible badges")
        try expect(assets.reads - reads < 64 && source.requests.count == requests,
                   "refreshing badges keeps thumbnail requests and avoids reading the full album")
        viewer.navigateForward(nil)
        try expect(showsStars(3) && !showsStars(4), "paging shows the next asset's native rating")
        source.changed?()
        source.loads.last?.finish([], Assets(ids, natives: ["0": 2, "1": 5], favorites: ["1"]))
        try expect(viewer.displayedAsset?.id == "1" && showsStars(5), "a refreshed native rating follows the same asset")
        let oldToolbarMode = ViewerViewController.toolbarMode
        ViewerViewController.toolbarMode = .edges
        defer { ViewerViewController.toolbarMode = oldToolbarMode }
        viewer.toggleInfoPanel(nil)
        viewer.view.layoutSubtreeIfNeeded()
        let chrome = descendants(viewer.view)
        guard let rating = chrome.first(where: { $0 is ViewerRatingBadge }),
              let panel = chrome.first(where: { $0.identifier?.rawValue == "photoLibrary.details" }),
              let bar = chrome.first(where: { $0.identifier?.rawValue == "photoLibrary.browse" }) else {
            throw Failure("missing Photos browse controls, details or rating badge")
        }
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: viewer.view) }
        /// A hidden bar is neither drawn nor hit-tested, so only a visible one constrains the badge.
        func expectRatingClearance(barShown: Bool, _ stage: String) throws {
            viewer.view.layoutSubtreeIfNeeded()
            let ratingFrame = frame(rating)
            let barIsVisible = !bar.isHiddenOrHasHiddenAncestor && bar.alphaValue > 0.99
            try expect(barIsVisible == barShown, "the photo actions are \(barShown ? "visible" : "hidden") (\(stage))")
            try expect(!rating.isHiddenOrHasHiddenAncestor && !panel.isHiddenOrHasHiddenAncestor &&
                       !ratingFrame.intersects(frame(panel)) &&
                       (!barShown || !ratingFrame.intersects(frame(bar))),
                       "the rating badge avoids the info panel and bottom controls in a 640-point window (\(stage): " +
                       "rating \(ratingFrame), panel \(frame(panel)), bar \(frame(bar)))")
        }
        let restingY = frame(rating).minY
        // Hover the bottom edge so the bar is really shown; a hidden bar has no layout meaning.
        func revealActions() throws {
            SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
            try wait("the bottom edge did not reveal the Photos photo actions") {
                !bar.isHiddenOrHasHiddenAncestor && bar.alphaValue > 0.99
            }
        }
        try revealActions()
        // Root coordinates are not flipped: a badge above the bar has minY >= bar.maxY.
        // The badge rises with the bar's fade, so wait until it has cleared the bar's top edge.
        try wait("the rating badge did not rise above the shown photo actions (rating \(frame(rating)), bar \(frame(bar)))") {
            frame(rating).minY >= frame(bar).maxY
        }
        try expectRatingClearance(barShown: true, "bar shown")
        // Leaving the bottom zone hides the bar again; the badge drops back to where it rests
        // when no bar has ever been shown, and still avoids the floating panel.
        viewer.exitBrowsePointer()
        try wait("the photo actions did not hide after leaving the bottom zone") { bar.isHiddenOrHasHiddenAncestor }
        try wait("the rating badge did not drop back to its resting position (rating \(frame(rating)), expected y \(restingY))") {
            abs(frame(rating).minY - restingY) <= 1
        }
        try expectRatingClearance(barShown: false, "bar hidden")
        try revealActions()
        viewer.toggleInfoPanel(nil)
        ViewerViewController.showRatingBadge = false
        SettingsWindowController.notify(.rating)
        try expect(!showsStars(5), "the bottom rating badge follows the shared setting")
        ViewerViewController.showRatingBadge = true
        SettingsWindowController.notify(.rating)
        viewer.navigateForward(nil)
        try expect(!showsStars(5), "an unrated asset clears the preceding rating")
    }

    private static func bulkSelection() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "bulk", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        try KeyWindowShim.withKey(window) {
            viewer.selectAll(nil)
            try expect(viewer.orderedSelectionIDs == ["a", "b", "c"], "bulk fixture selects all assets")
            viewer.setRatingSelection(5)
            _ = viewer.applyShortcut(.tagGreen)
            _ = viewer.applyShortcut(.mark)
            try expect(source.ratingWrites.map(\.ids) == [["a", "b", "c"]], "the rating write covers the selection")
            let store = viewer.picksStore
            try expect(["a", "b", "c"].allSatisfy { !store.isPicked($0) && store.color(of: $0) == nil },
                       "local picks and colors are disabled for the whole selection")
            viewer.setRatingSelection(0)
            try expect(source.ratingWrites.last?.rating == 0, "rating zero clears the native rating")
        }
    }

    private static func contextTargeting() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "context", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        let strip = viewer.strip
        _ = strip.collectionView.onContextMenu?(2)
        try expect(viewer.contextAsset?.id == "c", "the context menu targets the clicked thumbnail")
        let menu = strip.collectionView.onContextMenu?(2)
        let rating = menu.flatMap { findItem($0, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 4) }
        try expect(rating != nil, "the context menu offers rating commands")
        try KeyWindowShim.withKey(window) {
            viewer.setLibraryRatingMenu(rating!)
            try expect(source.ratingWrites.last?.ids == ["c"], "a context rating writes only the clicked asset")
            try expect(viewer.picksStore.localRating(of: "a") == nil && viewer.picksStore.localRating(of: "b") == nil,
                       "neighbours stay untouched")
            source.readOnly[.properties] = ["c"]
            try expect(!viewer.validateMenuItem(rating!), "a retained thumbnail command rechecks property access")
            viewer.setLibraryRatingMenu(rating!)
            source.readOnly[.properties] = []
            strip.collectionView.onClick?(0, [])
            viewer.setLibraryRatingMenu(rating!)
            try expect(source.ratingWrites.count == 1, "a stale thumbnail command cannot mutate a new selection")
        }
    }

    private static func pickingMenus() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let assets = Assets(["a", "b", "c"])
        let (viewer, source, window) = try makeViewer(library: "menu-help", defaults: defaults, assets: assets)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = false
        viewer.picksStore.setLocalRating(4, ids: ["a"])
        let requiresSupport = L10n.t("lib.rating.requiresSupport", "需要 macOS 27+ 的 Photos 评分支持")
        let readOnly = L10n.t("lib.rating.readOnlySelection", "所选照片在系统图库中为只读")
        try KeyWindowShim.withKey(window) {
            for (surface, menu) in [("canvas", viewer.canvas.menu),
                                    ("filmstrip", viewer.strip.collectionView.onContextMenu?(0)),
                                    ("culling button", viewer.buildPickFilterMenu())] {
                guard let menu else { throw Failure("missing \(surface) menu") }
                prepareMenu(menu)
                for key in ["lib.pick.mark", "menu.tags"] {
                    let item = menu.items.first { $0.identifier?.rawValue == key }
                    try expect(item == nil, "\(surface) omits unavailable \(key)")
                }
                let filter = #selector(viewer.setPickFilter(_:))
                try expect(findItem(menu, action: filter, tag: LibraryPickFilterTag.picked) == nil &&
                           findItem(menu, action: filter, tag: LibraryPickFilterTag.color(TagColor.orange.index)) == nil,
                           "no legacy filters without legacy data")
                guard let rating = findItem(menu, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 4) else {
                    throw Failure("missing \(surface) rating command")
                }
                try expectMenuReason(rating.parent, requiresSupport, "\(surface) Rating")
                rating.menu?.update()
                try expect(!rating.isEnabled && rating.state == .on, "\(surface) shows the legacy rating as read-only")
            }
            source.supportsNativeRatings = true
            source.readOnly[.properties] = ["a"]
            let menu = viewer.buildPickFilterMenu()
            guard let rating = findItem(menu, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 4) else {
                throw Failure("missing read-only rating command")
            }
            prepareMenu(menu)
            rating.menu?.update()
            try expectMenuReason(rating.parent, readOnly, "read-only selection")
            try expect(!rating.isEnabled && rating.state == .on, "read-only selection shows the legacy rating")
            try expect(source.ratingWrites.isEmpty, "inspecting disabled ratings performs no writes")
            source.supportsNativeRatings = false
            viewer.selectAll(nil)
            let bulkMenu = viewer.buildPickFilterMenu()
            guard let bulkRating = findItem(bulkMenu, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 4) else {
                throw Failure("missing bulk rating command")
            }
            let reads = assets.reads
            bulkRating.menu?.update()
            try expect(!bulkRating.isEnabled && bulkRating.state == .mixed && assets.reads == reads,
                       "older systems show mixed legacy ratings without reading the Photos asset snapshot again")
        }
    }

    private static func favoriteDistinction() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "distinct", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        _ = viewer.applyShortcut(.mark)
        viewer.setRatingSelection(4)
        _ = viewer.applyShortcut(.tagBlue)
        try expect(source.favoriteWrites.isEmpty, "pick, rating and color commands never write the favorite flag")
        try KeyWindowShim.withKey(window) { viewer.toggleFavoriteSelection() }
        try drainMainQueue()
        try expect(source.favoriteWrites.count == 1 && source.favoriteWrites[0].favorite
                   && source.favoriteWrites[0].ids == ["a"], "the favorite command writes the favorite flag")
        _ = viewer.applyShortcut(.mark)
        try expect(source.favoriteWrites.count == 1, "unmarking still never touches favorites")
    }

    private static func inactiveViewer() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "inactive", defaults: defaults)
        let other = NSWindow(contentViewController: NSViewController())
        defer { viewer.stop(); window.orderOut(nil); other.orderOut(nil) }
        source.supportsNativeRatings = true
        try KeyWindowShim.withKey(other) {
            _ = viewer.applyShortcut(.rate5)
            viewer.toggleFavoriteSelection()
            try expect(source.ratingWrites.isEmpty && source.favoriteWrites.isEmpty, "a background Photos viewer accepted a write")
        }
    }

    private static func appMenu() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "app-menu", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        try KeyWindowShim.withKey(window) {
            viewer.focusCanvas()
            guard let main = NSApp.mainMenu,
                  let rating = findItem(main, action: #selector(ViewerViewController.setRatingMenu(_:)), tag: 4),
                  let favorite = findItem(main, action: #selector(viewer.toggleFavoriteMenu(_:)), tag: 0)
            else { throw Failure("the installed application menu must contain ratings and favorite") }
            func enabled(_ item: NSMenuItem) -> Bool {
                item.menu?.update()
                return item.isEnabled
            }
            guard let photoMenu = favorite.menu,
                  let mark = findItem(photoMenu, action: #selector(ViewerViewController.toggleMark(_:)), tag: 0),
                  let label = findItem(photoMenu, action: #selector(ViewerViewController.setTagColorMenu(_:)), tag: TagColor.orange.index)
            else { throw Failure("missing Photos menu actions") }
            prepareMenu(photoMenu)
            try expect(mark.isHidden && label.parent?.isHidden == true, "Photos hides folder-only commands")
            try expectMenuReason(rating.parent, L10n.t("lib.rating.requiresSupport", "需要 macOS 27+ 的 Photos 评分支持"), "Photo menu Rating")
            try expect(!enabled(rating) && enabled(favorite), "older runtimes offer only the native favorite")
            viewer.picksStore.setColor(.orange, ids: ["c"])
            prepareMenu(photoMenu)
            guard let filter = findItem(main, action: #selector(ViewerViewController.setTagFilter(_:)), tag: TagColor.orange.index),
                  let filterMenu = filter.menu, filter.parent?.isHidden == false, enabled(filter) else { throw Failure("the legacy color filter must stay available") }
            filterMenu.performActionForItem(at: filterMenu.index(of: filter))
            try expect(viewer.debugVisibleIDs == ["c"], "the app menu filters preserved labels")
            filterMenu.performActionForItem(at: filterMenu.index(of: filter))
            viewer.strip.collectionView.onClick?(0, [])
            source.supportsNativeRatings = true
            prepareMenu(photoMenu)
            try expect(rating.parent?.title == L10n.t("menu.rating", "评分") && rating.parent?.toolTip == nil,
                       "native rating support clears the version explanation")
            try expect(enabled(rating), "the real star menu resolves to an enabled Photos target")
            guard let ratings = rating.menu else { throw Failure("missing rating submenu") }
            ratings.performActionForItem(at: ratings.index(of: rating))
            try expect(source.ratingWrites.last?.ids == ["a"], "app menu dispatch reached the Photos source")
            photoMenu.performActionForItem(at: photoMenu.index(of: favorite))
            try expect(source.favoriteWrites.map(\.ids) == [["a"]], "the actual favorite item reached the Photos source")
            viewer.selectAll(nil)
            source.readOnly[.properties] = ["b"]
            prepareMenu(photoMenu)
            try expectMenuReason(rating.parent, L10n.t("lib.rating.readOnlySelection", "所选照片在系统图库中为只读"), "Photo menu read-only selection")
            try expect(!enabled(rating) && !enabled(favorite), "one unavailable asset disables the whole selection")
            viewer.setRatingSelection(2)
            viewer.toggleFavoriteSelection()
            try expect(source.ratingWrites.count == 1 && source.favoriteWrites.count == 1, "dispatch rechecks every selected asset")
            try expect(!enabled(label) && viewer.picksStore.color(of: "c") == .orange, "legacy labels remain read-only")
            for action in [#selector(ViewerViewController.toggleMark(_:)), #selector(ViewerViewController.clearTagColors(_:)),
                           #selector(ViewerViewController.renameCurrent(_:)), #selector(ViewerViewController.trashCurrent(_:)),
                           #selector(ViewerViewController.saveRotation(_:))] {
                guard let item = findItem(main, action: action, tag: 0) else { throw Failure("missing app command \(action)") }
                try expect(!enabled(item), "unavailable Photos command enabled: \(action)")
            }
        }
        let folderWindow = NSWindow(contentViewController: ViewerViewController())
        defer { folderWindow.orderOut(nil) }
        try KeyWindowShim.withKey(folderWindow) {
            guard let main = NSApp.mainMenu,
                  let mark = findItem(main, action: #selector(ViewerViewController.toggleMark(_:)), tag: 0), let photoMenu = mark.menu,
                  let label = findItem(main, action: #selector(ViewerViewController.setTagColorMenu(_:)), tag: TagColor.orange.index),
                  let rating = findItem(main, action: #selector(ViewerViewController.setRatingMenu(_:)), tag: 4)
            else { throw Failure("missing folder culling menu actions") }
            prepareMenu(photoMenu)
            try expect(!mark.isHidden && label.parent?.isHidden == false && mark.title == L10n.t("menu.mark", "标记这张") && mark.toolTip == nil
                       && label.parent?.title == L10n.t("menu.tags", "颜色标签") && label.parent?.toolTip == nil
                       && rating.parent?.title == L10n.t("menu.rating", "评分") && rating.parent?.toolTip == nil,
                       "switching to a folder clears the Photos explanations")
        }
    }

    private static func filtering() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "filter", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.picksStore.setPicked(true, ids: ["b"])
        viewer.picksStore.setLocalRating(3, ids: ["c"])
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.picked))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["b"], "the picked filter narrows the filmstrip")
        try expect(viewer.displayedAsset?.id == "b", "the display follows the narrowed set")
        let invalidations = source.loadInvalidations
        viewer.revalidateSnapshot()
        try expect(source.loadInvalidations > invalidations, "explicit validation bypasses the cached album")
        source.loads.last?.finish([], Assets(["a", "b", "c"], natives: [:]))
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.rating(3)))
        try wait("latest filter wins during a scope refresh") { viewer.displayedAsset?.id == "c" }
        try expect(viewer.debugVisibleIDs == ["c"], "a rating filter narrows by the effective rating")
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.all))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a", "b", "c"], "clearing the filter restores every asset")
        try expect(viewer.displayedAsset != nil, "a displayed asset survives the round trip")
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.rating(5)))
        try drainMainQueue()
        let clear = viewer.canvas.superview?.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
            .compactMap { $0 as? NSButton }.first { $0.title == L10n.t("library.clearFilters", "清除筛选条件") }
        try expect(viewer.debugVisibleIDs.isEmpty && clear?.isHidden == false, "empty filter offers recovery")
        clear?.performClick(nil)
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a", "b", "c"], "clear button restores the album")
        source.hasLimitedAccess = true
        source.changed?()
        try drainMainQueue()
        source.loads.last?.finish([], Assets([]))
        try drainMainQueue()
        try expect(viewer.albums.menu?.items.last?.identifier?.rawValue == "library.settings" &&
                   clear?.title == L10n.t("library.settings", "系统设置…") && clear?.isHidden == false,
                   "limited access offers Settings in the album menu and empty view")
    }

    private static func pickNotification() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "notify", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.picked))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs.isEmpty, "the filter starts without matches")
        viewer.picksStore.setPicked(true, ids: ["a"])
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a"], "a pick change re-applies the active filter")
        viewer.revalidateSnapshot()
        source.loads.last?.finish([], Assets(["a", "b", "c"]))
        viewer.picksStore.setPicked(true, ids: ["b"])
        try wait("new picks survive an in-flight filter refresh") { viewer.debugVisibleIDs == ["a", "b"] }
    }

    private static func crossWindow() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "cross", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        viewer.picksStore.setPicked(true, ids: ["c"])
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.picked))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["c"], "the filter matches before the external change")
        source.nativeRatings = ["a": 5]
        source.loads.removeAll()
        source.changed?()
        source.loads.last?.finish([], Assets(["a", "b", "c"], natives: ["a": 5]))
        try drainMainQueue()
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["c"], "an external change keeps the active filter applied")
        try KeyWindowShim.withKey(window) {
            viewer.selectAll(nil)
            viewer.setRatingSelection(5)
            try expect(source.ratingWrites.last?.ids == ["c"], "commands keep operating on the narrowed selection")
        }
    }

    private static func deniedPermission() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "denied", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.permission = .denied
        try KeyWindowShim.withKey(window) {
            viewer.selectAll(nil)
            try expect(viewer.orderedSelectionIDs.isEmpty, "denied access clears the working selection")
            viewer.setRatingSelection(3)
            _ = viewer.applyShortcut(.mark)
            viewer.toggleFavoriteSelection()
            try expect(source.ratingWrites.isEmpty && source.favoriteWrites.isEmpty,
                       "denied access performs no writes")
            let menu = viewer.picksMenu(for: LibraryImageItem(id: "a", pixelSize: .zero, modificationDate: nil), target: nil)
            let rating = findItem(menu, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 3)
            try expect(rating == nil || !viewer.validateMenuItem(rating!),
                       "denied access disables rating commands")
        }
    }

    private static func failedWrite() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "failed", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.picksStore.setLocalRating(4, ids: ["a"])
        source.supportsNativeRatings = true
        source.failAllWrites = true
        try KeyWindowShim.withKey(window) { viewer.setRatingSelection(2) }
        try drainMainQueue()
        try expect(viewer.lastWriteFailure != nil, "a failed native write is reported to the user")
        try expect(viewer.picksStore.localRating(of: "a") == 4,
                   "a failed native write preserves the previous local rating")
    }

    private static func shortcutRouting() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "shortcut", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        for code: UInt16 in [6, 7, 8, 9] {
            try expect(Shortcuts.isReserved(KeyCombo(keyCode: code, mods: .command, chars: "")), "standard edit shortcut is reserved")
        }
        try expect(Shortcuts.isReserved(KeyCombo(keyCode: 6, mods: [.shift, .command], chars: "z")), "redo is reserved")
        try KeyWindowShim.withKey(window) {
            viewer.focusCanvas()
            let original = Shortcuts.combo(for: .rate3)
            defer { Shortcuts.set(original, for: .rate3) }
            Shortcuts.set(KeyCombo(keyCode: 38, mods: .command, chars: "j"), for: .rate3)
            viewer.toggleCleanup(nil)
            defer { viewer.reviewView?.finish(nil) }
            try expect(viewer.reviewView != nil && viewer.helpContext.lines.contains(ContextHelp.closeCleanup),
                       "the still viewer closes the background cleanup window with Escape")
            try expect(ContextHelp.ratings.map(viewer.helpContext.lines.contains) == true &&
                       !viewer.helpContext.lines.contains { $0.hasPrefix("1   ") },
                       "the Photos viewer keeps its custom rating keys during cleanup")
            guard let main = NSApp.mainMenu, let cleanup = viewer.reviewView?.window,
                  let rating = findItem(main, action: #selector(ViewerViewController.setRatingMenu(_:)), tag: 3)
            else { throw Failure("missing rating menu or Cleanup window") }
            rating.menu?.update()
            try expect(rating.isEnabled && !ViewerCommandContext(key: cleanup).canRate,
                       "only the focused Photos viewer can rate while Cleanup is open")
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j",
                isARepeat: false, keyCode: 38)!
            try expect(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "custom rating reaches the active Photos viewer")
        }
        try drainMainQueue()
        try expect(source.ratingWrites.first?.rating == 3, "a rating shortcut writes the current selection")
        _ = viewer.applyShortcut(.mark)
        try expect(!viewer.picksStore.isPicked("a"), "the mark shortcut cannot change a pick")
        viewer.picksStore.setPicked(true, ids: ["a"]) // Legacy data remains filterable.
        _ = viewer.applyShortcut(.markedOnly)
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a"], "the marked-only shortcut applies the pick filter")
        _ = viewer.applyShortcut(.tagRed)
        try expect(viewer.picksStore.color(of: "a") == nil, "color shortcuts cannot write local labels")
        try KeyWindowShim.withKey(window) { _ = viewer.applyShortcut(.rate0) }
        try expect(source.ratingWrites.last?.rating == 0, "the no-rating shortcut clears the rating")
    }

    private static func filterItem(tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(SystemPhotoLibraryViewController.setPickFilter(_:)),
                              keyEquivalent: "")
        item.tag = tag
        return item
    }
}
#endif
