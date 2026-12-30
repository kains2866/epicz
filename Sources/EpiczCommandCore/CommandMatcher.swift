import Foundation

public struct CommandDescriptor: Equatable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var shortcut: String
    public var keywords: [String]

    public init(id: String, title: String, subtitle: String = "", shortcut: String = "", keywords: [String] = []) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.shortcut = shortcut
        self.keywords = keywords
    }
}

public enum CommandMatcher {
    public static func recordRecent(_ id: String, in existing: [String], limit: Int = 8) -> [String] {
        guard !id.isEmpty, limit > 0 else { return [] }
        var updated = existing.filter { $0 != id }
        updated.insert(id, at: 0)
        if updated.count > limit {
            updated.removeLast(updated.count - limit)
        }
        return updated
    }

    public static func rank(_ items: [CommandDescriptor], query: String, recentIDs: [String] = []) -> [CommandDescriptor] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recentRank: [String: Int] = Dictionary(
            recentIDs.enumerated().map { ($0.element, recentIDs.count - $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        if trimmed.isEmpty {
            return items.enumerated().sorted { lhs, rhs in
                let lRecent = recentRank[lhs.element.id] ?? 0
                let rRecent = recentRank[rhs.element.id] ?? 0
                if lRecent != rRecent { return lRecent > rRecent }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }

        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return items }

        var scored: [(index: Int, score: Int, item: CommandDescriptor)] = []
        scored.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            let titleLower = item.title.lowercased()
            let subtitleLower = item.subtitle.lowercased()
            let keywordsLower = item.keywords.map { $0.lowercased() }

            var totalScore = 0
            var matchedAll = true

            for token in tokens {
                var bestTokenScore = 0
                if let s = scoreField(titleLower, query: token, weight: 4) {
                    bestTokenScore = max(bestTokenScore, s)
                }
                if let s = scoreField(subtitleLower, query: token, weight: 2) {
                    bestTokenScore = max(bestTokenScore, s)
                }
                for kw in keywordsLower {
                    if let s = scoreField(kw, query: token, weight: 2) {
                        bestTokenScore = max(bestTokenScore, s)
                    }
                }
                if bestTokenScore == 0 {
                    matchedAll = false
                    break
                }
                totalScore += bestTokenScore
            }

            guard matchedAll else { continue }
            if let boost = recentRank[item.id] {
                totalScore += boost * 6
            }
            scored.append((idx, totalScore, item))
        }

        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }.map(\.item)
    }

    private static func scoreField(_ field: String, query: String, weight: Int) -> Int? {
        guard !field.isEmpty, !query.isEmpty else { return nil }
        if field == query { return 120 * weight }
        if field.hasPrefix(query) { return 95 * weight }

        if let range = field.range(of: query) {
            let isBoundary: Bool
            if range.lowerBound == field.startIndex {
                isBoundary = true
            } else {
                let prev = field[field.index(before: range.lowerBound)]
                isBoundary = prev == " " || prev == "/" || prev == "-" || prev == "_" || prev == "›" || prev == "·"
            }
            return (isBoundary ? 80 : 60) * weight
        }

        // Ordered subsequence match (e.g., "xmp" in "Export to XMP", or "fp" in "Focus Peaking")
        var qIdx = query.startIndex
        var consecutive = 0
        var maxConsecutive = 0
        var lastMatched: String.Index?

        var fIdx = field.startIndex
        while fIdx < field.endIndex && qIdx < query.endIndex {
            if field[fIdx] == query[qIdx] {
                if let prev = lastMatched, field.index(after: prev) == fIdx {
                    consecutive += 1
                } else {
                    consecutive = 1
                }
                maxConsecutive = max(maxConsecutive, consecutive)
                lastMatched = fIdx
                qIdx = query.index(after: qIdx)
            }
            fIdx = field.index(after: fIdx)
        }

        guard qIdx == query.endIndex else { return nil }
        let lengthBonus = min(20, maxConsecutive * 5)
        return (25 + lengthBonus) * weight
    }
}
