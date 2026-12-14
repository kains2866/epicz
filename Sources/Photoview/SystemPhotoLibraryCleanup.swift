import Foundation
import Vision

struct LibraryQualitySample: Sendable {
    let metrics: CleanupMetrics
    let filename: String?

    init(metrics: CleanupMetrics, filename: String? = nil) {
        self.metrics = metrics
        self.filename = filename
    }

    static func analyze(_ image: CGImage, filename: String?) async -> Self? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool { Self(metrics: CleanupScanner.analyze(image), filename: filename) }
    }
}

typealias LibraryQualitySampler = @Sendable (LibraryImageItem) async -> LibraryQualitySample?
typealias LibraryIdentityResolver = @Sendable (LibraryImageItem) async -> LibraryResourceIdentity?
/// Distance between two archived feature prints, or nil when either cannot be decoded.
typealias LibraryPrintDistance = @Sendable (Data, Data) -> Float?

/// Read-only review of an explicit asset subset. Reports exact duplicate
/// groups (resource-group identity), bursts, similar neighbor pairs, closed-eye and
/// blurry candidates with the folder cleanup thresholds. Only the first
/// `windowLimit` assets are inspected so memory and pair comparisons stay
/// bounded; progress streams per asset and a cancelled or superseded scan
/// never reports. Nothing here writes, rates, moves or downloads anything.
@MainActor
final class LibraryCleanupScan {
    nonisolated static let windowLimit = 2000
    /// Scope-order fallback for comparisons without a capture date.
    nonisolated static let neighborWindow = 8

    struct Progress: Equatable {
        var checked = 0
        var indexed = 0
        var verified = 0
        var total = 0
    }

    struct Results {
        var groups: [CleanupCategory: [[LibraryImageItem]]] = [:]
        var burstKeepers: [Int: String] = [:] // similar group index → asset ID
        var titles: [String: String] = [:]
        var positions: [String: Int] = [:]
        var progress = Progress()
    }

    enum Event {
        case progress(Progress)
        case finished(Results)
    }

    private var active: Task<Void, Never>?

    deinit { active?.cancel() }

    func run(
        items: [LibraryImageItem], limit: Int = LibraryCleanupScan.windowLimit,
        sample: @escaping LibraryQualitySampler, identity: @escaping LibraryIdentityResolver,
        distance: LibraryPrintDistance? = nil,
        onUpdate: @escaping @MainActor (Event) -> Void
    ) {
        cancel()
        let window = Array(items.prefix(max(0, limit)))
        active = Task(priority: .utility) {
            var results = Results()
            results.progress.total = window.count
            var exact: [LibraryResourceIdentity: [LibraryImageItem]] = [:]
            var frames: [Frame] = []
            for (offset, item) in window.enumerated() {
                guard !Task.isCancelled else { return }
                let analysis = await sample(item)
                guard !Task.isCancelled else { return }
                results.progress.checked += 1
                if let analysis {
                    results.progress.indexed += 1
                    results.titles[item.id] = analysis.filename
                    let metrics = analysis.metrics
                    if CleanupResult.isBlurry(metrics) { results.groups[.blurry, default: []].append([item]) }
                    if !metrics.closedFaces.isEmpty { results.groups[.closedEyes, default: []].append([item]) }
                    frames.append(Frame(item: item, offset: offset, print: metrics.featurePrint,
                                        quality: CleanupResult.quality(metrics)))
                }
                // Resource identity comes from locally readable bytes, independent of the rendition.
                let verified = await identity(item)
                guard !Task.isCancelled else { return }
                if let verified {
                    exact[verified, default: []].append(item)
                    results.progress.verified += 1
                }
                onUpdate(.progress(results.progress))
            }
            let order = Dictionary(uniqueKeysWithValues: window.enumerated().map { ($1.id, $0) })
            results.positions = order
            results.groups[.duplicate] = exact.values.filter { $0.count > 1 }.sorted {
                order[$0[0].id, default: 0] < order[$1[0].id, default: 0]
            }

            let exactIDs = Set(exact.values.flatMap { $0.dropFirst().map(\.id) })
            let similar = await Self.similarGroups(frames.filter { !exactIDs.contains($0.item.id) }, distance: distance)
            results.groups[.similar] = similar.groups
            results.burstKeepers = similar.keepers
            guard !Task.isCancelled else { return }
            onUpdate(.finished(results))
        }
    }

    func cancel() {
        active?.cancel()
        active = nil
    }

    private struct Frame {
        let item: LibraryImageItem
        let offset: Int
        let print: Data?
        let quality: Float
    }

    nonisolated private static func similarGroups(
        _ frames: [Frame], distance: LibraryPrintDistance?
    ) async -> (groups: [[LibraryImageItem]], keepers: [Int: String]) {
        let threshold = CleanupResult.similarDistance
        var groups: [[LibraryImageItem]] = []
        var keepers: [Int: String] = [:]
        var observations: [Int: VNFeaturePrintObservation] = [:]
        func observation(_ data: Data, at offset: Int) -> VNFeaturePrintObservation? {
            if let cached = observations[offset] { return cached }
            let decoded = autoreleasepool {
                try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
            }
            observations[offset] = decoded
            return decoded
        }
        func measure(_ a: Frame, _ b: Frame) -> Float? {
            guard let lhs = a.print, let rhs = b.print else { return nil }
            if let distance { return distance(lhs, rhs) }
            guard let current = observation(lhs, at: a.offset), let previous = observation(rhs, at: b.offset) else { return nil }
            var value: Float = .infinity
            guard (try? current.computeDistance(&value, to: previous)) != nil else { return nil }
            return value
        }

        // Photos renditions have no EXIF timestamp. Use the asset date, with scope order for ties.
        var timed: [(date: Date, frame: Frame)] = []
        for frame in frames {
            if let date = frame.item.captureDate { timed.append((date, frame)) }
        }
        timed.sort { $0.date == $1.date ? $0.frame.offset < $1.frame.offset : $0.date < $1.date }
        var burst: [Frame] = []
        func flush() {
            guard burst.count > 1, let best = burst.max(by: { $0.quality < $1.quality }) else { return }
            keepers[groups.count] = best.item.id
            groups.append(burst.map(\.item))
        }
        for (index, entry) in timed.enumerated() {
            guard !Task.isCancelled else { return ([], [:]) }
            if let last = burst.last {
                observations = observations.filter { $0.key == last.offset }
                let gap = entry.date.timeIntervalSince(timed[index - 1].date)
                let matches = gap <= CleanupResult.burstWindow && (measure(entry.frame, last) ?? .infinity) <= threshold
                if !matches {
                    flush()
                    burst.removeAll(keepingCapacity: true)
                }
            }
            burst.append(entry.frame)
        }
        flush()

        // Keep undated matches as nearby pairs, without implying a timed burst.
        guard timed.count < frames.count else { return (groups, keepers) }
        observations.removeAll()
        for (index, entry) in frames.enumerated() {
            guard !Task.isCancelled else { return ([], [:]) }
            var best: (LibraryImageItem, Float)?
            let start = entry.offset - neighborWindow
            observations = observations.filter { $0.key >= start }
            for candidate in frames[..<index].reversed() {
                guard candidate.offset >= start else { break }
                guard entry.item.captureDate == nil || candidate.item.captureDate == nil,
                      let value = measure(entry, candidate), value <= threshold else { continue }
                if best.map({ value < $0.1 }) ?? true { best = (candidate.item, value) }
            }
            if let best { groups.append([best.0, entry.item]) }
        }
        return (groups, keepers)
    }
}
