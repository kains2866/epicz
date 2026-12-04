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
        var count: Int { ids.count }
        init(_ ids: [String], natives: [String: Int] = [:], favorites: Set<String> = []) {
            self.ids = ids
            self.natives = natives
            self.favorites = favorites
        }
        func item(at index: Int) -> LibraryImageItem {
            LibraryImageItem(id: ids[index], pixelSize: CGSize(width: 24, height: 16),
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
        let viewer = SystemPhotoLibraryViewController(source: source)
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

    static func run() -> Int32 {
        var failures: Int32 = 0
        let cases: [(String, () throws -> Void)] = [
            ("store keeps picks, colors and ratings scoped to library and asset", storeScoping),
            ("local rating backs an asset when the runtime lacks native ratings", localFallback),
            ("a pre-existing local rating survives an upgrade and migrates on user write", upgradePreservation),
            ("bulk commands cover the ordered selection", bulkSelection),
            ("a filmstrip context command targets only the clicked asset", contextTargeting),
            ("picks stay distinct from the Photos favorite", favoriteDistinction),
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

    private static func storeScoping() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let first = LibraryPicksStore(libraryIdentifier: "library-one", defaults: defaults)
        let second = LibraryPicksStore(libraryIdentifier: "library-two", defaults: defaults)
        first.setPicked(true, ids: ["a"])
        first.setColor(.red, ids: ["a"])
        first.setLocalRating(4, ids: ["a"])
        try expect(!second.isPicked("a") && second.color(of: "a") == nil && second.localRating(of: "a") == nil,
                   "a second library must not inherit the first library's picks")
        let reopened = LibraryPicksStore(libraryIdentifier: "library-one", defaults: defaults)
        try expect(reopened.isPicked("a") && reopened.color(of: "a") == .red && reopened.localRating(of: "a") == 4,
                   "picks persist across a reopened store")
        first.setColor(nil, ids: ["a"])
        first.setPicked(false, ids: ["a"])
        let cleared = LibraryPicksStore(libraryIdentifier: "library-one", defaults: defaults)
        try expect(!cleared.isPicked("a") && cleared.color(of: "a") == nil, "clearing removes stored values")
        try expect(LibraryRatingResolver.effective(local: 2, native: nil) == 2
                   && LibraryRatingResolver.effective(local: nil, native: 5) == 5
                   && LibraryRatingResolver.effective(local: nil, native: nil) == nil,
                   "effective rating resolves local before native")
    }

    private static func localFallback() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "fallback", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = false
        viewer.picksStore.setLocalRating(3, ids: ["a"])
        try expect(viewer.effectiveRating(for: viewer.displayedAsset!) == 3,
                   "without native ratings the local rating is shown")
        try expect(viewer.effectiveRating(for: viewer.assets?.item(at: 1)) == nil,
                   "an unmarked asset shows no rating")
    }

    private static func upgradePreservation() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = LibraryPicksStore(libraryIdentifier: "upgrade", defaults: defaults)
        store.setLocalRating(4, ids: ["a"])
        // The runtime gains native ratings (macOS 27); the local value must remain visible.
        let (viewer, source, window) = try makeViewer(library: "upgrade", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        source.supportsNativeRatings = true
        try expect(viewer.effectiveRating(for: viewer.displayedAsset!) == 4,
                   "the preserved local rating wins until the user rewrites it")
        source.loads.removeAll()
        source.changed?()
        source.loads.last?.finish([], Assets(["a", "b", "c"], natives: ["b": 5]))
        try drainMainQueue()
        try drainMainQueue()
        viewer.setRatingSelection(2)
        try drainMainQueue()
        try expect(source.ratingWrites.map(\.rating) == [2] && source.ratingWrites[0].ids == ["a"],
                   "rewriting moves the rating to the native store")
        try expect(viewer.picksStore.localRating(of: "a") == nil, "a migrated local rating is removed")
        try expect(viewer.effectiveRating(for: viewer.assets?.item(at: 1)) == 5,
                   "assets without local data use the native rating")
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
            viewer.setBulkColor(.green)
            viewer.setBulkPicked(true)
            try expect(source.ratingWrites.map(\.ids) == [["a", "b", "c"]], "the rating write covers the selection")
            let store = viewer.picksStore
            try expect(["a", "b", "c"].allSatisfy { store.isPicked($0) && store.color(of: $0) == .green },
                       "picks and colors cover the selection")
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
        let strip = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? FilmstripView }.first
        _ = strip?.collectionView.onContextMenu?(2)
        try expect(viewer.contextAsset?.id == "c", "the context menu targets the clicked thumbnail")
        let menu = strip?.collectionView.onContextMenu?(2)
        let rating = menu.flatMap { findItem($0, action: #selector(viewer.setLibraryRatingMenu(_:)), tag: 4) }
        try expect(rating != nil, "the context menu offers rating commands")
        try KeyWindowShim.withKey(window) {
            viewer.setLibraryRatingMenu(rating!)
            try expect(source.ratingWrites.last?.ids == ["c"], "a context rating writes only the clicked asset")
            try expect(viewer.picksStore.localRating(of: "a") == nil && viewer.picksStore.localRating(of: "b") == nil,
                       "neighbours stay untouched")
        }
    }

    private static func favoriteDistinction() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, source, window) = try makeViewer(library: "distinct", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.setBulkPicked(true)
        viewer.setRatingSelection(4)
        viewer.setBulkColor(.blue)
        try expect(source.favoriteWrites.isEmpty, "pick, rating and color commands never write the favorite flag")
        viewer.toggleFavoriteSelection()
        try drainMainQueue()
        try expect(source.favoriteWrites.count == 1 && source.favoriteWrites[0].favorite
                   && source.favoriteWrites[0].ids == ["a"], "the favorite command writes the favorite flag")
        viewer.setBulkPicked(false)
        try expect(source.favoriteWrites.count == 1, "unmarking still never touches favorites")
    }

    private static func filtering() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, _, window) = try makeViewer(library: "filter", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.picksStore.setPicked(true, ids: ["b"])
        viewer.picksStore.setLocalRating(3, ids: ["c"])
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.picked))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["b"], "the picked filter narrows the filmstrip")
        try expect(viewer.displayedAsset?.id == "b", "the display follows the narrowed set")
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.rating(3)))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["c"], "a rating filter narrows by the effective rating")
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.all))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a", "b", "c"], "clearing the filter restores every asset")
        try expect(viewer.displayedAsset != nil, "a displayed asset survives the round trip")
    }

    private static func pickNotification() throws {
        let (defaults, suite) = try isolatedDefaults()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let (viewer, _, window) = try makeViewer(library: "notify", defaults: defaults)
        defer { viewer.stop(); window.orderOut(nil) }
        viewer.setPickFilter(filterItem(tag: LibraryPickFilterTag.picked))
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs.isEmpty, "the filter starts without matches")
        viewer.picksStore.setPicked(true, ids: ["a"])
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a"], "a pick change re-applies the active filter")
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
            viewer.setBulkPicked(true)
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
        viewer.setRatingSelection(2)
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
        _ = viewer.applyShortcut(.rate3)
        try drainMainQueue()
        try expect(source.ratingWrites.first?.rating == 3, "a rating shortcut writes the current selection")
        _ = viewer.applyShortcut(.mark)
        try expect(viewer.picksStore.isPicked("a"), "the mark shortcut toggles the pick flag")
        _ = viewer.applyShortcut(.markedOnly)
        try drainMainQueue()
        try expect(viewer.debugVisibleIDs == ["a"], "the marked-only shortcut applies the pick filter")
        _ = viewer.applyShortcut(.tagRed)
        try expect(viewer.picksStore.color(of: "a") == .red, "a color shortcut writes the color label")
        _ = viewer.applyShortcut(.rate0)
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
