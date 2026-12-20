import CleanupCore
import Foundation
import Vision
#if DEBUG
import os
#endif

struct CleanupFeatures: Codable, Sendable {
    var metrics: CleanupMetrics
    var signature: CleanupVisualSignature?
    var exposure: Double? = nil
    struct Comparison: Codable, Sendable {
        let version: String
        let evidence: CleanupVisualEvidence?
    }
    var comparisons = [String: Comparison]()

    func entry(id: String, version: String, adding comparisons: [String: Comparison]) async -> CleanupIndex.Entry? {
        var updated = self
        updated.comparisons.merge(comparisons) { _, new in new }
        guard let data = try? PropertyListEncoder().encode(updated) else { return nil }
        return .init(id: id, version: version, data: data)
    }

    // Both analyses consume the same upright rendition on the generic executor.
    nonisolated static func analyze(_ image: CGImage) async -> CleanupFeatures {
        autoreleasepool {
            CleanupFeatures(metrics: CleanupScanner.analyze(image), signature: CleanupVisualSignature(image: image),
                            exposure: unclippedFraction(image))
        }
    }

    // A weak tie-breaker after eye state and sharpness, not a target brightness.
    private static func unclippedFraction(_ image: CGImage) -> Double? {
        let side = 64
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let values = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side)
        let clipped = withExtendedLifetime(context) { values.reduce(0) { $0 + ($1 < 4 || $1 > 251 ? 1 : 0) } }
        return 1 - Double(clipped) / Double(values.count)
    }
}

struct CleanupMatch: Codable, Sendable {
    let a: String
    let b: String
    let evidence: CleanupVisualEvidence?
    let keeper: String
    // Older saved library snapshots only contain the winning ID.
    var reason: CleanupBurst.Reason? = nil
}

actor CleanupVisualEngine {
#if DEBUG
    nonisolated let diagnostics = OSAllocatedUnfairLock(initialState: (features: 0, archiveBytes: Int64(0)))
    private func recordDiagnostics() {
        let values = (versions.count, prints.bytes)
        diagnostics.withLock { $0 = values }
    }
#endif
    private lazy var search = CleanupVisualSearch()
    private let bursts = CleanupBurst()
    private var frames: [String: CleanupBurst.Frame] = [:]
    private var missingExposure = Set<String>()
    private var portraits: [String: CleanupMetrics] = [:]
    private let prints = CleanupPrintArchive()
    private var representatives: [String: String] = [:]
    private var digests: [String: String] = [:]
    private var versions = [String: String]()

    struct Result {
        var matches = [CleanupMatch]()
        var retry = false
        // Only newly verified pairs (including negative results) dirty an entry.
        var comparisons = [String: CleanupFeatures.Comparison]()
    }

    func insert(id: String, version: String, features: CleanupFeatures, date: Date?, pixels: CGSize, digest: String?, favorite: Bool, rating: Int,
                image: @escaping @MainActor (String, Int) async -> CGImage?) async -> Result {
        var result = Result()
        guard !Task.isCancelled else { return result }
        if let digest { markVerified(id: id, digest: digest) }
        guard isRepresentative(id), frames[id] == nil else { return result }
        // Recheck legacy color/compression evidence without invalidating the
        // considerably more expensive per-photo Vision metrics.
        versions[id] = "evidence-2:" + version

        // Publish to both indexes before the first suspension. Concurrent inserts
        // can see this frame, but only the later insert can emit their pair.
        let hits = (features.signature.map { search.insert($0, id: id) } ?? []).filter(isRepresentative)
        register(id: id, features: features, pixels: pixels, favorite: favorite, rating: rating)
        let nearby = bursts.insert(id: id, capturedAt: date, visualCandidates: hits,
                                   nearbyLimit: 32,
                                   isDuplicate: { !self.isRepresentative($0) }, isSimilar: { _ in true })
        prints.append(features.metrics, id: id)
#if DEBUG
        recordDiagnostics()
#endif
        result = await compare(id: id, features: features, hits: hits, nearby: nearby, image: image)
        guard !Task.isCancelled, isRepresentative(id) else { return Result() }
        result.matches.removeAll { !isRepresentative($0.a) }
        return result
    }

    /// Incremental lookups already have an ordered candidate list. Restore
    /// only the prints needed by those queries, without redoing discovery.
    func restore(_ photo: CleanupPhoto, version: String, features: CleanupFeatures) {
        guard frames[photo.id] == nil else { return }
        versions[photo.id] = "evidence-2:" + version
        register(id: photo.id, features: features, pixels: photo.pixels,
                 favorite: photo.asset?.isFavorite ?? false, rating: photo.asset?.nativeRating ?? 0)
        prints.append(features.metrics, id: photo.id)
#if DEBUG
        recordDiagnostics()
#endif
    }

    func compare(id: String, features: CleanupFeatures, hits: [String], nearby: [String],
                 image: @escaping @MainActor (String, Int) async -> CGImage?) async -> Result {
        var result = Result()
        let metrics = features.metrics
        // Identical timestamps are common after imports. Bound Vision work even
        // then, while keeping global hash hits eligible regardless of date.
        let candidates = Set(hits).union(nearby.suffix(32))
        let distances = prints.distances(from: metrics, to: candidates)

        let visual = shortlist(hits, distances: distances)
        let threshold: Float = metrics.printRevision == 1 ? 12 : 0.42
        let burst = nearby.filter { distances[$0, default: .infinity] <= threshold }
            .sorted { distances[$0, default: .infinity] < distances[$1, default: .infinity] }.prefix(4)
        let pairs = visual + burst.filter { !visual.contains($0) }
        guard !pairs.isEmpty, !Task.isCancelled else { return result }
        var current: CGImage?
        for other in pairs {
            guard !Task.isCancelled else { return Result() }
            var evidence: CleanupVisualEvidence?
            if let previous = features.comparisons[other], previous.version == versions[other] {
                evidence = previous.evidence
            } else {
                if current == nil { current = await image(id, 512) }
                if let current, let previous = await image(other, 512), let version = versions[other] {
                    guard !Task.isCancelled else { return Result() }
                    evidence = autoreleasepool { CleanupVisualVerification.verify(previous, current) }
                    result.comparisons[other] = CleanupFeatures.Comparison(version: version, evidence: evidence)
                } else { result.retry = true }
            }
            guard evidence != nil || burst.contains(other) else { continue }
            let choice = await keeperForPair(other, id, burst: evidence == nil)
            // A legacy feature entry can have a fallback zero without a measurement.
            let unknown = choice?.reason == .exposure && (missingExposure.contains(id) || missingExposure.contains(other))
            result.matches.append(CleanupMatch(a: other, b: id, evidence: evidence,
                                               keeper: choice?.id ?? other, reason: unknown ? nil : choice?.reason))
        }
        return result
    }

    func markVerified(id: String, digest: String) {
        guard !digest.isEmpty else { return }
        digests[id] = digest
        // A verified but unreadable photo must not suppress the first usable copy.
        if frames[id] != nil, representatives[digest] == nil { representatives[digest] = id }
    }

    private func isRepresentative(_ id: String) -> Bool {
        guard let digest = digests[id] else { return true }
        return representatives[digest] == nil || representatives[digest] == id
    }

    private func register(id: String, features: CleanupFeatures, pixels: CGSize, favorite: Bool, rating: Int) {
        let metrics = features.metrics
        let area = pixels.width * pixels.height
        let count = area > 0 && area < CGFloat(Int.max) ? Int(area) : 0
        let sharpness = metrics.faceSharpness.map { $0 * 4 } ?? metrics.sharpness
        if features.exposure?.isFinite != true { missingExposure.insert(id) }
        frames[id] = CleanupBurst.Frame(id: id, closedEyes: !metrics.closedFaces.isEmpty,
                                        sharpness: Double(sharpness), exposure: features.exposure ?? 0, effectivePixels: count,
                                        favorite: favorite, rating: rating)
        if let digest = digests[id] { representatives[digest] = id }
        if metrics.faceCount > 0 {
            var portrait = metrics
            portrait.featurePrint = nil
            portraits[id] = portrait
        }
    }

    private func keeperForPair(_ a: String, _ b: String, burst: Bool) async -> CleanupBurst.Recommendation? {
        guard let first = frames[a], let second = frames[b] else { return nil }
        var eyes = [String: Bool]()
        if burst, let left = portraits[a], let right = portraits[b] {
            eyes = await MainActor.run {
                guard let judge = CleanupResult.burstClosedEyes else { return [:] }
                // The hook uses URLs as keys. Asset identifiers need not be paths.
                let x = URL(fileURLWithPath: "/first"), y = URL(fileURLWithPath: "/second")
                let closed = judge([[(x, left), (y, right)]])
                return [a: !(closed[x] ?? left.closedFaces).isEmpty, b: !(closed[y] ?? right.closedFaces).isEmpty]
            }
        }
        return CleanupBurst.recommend([first, second]) { _ in eyes }.first
    }

    // Keep the strongest hash hits even when Vision ranks a rotated or cropped
    // image poorly. Break equal distances by the original retrieval order.
    private func shortlist(_ hits: [String], distances: [String: Float]) -> [String] {
        let ranked = hits.dropFirst(2).sorted { distances[$0, default: .infinity] < distances[$1, default: .infinity] }
        return Array(hits.prefix(2)) + ranked.prefix(4)
    }
}

/// Owned exclusively by one scan actor. tmpfile unlinks the archive immediately,
/// so even an interrupted scan leaves no named feature prints behind.
private final class CleanupPrintArchive {
#if DEBUG
    private(set) var bytes: Int64 = 0
#endif
    private let file = tmpfile()
    private var entries: [String: (offset: off_t, length: Int, revision: Int)] = [:]

    deinit {
        if let file { fclose(file) }
    }

    func append(_ metrics: CleanupMetrics, id: String) {
        guard let file, let data = metrics.featurePrint, !data.isEmpty,
              fseeko(file, 0, SEEK_END) == 0 else { return }
        let offset = ftello(file)
        guard offset >= 0, data.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, file) }) == data.count else { return }
        entries[id] = (offset, data.count, metrics.printRevision)
#if DEBUG
        bytes = offset + Int64(data.count)
#endif
    }

    func distances(from metrics: CleanupMetrics, to candidates: Set<String>) -> [String: Float] {
        guard !candidates.isEmpty, let file, let data = metrics.featurePrint,
              let current = Self.decode(data) else { return [:] }
        var result = [String: Float]()
        for id in candidates {
            if Task.isCancelled { break }
            guard let entry = entries[id], entry.revision == metrics.printRevision,
                  fseeko(file, entry.offset, SEEK_SET) == 0 else { continue }
            autoreleasepool {
                var bytes = Data(count: entry.length)
                var distance = Float.infinity
                guard bytes.withUnsafeMutableBytes({ fread($0.baseAddress, 1, $0.count, file) }) == entry.length,
                      let other = Self.decode(bytes), (try? current.computeDistance(&distance, to: other)) != nil,
                      distance.isFinite else { return }
                result[id] = distance
            }
        }
        return result
    }

    private static func decode(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }
}
