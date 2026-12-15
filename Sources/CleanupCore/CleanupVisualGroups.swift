/// Deterministic edge cover. Each output is a clique, so changing the keeper
/// never introduces a comparison that the verifier did not actually make.
public enum CleanupVisualGroups {
    public static func groups(_ edges: [(String, String)]) -> [[String]] {
        var neighbors = [String: Set<String>]()
        for (a,b) in edges where a != b {
            neighbors[a, default: []].insert(b)
            neighbors[b, default: []].insert(a)
        }
        var pending = neighbors
        var result = [[String]]()
        for anchor in neighbors.keys.sorted() {
            let candidates = neighbors[anchor, default: []].sorted()
            for next in candidates where pending[anchor]?.contains(next) == true {
                var group = [anchor, next]
                for candidate in candidates where candidate > next {
                    if group.allSatisfy({ neighbors[$0]?.contains(candidate) == true }) { group.append(candidate) }
                }
                for member in group { pending[member]?.subtract(group) }
                result.append(group)
            }
        }
        return result
    }
}
