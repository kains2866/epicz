import AppKit

/// Keys are positions in one album snapshot. Values preserve identity when that snapshot is replaced.
struct LibraryFilmstripSelection {
    private(set) var members: [Int: String] = [:]
    private var anchor: (position: Int, id: String)?
    var orderedIDs: [String] { members.keys.sorted().compactMap { members[$0] } }
    var rangeAnchor: Int? { anchor?.position }

    /// Build a new selection away from the live strip. Publish it only if the projection is still current.
    mutating func includeGalleryItem(_ position: Int, id: String, isAnchor: Bool) {
        members[position] = id
        if isAnchor { anchor = (position, id) }
    }

    /// Applies the shared Finder-style click rules to this snapshot. Positions map back to identities
    /// so a later snapshot refresh can reconcile the group.
    mutating func pick(_ position: Int, modifiers: NSEvent.ModifierFlags, displayed: Int, in assets: LibraryAssets) -> Int {
        let previousID = members[position]
        let change = FilmstripSelectionRules.click(position, modifiers: modifiers, selected: &members,
                                                   anchor: anchor?.position, displayed: displayed) { assets.item(at: $0).id }
        // The Photos viewer keeps the anchor on a plain click so a later Shift-click extends from it.
        let next = change.anchor ?? position
        anchor = (next, members[next] ?? previousID ?? assets.item(at: next).id)
        return change.display
    }

    mutating func selectAll(in assets: LibraryAssets, displayed: Int) {
        anchor = (displayed, assets.item(at: displayed).id)
        for i in 0..<assets.count where members[i] == nil { members[i] = assets.item(at: i).id }
    }

    mutating func adopt(_ positions: Set<IndexPath>, preferred: Int?, displayed: Int, in assets: LibraryAssets) -> Int {
        let indices = positions.map(\.item).filter { (0..<assets.count).contains($0) }
        members = Dictionary(uniqueKeysWithValues: indices.map { ($0, members[$0] ?? assets.item(at: $0).id) })
        if members.isEmpty { return pick(displayed, modifiers: [], displayed: displayed, in: assets) }
        let changed = preferred.flatMap { (0..<assets.count).contains($0) ? $0 : nil } ?? displayed
        anchor = (changed, assets.item(at: changed).id)
        if members[changed] != nil { return changed }
        if members[displayed] != nil { return displayed }
        let next = nearest(to: changed) ?? displayed
        return next
    }

    func nearest(to position: Int) -> Int? {
        FilmstripSelectionRules.nearest(to: position, in: members.keys)
    }

    mutating func reconcile(in assets: LibraryAssets) {
        members = assets.positions(of: Array(members.values))
        if let id = anchor?.id { anchor = assets.index(of: id).map { ($0, id) } }
    }
}
