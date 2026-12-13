import AppKit

enum FilmstripSelectionRules {
    /// The folder stores index paths, Photos stores asset IDs. Resolve only newly selected positions.
    static func click<Value>(_ position: Int, modifiers: NSEvent.ModifierFlags, selected: inout [Int: Value],
                             anchor: Int?, displayed: Int, value: (Int) -> Value) -> (display: Int, anchor: Int?) {
        let toggle = !modifiers.intersection([.command, .control]).isEmpty
        if modifiers.contains(.shift) {
            let start = anchor ?? displayed
            let range = min(start, position)...max(start, position)
            if toggle {
                for i in range where selected[i] == nil { selected[i] = value(i) }
            } else {
                var replacement = [Int: Value](minimumCapacity: range.count)
                for i in range { replacement[i] = selected[i] ?? value(i) }
                selected = replacement
            }
            return (position, start)
        }
        if !toggle {
            selected = [position: selected[position] ?? value(position)]
            return (position, nil)
        }
        if selected[position] == nil { selected[position] = value(position) }
        else if selected.count > 1 { selected.removeValue(forKey: position) }
        if selected[position] != nil { return (position, position) }
        if selected[displayed] != nil { return (displayed, position) }
        return (nearest(to: position, in: selected.keys) ?? position, position)
    }

    static func nearest(to position: Int, in selection: some Sequence<Int>) -> Int? {
        selection.min { (abs($0 - position), $0) < (abs($1 - position), $1) }
    }

    /// Paging inside a multi-selection. Returns nil at the boundary so the caller bounces or wraps.
    static func next(in selection: some Collection<Int>, displayed: Int, delta: Int, wrap: Bool) -> Int? {
        guard delta != 0 else { return nil }
        let forward = delta > 0
        var target = forward ? selection.lazy.filter { $0 > displayed }.min() : selection.lazy.filter { $0 < displayed }.max()
        if target == nil, wrap { target = forward ? selection.min() : selection.max() }
        return target == displayed ? nil : target
    }
}
