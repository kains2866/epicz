import Foundation

// Issue #39: local culling state for Photos assets. Picks, color labels and local
// ratings are Flipic's own data: they are scoped to one library plus the asset
// localIdentifier, and they stay separate from the Photos favorite flag and from
// the native per-asset rating once the system provides one (macOS 27).

/// A preserved local rating always wins over the native value until the user
/// rewrites it, so ratings set on older systems survive an upgrade unchanged.
package enum LibraryRatingResolver {
    package static func effective(local: Int?, native: Int?) -> Int? {
        if let local { return min(max(local, 0), 5) }
        if let native { return min(max(native, 0), 5) }
        return nil
    }
}

/// Snapshot of the local culling state for one library.
package struct LibraryPicksState {
    fileprivate var picks: Set<String> = []
    fileprivate var colors: [String: TagColor] = [:]
    fileprivate var ratings: [String: Int] = [:]

    package init() {}

    package var hasPicks: Bool { !picks.isEmpty }
    package var hasColors: Bool { !colors.isEmpty }
    package func isPicked(_ id: String) -> Bool { picks.contains(id) }
    package func color(of id: String) -> TagColor? { colors[id] }
    package func rating(of id: String) -> Int? { ratings[id] }
}

/// Persists local picks, color labels and fallback ratings in UserDefaults.
/// Keys are namespaced by library so two libraries never share culling data.
package final class LibraryPicksStore {
    package static let didChangeNotification = Notification.Name("LibraryPicksStoreDidChange")

    package let libraryIdentifier: String
    private let defaults: UserDefaults
    private let decodeColor: (String) -> TagColor?
    private let lock = NSLock()

    package init(libraryIdentifier: String, defaults: UserDefaults, decodeColor: @escaping (String) -> TagColor?) {
        self.libraryIdentifier = libraryIdentifier
        self.defaults = defaults
        self.decodeColor = decodeColor
    }

    private func key(_ suffix: String) -> String { "library.picks.\(libraryIdentifier).\(suffix)" }

    package func state() -> LibraryPicksState {
        lock.lock(); defer { lock.unlock() }
        var state = LibraryPicksState()
        state.picks = Set(stringArray(key("picked")))
        let colorValues = stringArray(key("colors"))
        var colors: [String: TagColor] = [:]
        for entry in colorValues {
            let parts = entry.split(separator: "\n", maxSplits: 1)
            if parts.count == 2, let color = decodeColor(String(parts[0])) {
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

    package func isPicked(_ id: String) -> Bool { state().isPicked(id) }
    package func color(of id: String) -> TagColor? { state().color(of: id) }
    package func localRating(of id: String) -> Int? { state().rating(of: id) }

    /// Computes the mutation under the lock, then notifies observers after it
    /// is released so reentrant reads from handlers cannot deadlock.
    private func mutate(_ change: () -> Bool) {
        let changed = change()
        if changed { notify() }
    }

    package func setPicked(_ picked: Bool, ids: [String]) {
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

    package func setColor(_ color: TagColor?, ids: [String]) {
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
    package func setLocalRating(_ rating: Int?, ids: [String]) {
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
package struct LibraryFilter: Equatable {
    package var picksOnly: Bool
    package var minRating: Int?
    package var color: TagColor?

    package init(picksOnly: Bool = false, minRating: Int? = nil, color: TagColor? = nil) {
        self.picksOnly = picksOnly
        self.minRating = minRating
        self.color = color
    }

    package var isActive: Bool { picksOnly || minRating != nil || color != nil }

    package func matches(id: String, state: LibraryPicksState, nativeRating: Int?) -> Bool {
        if picksOnly, !state.isPicked(id) { return false }
        if let minRating {
            let local = state.rating(of: id)
            guard let effective = LibraryRatingResolver.effective(local: local, native: nativeRating),
                  effective >= minRating else { return false }
        }
        if let color, state.color(of: id) != color { return false }
        return true
    }
}
