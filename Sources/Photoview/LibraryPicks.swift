import AppKit
import Foundation

enum LibraryPickMenu {
    static let ratingIdentifier = NSUserInterfaceItemIdentifier("menu.rating")
    static var ratingTitle: String { L10n.t("menu.rating", "评分") }
    static var folderOnly: String { L10n.t("lib.culling.folderOnly", "仅适用于文件夹中的照片") }

    static func describe(_ item: NSMenuItem, title: String, reason: String?) {
        // AppKit exposes the native title to accessibility clients even for a disabled item.
        item.title = reason.map { L10n.f("lib.culling.commandWithReason", "%1$@（%2$@）", title, $0) } ?? title
        item.toolTip = reason
        item.setAccessibilityHelp(reason)
    }
}

// Issue #39: local culling state for Photos assets. Picks, color labels and local
// ratings are Flipic's own data: they are scoped to one library plus the asset
// localIdentifier, and they stay separate from the Photos favorite flag and from
// the native per-asset rating once the system provides one (macOS 27).

/// A preserved local rating always wins over the native value until the user
/// rewrites it, so ratings set on older systems survive an upgrade unchanged.
enum LibraryRatingResolver {
    static func effective(local: Int?, native: Int?) -> Int? {
        if let local { return min(max(local, 0), 5) }
        if let native { return min(max(native, 0), 5) }
        return nil
    }
}

/// Snapshot of the local culling state for one library.
struct LibraryPicksState {
    var picks: Set<String> = []
    var colors: [String: TagColor] = [:]
    var ratings: [String: Int] = [:]
    func isPicked(_ id: String) -> Bool { picks.contains(id) }
    func color(of id: String) -> TagColor? { colors[id] }
    func rating(of id: String) -> Int? { ratings[id] }
}

/// Persists local picks, color labels and fallback ratings in UserDefaults.
/// Keys are namespaced by library so two libraries never share culling data.
final class LibraryPicksStore {
    static let didChangeNotification = Notification.Name("LibraryPicksStoreDidChange")

    let libraryIdentifier: String
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(libraryIdentifier: String, defaults: UserDefaults = .standard) {
        self.libraryIdentifier = libraryIdentifier
        self.defaults = defaults
    }

    private func key(_ suffix: String) -> String { "library.picks.\(libraryIdentifier).\(suffix)" }

    func state() -> LibraryPicksState {
        lock.lock(); defer { lock.unlock() }
        var state = LibraryPicksState()
        state.picks = Set(stringArray(key("picked")))
        let colorValues = stringArray(key("colors"))
        var colors: [String: TagColor] = [:]
        for entry in colorValues {
            let parts = entry.split(separator: "\n", maxSplits: 1)
            if parts.count == 2, let color = TagColor.fromXMP(String(parts[0])) {
                colors[String(parts[1])] = color
            }
        }
        state.colors = colors
        var ratings: [String: Int] = [:]
        for entry in stringArray(key("ratings")) {
            let parts = entry.split(separator: "\n", maxSplits: 1)
            if parts.count == 2, let value = Int(parts[0]) {
                ratings[String(parts[1])] = min(max(value, 0), 5)
            }
        }
        state.ratings = ratings
        return state
    }

    func isPicked(_ id: String) -> Bool { state().isPicked(id) }
    func color(of id: String) -> TagColor? { state().color(of: id) }
    func localRating(of id: String) -> Int? { state().rating(of: id) }

    /// Computes the mutation under the lock, then notifies observers after it
    /// is released so reentrant reads from handlers cannot deadlock.
    private func mutate(_ change: () -> Bool) {
        let changed = change()
        if changed { notify() }
    }

    func setPicked(_ picked: Bool, ids: [String]) {
        mutate { [self] in
            lock.lock(); defer { lock.unlock() }
            var picks = Set(stringArray(key("picked")))
            var changed = false
            for id in ids {
                if picked ? picks.insert(id).inserted : picks.remove(id) != nil { changed = true }
            }
            guard changed else { return false }
            defaults.set(Array(picks).sorted(), forKey: key("picked"))
            return true
        }
    }

    func setColor(_ color: TagColor?, ids: [String]) {
        mutate { [self] in
            lock.lock(); defer { lock.unlock() }
            var colors: [String: String] = [:]
            for entry in stringArray(key("colors")) {
                let parts = entry.split(separator: "\n", maxSplits: 1)
                if parts.count == 2 { colors[String(parts[1])] = String(parts[0]) }
            }
            var changed = false
            for id in ids {
                if let color {
                    if colors[id] != color.xmpLabel { colors[id] = color.xmpLabel; changed = true }
                } else if colors.removeValue(forKey: id) != nil { changed = true }
            }
            guard changed else { return false }
            let stored = colors.map { "\($0.value)\n\($0.key)" }.sorted()
            defaults.set(stored.isEmpty ? nil : stored, forKey: key("colors"))
            return true
        }
    }

    /// Writes a local fallback rating; pass nil to remove the local entry.
    func setLocalRating(_ rating: Int?, ids: [String]) {
        mutate { [self] in
            lock.lock(); defer { lock.unlock() }
            let clamped = rating.map { min(max($0, 0), 5) }
            var ratings: [String: Int] = [:]
            for entry in stringArray(key("ratings")) {
                let parts = entry.split(separator: "\n", maxSplits: 1)
                if parts.count == 2, let value = Int(parts[0]) { ratings[String(parts[1])] = value }
            }
            var changed = false
            for id in ids {
                if let clamped {
                    if ratings[id] != clamped { ratings[id] = clamped; changed = true }
                } else if ratings.removeValue(forKey: id) != nil { changed = true }
            }
            guard changed else { return false }
            let stored = ratings.map { "\($0.value)\n\($0.key)" }.sorted()
            defaults.set(stored.isEmpty ? nil : stored, forKey: key("ratings"))
            return true
        }
    }

    private func stringArray(_ key: String) -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}

/// Filter applied on top of a library snapshot. Rating and color filters use the
/// effective (local-then-native) values so both origins behave the same.
struct LibraryFilter: Equatable {
    var picksOnly = false
    var minRating: Int?
    var color: TagColor?

    var isActive: Bool { picksOnly || minRating != nil || color != nil }

    func matches(_ item: LibraryImageItem, state: LibraryPicksState, nativeRating: Int?) -> Bool {
        if picksOnly, !state.isPicked(item.id) { return false }
        if let minRating {
            let local = state.rating(of: item.id)
            guard let effective = LibraryRatingResolver.effective(local: local, native: nativeRating),
                  effective >= minRating else { return false }
        }
        if let color, state.color(of: item.id) != color { return false }
        return true
    }
}

/// Tags for the filter menu items (menu tag transport only; not persisted).
enum LibraryPickFilterTag {
    static let all = 0
    static let picked = 1
    static func rating(_ stars: Int) -> Int { 100 + min(max(stars, 1), 5) }
    static func color(_ index: Int) -> Int { 200 + index }
    static func ratingValue(_ tag: Int) -> Int? { (100..<106).contains(tag) ? tag - 100 : nil }
    static func colorIndex(_ tag: Int) -> Int? {
        TagColor.allCases.first { color($0.index) == tag }?.index
    }
}

/// A snapshot narrowed to the assets the active filter keeps. Positions stay
/// stable while the filter is applied; the base snapshot remains untouched.
struct LibraryFilteredAssets: LibraryAssets {
    private let base: LibraryAssets
    private let ids: [String]
    private let baseIndices: [Int]
    let count: Int

    init?(base: LibraryAssets, filter: LibraryFilter, state: LibraryPicksState) {
        guard filter.isActive else { return nil }
        var kept: [String] = []
        var indices: [Int] = []
        for index in 0..<base.count {
            let item = base.item(at: index)
            if filter.matches(item, state: state, nativeRating: item.nativeRating) {
                kept.append(item.id)
                indices.append(index)
            }
        }
        self.base = base
        self.ids = kept
        self.baseIndices = indices
        self.count = kept.count
    }

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        return base.item(at: baseIndices[index])
    }

    func index(of id: String) -> Int? { ids.firstIndex(of: id) }
}
