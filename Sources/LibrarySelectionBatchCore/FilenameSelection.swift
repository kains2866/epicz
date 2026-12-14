import Foundation

/// Index only the requested keys. Multiple names may refer to one displayed RAW/JPEG pair.
package struct FilenameSelection: Sendable {
    package private(set) var indices: [Int] = []
    package private(set) var ambiguous: [String] = []
    package private(set) var missing: [String] = []
    package private(set) var duplicates: [String] = []

    private enum Key: Hashable {
        case full(String), stem(String), raw(String), jpeg(String), number(String)
    }

    package init(_ text: String, raw: Set<String>, jpeg: Set<String>,
                 enumerate: (_ add: (Int, String) -> Void) -> Void) {
        let entries = text.components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",;，；、،؛")))
            .compactMap { token -> (String, [Key])? in
                let path = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let part = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return nil }
                let name = part.lowercased()
                let ext = (name as NSString).pathExtension
                let stem = (name as NSString).deletingPathExtension
                var keys: [Key] = [.full(name)]
                if jpeg.contains(ext) { keys.append(.raw(stem)) }
                else if raw.contains(ext) { keys.append(.jpeg(stem)) }
                else {
                    keys.append(.stem(name))
                    if name.allSatisfy(\.isNumber) { keys.append(.number(name)) }
                }
                return (String(part), keys)
            }
        guard !entries.isEmpty else { return }
        var matches = Dictionary(uniqueKeysWithValues: Set(entries.flatMap(\.1)).map { ($0, Set<Int>()) })
        enumerate { index, filename in
            let name = filename.lowercased()
            matches[.full(name)]?.insert(index)
            let stem = (name as NSString).deletingPathExtension
            matches[.stem(stem)]?.insert(index)
            let ext = (name as NSString).pathExtension
            if raw.contains(ext) { matches[.raw(stem)]?.insert(index) }
            if jpeg.contains(ext) { matches[.jpeg(stem)]?.insert(index) }
            let digits = stem.reversed().prefix(while: \.isNumber)
            if !digits.isEmpty { matches[.number(String(digits.reversed()))]?.insert(index) }
        }
        var selected = Set<Int>()
        for (name, keys) in entries {
            guard let hits = keys.lazy.compactMap({ matches[$0] }).first(where: { !$0.isEmpty }) else {
                missing.append(name)
                continue
            }
            guard hits.count == 1, let index = hits.first else { ambiguous.append(name); continue }
            if !selected.insert(index).inserted { duplicates.append(name) }
        }
        indices = selected.sorted()
    }
}
