import AppKit

enum GalleryID: Hashable {
    case file(URL)
    case asset(String)
}

private func galleryFileMatches(_ old: ImageItem, _ new: ImageItem) -> Bool {
    guard old.url == new.url, let oldStamp = old.thumbnailStamp, let newStamp = new.thumbnailStamp else { return false }
    if oldStamp == newStamp { return true }
    return oldStamp.modified == newStamp.modified && oldStamp.size == newStamp.size &&
        oldStamp.fileID == newStamp.fileID && FolderWatcher.isOwnWrite(new.url, newStamp)
}

// Capture the ordered projection, including search and RAW grouping, for one revision.
enum GallerySnapshot {
    case folder([ImageItem], OperationQueue)
    case photos(LibraryAssets, SystemLibraryProviding, LibraryPicksState)

    var count: Int {
        switch self {
        case .folder(let files, _): return files.count
        case .photos(let assets, _, _): return assets.count
        }
    }

    func id(_ index: Int) -> GalleryID? {
        guard (0..<count).contains(index) else { return nil }
        switch self {
        case .folder(let files, _): return .file(files[index].url)
        case .photos(let assets, _, _): return .asset(assets.item(at: index).id)
        }
    }

    func marked(_ index: Int) -> Bool {
        guard (0..<count).contains(index) else { return false }
        switch self {
        case .folder(let files, _): return files[index].marked
        case .photos(let assets, _, let picks): return picks.isPicked(assets.item(at: index).id)
        }
    }

    func positions(_ ids: Set<GalleryID>) -> [GalleryID: Int] {
        var result = [GalleryID: Int]()
        switch self {
        case .folder(let files, _):
            for (i, file) in files.enumerated() where ids.contains(.file(file.url)) { result[.file(file.url)] = i }
        case .photos(let assets, _, _):
            let keys: [String] = ids.compactMap { if case .asset(let id) = $0 { return id }; return nil }
            for (i, key) in assets.positions(of: keys) where (0..<assets.count).contains(i) { result[.asset(key)] = i }
        }
        return result
    }

    func matches(_ index: Int, in other: GallerySnapshot, at target: Int) -> Bool {
        guard (0..<count).contains(index), (0..<other.count).contains(target) else { return false }
        switch (self, other) {
        case let (.folder(a, _), .folder(b, _)):
            return galleryFileMatches(a[index], b[target])
        case let (.photos(a, _, _), .photos(b, _, _)): return a.item(at: index) == b.item(at: target)
        default: return false
        }
    }
}

struct GallerySelection {
    private(set) var focus: Int
    private(set) var selected: IndexSet
    private(set) var anchor: Int?

    init(current: Int, selected: IndexSet, anchor: Int? = nil) {
        self.focus = current
        self.selected = selected.isEmpty ? IndexSet(integer: current) : selected
        self.anchor = anchor
    }

    mutating func selectAll(count: Int) {
        selected = IndexSet(integersIn: 0..<count)
        anchor = focus
    }

    mutating func pick(_ index: Int, modifiers: NSEvent.ModifierFlags) {
        let toggle = !modifiers.intersection([.command, .control]).isEmpty
        if modifiers.contains(.shift) {
            let start = anchor ?? focus
            anchor = start
            if !toggle { selected.removeAll() }
            selected.insert(integersIn: min(start, index)...max(start, index))
            focus = index
        } else if toggle {
            anchor = index
            if selected.contains(index), selected.count > 1 {
                selected.remove(index)
                if !selected.contains(focus) {
                    let neighbors = [selected.integerLessThan(index), selected.integerGreaterThan(index)].compactMap { $0 }
                    focus = FilmstripSelectionRules.nearest(to: index, in: neighbors) ?? focus
                }
            } else { selected.insert(index); focus = index }
        } else {
            focus = index
            selected = IndexSet(integer: index)
            anchor = nil
        }
    }

    mutating func move(to index: Int, extending: Bool) {
        pick(index, modifiers: extending ? .shift : [])
    }

    func committed(to index: Int) -> IndexSet {
        selected.contains(index) ? selected : IndexSet(integer: index)
    }

    // A path locates a candidate. Only a known, unchanged version can inherit a selection.
    func reconcileFolder(from old: [ImageItem], to new: [ImageItem]) -> Self? {
        guard !new.isEmpty else { return nil }
        var tracked = selected
        tracked.insert(focus)
        if let anchor { tracked.insert(anchor) }
        var displaced = [URL: Int]()
        var surviving = selected
        var nextFocus: Int?, nextAnchor: Int?
        func accept(_ i: Int, at j: Int) {
            guard galleryFileMatches(old[i], new[j]) else {
                if i == j { surviving.remove(i) }
                return
            }
            if i == focus { nextFocus = j }
            if i == anchor { nextAnchor = j }
            if i != j && selected.contains(i) { surviving.insert(j) }
        }
        for i in tracked {
            if Task.isCancelled { return nil }
            guard old.indices.contains(i) else { surviving.remove(i); continue }
            if new.indices.contains(i), old[i].url == new[i].url { accept(i, at: i) }
            else { surviving.remove(i); displaced[old[i].url] = i }
        }
        if !displaced.isEmpty {
            for (j, item) in new.enumerated() {
                if Task.isCancelled { return nil }
                if let i = displaced.removeValue(forKey: item.url) { accept(i, at: j) }
                if displaced.isEmpty { break }
            }
        }
        let fallback = min(focus, new.count - 1)
        let neighbors = [surviving.integerLessThanOrEqualTo(fallback), surviving.integerGreaterThanOrEqualTo(fallback)].compactMap { $0 }
        let next = nextFocus ?? FilmstripSelectionRules.nearest(to: fallback, in: neighbors) ?? fallback
        return Self(current: next, selected: surviving, anchor: surviving.isEmpty ? nil : nextAnchor)
    }

    func reconcileSmallLibrary(from old: GallerySnapshot, to new: GallerySnapshot) -> Self? {
        guard new.count > 0 else { return nil }
        let positions = verifiedPositions(Array(selected) + [focus] + [anchor].compactMap { $0 }, from: old, to: new)
        let surviving = IndexSet(selected.compactMap { positions[$0] })
        let next = positions[focus] ?? FilmstripSelectionRules.nearest(to: focus, in: surviving)
            ?? min(focus, new.count - 1)
        return Self(current: next, selected: surviving, anchor: surviving.isEmpty ? nil : anchor.flatMap { positions[$0] })
    }

    private func verifiedPositions(_ indices: [Int], from old: GallerySnapshot, to new: GallerySnapshot) -> [Int: Int] {
        let positions = new.positions(Set(indices.compactMap(old.id)))
        var verified = [Int: Int]()
        for index in indices {
            guard let id = old.id(index), let next = positions[id], old.matches(index, in: new, at: next) else { continue }
            verified[index] = next
        }
        return verified
    }

    @MainActor
    func reconcileLibrary(from old: GallerySnapshot, to new: GallerySnapshot, batchSize: Int) async -> Self? {
        guard new.count > 0 else { return nil }
        let anchors = verifiedPositions([focus, anchor].compactMap { $0 }, from: old, to: new)
        var surviving = IndexSet()
        var pending = [Int]()
        for index in selected {
            if Task.isCancelled { return nil }
            pending.append(index)
            if pending.count >= batchSize {
                surviving.formUnion(IndexSet(verifiedPositions(pending, from: old, to: new).values))
                pending.removeAll(keepingCapacity: true)
                await Task.yield()
            }
        }
        surviving.formUnion(IndexSet(verifiedPositions(pending, from: old, to: new).values))
        let fallback = min(focus, new.count - 1)
        let neighbors = [surviving.integerLessThanOrEqualTo(fallback), surviving.integerGreaterThanOrEqualTo(fallback)].compactMap { $0 }
        let next = anchors[focus] ?? FilmstripSelectionRules.nearest(to: fallback, in: neighbors) ?? fallback
        return Self(current: next, selected: surviving, anchor: surviving.isEmpty ? nil : anchor.flatMap { anchors[$0] })
    }
}
