import AppKit

/// Position-based filmstrip selection rules shared by the folder and Photos viewers.
///
/// Callers own the storage: the folder viewer keeps `Set<Int>` positions, the Photos viewer keeps a
/// position-to-identity map so a snapshot refresh can remap the group. Both feed this value type and
/// apply the returned change. Navigation, scrolling and the compare/cleanup restrictions stay with
/// each viewer.
struct FilmstripSelectionRules {
    /// The result of a click. `display` is the position to show; `anchor` is the next range start.
    struct Change: Equatable {
        var selection: Set<Int>
        var display: Int
        var anchor: Int?
    }

    /// Finder-style click. Shift extends from the anchor, Command/Control toggles one item, and a
    /// plain click selects only the clicked item. Toggling off the displayed item keeps it when it is
    /// still selected, otherwise it shows the nearest survivor.
    static func click(_ position: Int, modifiers: NSEvent.ModifierFlags, selected: Set<Int>, anchor: Int?,
                      displayed: Int) -> Change {
        let toggle = modifiers.intersection([.command, .control]).isEmpty == false
        var selection = selected
        var nextAnchor = anchor
        if modifiers.contains(.shift) {
            let start = anchor ?? displayed
            nextAnchor = start
            let range = Set(min(start, position)...max(start, position))
            selection = toggle ? selection.union(range) : range
        } else if toggle {
            nextAnchor = position
            if selection.contains(position) {
                if selection.count > 1 { selection.remove(position) }
            } else {
                selection.insert(position)
            }
        } else {
            selection = [position]
            nextAnchor = nil
        }
        if selection.contains(position) { return Change(selection: selection, display: position, anchor: nextAnchor) }
        if selection.contains(displayed) { return Change(selection: selection, display: displayed, anchor: nextAnchor) }
        let nearest = selection.min { (abs($0 - position), $0) < (abs($1 - position), $1) } ?? position
        return Change(selection: selection, display: nearest, anchor: nextAnchor)
    }

    /// Paging inside a multi-selection. Returns nil at the boundary so the caller bounces or wraps.
    static func next(in selection: Set<Int>, displayed: Int, delta: Int, wrap: Bool) -> Int? {
        guard delta != 0 else { return nil }
        let forward = delta > 0
        var target = forward ? selection.filter { $0 > displayed }.min() : selection.filter { $0 < displayed }.max()
        if target == nil, wrap { target = forward ? selection.min() : selection.max() }
        return target == displayed ? nil : target
    }
}
