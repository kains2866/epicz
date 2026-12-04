import AppKit

/// Keys are positions in one album snapshot. Values preserve identity when that snapshot is replaced.
struct LibraryFilmstripSelection {
    private(set) var members: [Int: String] = [:]
    private var anchor: (position: Int, id: String)?
    var orderedIDs: [String] { members.keys.sorted().compactMap { members[$0] } }

    mutating func pick(_ position: Int, modifiers: NSEvent.ModifierFlags, displayed: Int, in assets: LibraryAssets) -> Int {
        let toggle = !modifiers.intersection([.command, .control]).isEmpty
        if modifiers.contains(.shift) {
            let start = anchor?.position ?? displayed
            if anchor == nil { anchor = (start, assets.item(at: start).id) }
            if !toggle { members.removeAll() }
            for i in min(start, position)...max(start, position) where members[i] == nil {
                members[i] = assets.item(at: i).id
            }
        } else if toggle {
            let id = members[position] ?? assets.item(at: position).id
            anchor = (position, id)
            if members[position] == nil { members[position] = id }
            else if members.count > 1 { members.removeValue(forKey: position) }
        } else {
            let id = assets.item(at: position).id
            members = [position: id]
            anchor = (position, id)
        }
        if members[position] != nil { return position }
        if members[displayed] != nil { return displayed }
        return nearest(to: position) ?? position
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
        members.keys.min { (abs($0 - position), $0) < (abs($1 - position), $1) }
    }

    mutating func reconcile(in assets: LibraryAssets) {
        members = assets.positions(of: Array(members.values))
        if let id = anchor?.id { anchor = assets.index(of: id).map { ($0, id) } }
    }
}
