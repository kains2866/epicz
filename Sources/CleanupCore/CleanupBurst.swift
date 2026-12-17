import Foundation

/// Serial scan state. Supply one representative per resource and nil for an
/// unreliable capture date. The two predicates receive the earlier ID.
public final class CleanupBurst {
    private let window: TimeInterval
    private var buckets = [Double: [String]]()
    private var dates = [String: Date]()
    private var undated = Set<String>()

    public init(window: TimeInterval = 30) {
        self.window = window.isFinite && window > 0 ? window : 30
    }

    public func insert(id: String, capturedAt: Date?, visualCandidates: [String] = [],
                       query: Bool = true,
                       isDuplicate: (String) -> Bool = { _ in false },
                       isSimilar: (String) -> Bool) -> [String] {
        guard dates[id] == nil, !undated.contains(id) else { return [] }
        var candidates = [String]()
        if let date = capturedAt, date.timeIntervalSince1970.isFinite {
            let key = floor(date.timeIntervalSince1970/window)
            for bucket in [key-1, key, key+1] where query {
                for prior in buckets[bucket] ?? [] {
                    if let time = dates[prior], abs(date.timeIntervalSince(time)) <= window {
                        candidates.append(prior)
                    }
                }
            }
            candidates.append(contentsOf: visualCandidates.filter { undated.contains($0) })
            dates[id] = date
            buckets[key, default: []].append(id)
        } else {
            candidates = visualCandidates.filter { dates[$0] != nil || undated.contains($0) }
            undated.insert(id)
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted && !isDuplicate($0) && isSimilar($0) }
    }

    public struct Frame: Sendable {
        public let id: String
        public let closedEyes: Bool
        public let sharpness: Double
        public let exposure: Double
        public let effectivePixels: Int
        public let favorite: Bool
        public let rating: Int
        public let locked: Bool
        public let kept: Bool

        /// Both sharpness (face-weighted if available) and exposure quality
        /// increase with quality. Exposure is not signed exposure compensation.
        public init(id: String, closedEyes: Bool = false, sharpness: Double = 0,
                    exposure: Double = 0, effectivePixels: Int = 0, favorite: Bool = false,
                    rating: Int = 0, locked: Bool = false, kept: Bool = false) {
            self.id = id
            self.closedEyes = closedEyes
            self.sharpness = sharpness.isFinite ? sharpness : 0
            self.exposure = exposure.isFinite ? exposure : 0
            self.effectivePixels = effectivePixels
            self.favorite = favorite
            self.rating = rating
            self.locked = locked
            self.kept = kept
        }
    }

    public enum Reason: String, Codable, Sendable {
        case locked, kept, eyesOpen, favorite, rating, sharpness, exposure, resolution, tie
    }

    public struct Recommendation: Sendable {
        public let id: String
        public let reason: Reason
    }

    /// Adapt the app's burstClosedEyes hook to group IDs. Missing results use
    /// the per-frame measurement. Explicit keep choices always survive together.
    public static func recommend(_ frames: [Frame], burstClosedEyes: (([String]) -> [String: Bool])? = nil) -> [Recommendation] {
        let selected = frames.filter { $0.locked || $0.kept }
        if !selected.isEmpty {
            return selected.map { Recommendation(id: $0.id, reason: $0.locked ? .locked : .kept) }
        }
        guard !frames.isEmpty else { return [] }
        let eyes = burstClosedEyes?(frames.map(\.id)) ?? [:]
        func compare(_ a: Frame, _ b: Frame) -> (wins: Bool, reason: Reason) {
            let closedA = eyes[a.id] ?? a.closedEyes, closedB = eyes[b.id] ?? b.closedEyes
            if closedA != closedB { return (!closedA,.eyesOpen) }
            if a.favorite != b.favorite { return (a.favorite,.favorite) }
            if a.rating != b.rating { return (a.rating > b.rating,.rating) }
            if a.sharpness != b.sharpness { return (a.sharpness > b.sharpness,.sharpness) }
            if a.exposure != b.exposure { return (a.exposure > b.exposure,.exposure) }
            if a.effectivePixels != b.effectivePixels { return (a.effectivePixels > b.effectivePixels,.resolution) }
            return (a.id < b.id,.tie)
        }
        let ranked = frames.sorted { compare($0,$1).wins }
        let reason = ranked.count > 1 ? compare(ranked[0],ranked[1]).reason : .tie
        return [Recommendation(id: ranked[0].id, reason: reason)]
    }
}
