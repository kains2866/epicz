import CryptoKit
import Foundation
import Vision

enum LibraryPixelDigest {
    /// Stable digest of a decoded rendition's pixels. Identical originals
    /// decode to identical renditions, so this is a cheap prefilter: only
    /// assets that share a digest have their resource groups read and hashed.
    static func of(_ image: CGImage) -> String? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var digest = SHA256()
        var dimensions = [UInt64(width), UInt64(height)]
        dimensions.withUnsafeMutableBytes { digest.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        digest.update(data: pixels)
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Per-asset quality analysis plus the rendition digest used to prefilter
/// exact-duplicate candidates.
struct LibraryQualitySample: Sendable {
    let metrics: CleanupMetrics
    let pixelDigest: String?
    let filename: String?

    init(metrics: CleanupMetrics, pixelDigest: String?, filename: String? = nil) {
        self.metrics = metrics
        self.pixelDigest = pixelDigest
        self.filename = filename
    }

    static func analyze(_ image: CGImage, filename: String?) async -> Self? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            Self(metrics: CleanupScanner.analyze(image), pixelDigest: LibraryPixelDigest.of(image), filename: filename)
        }
    }
}

typealias LibraryQualitySampler = @Sendable (LibraryImageItem) async -> LibraryQualitySample?
typealias LibraryIdentityResolver = @Sendable (LibraryImageItem) async -> LibraryResourceIdentity?
/// Distance between two archived feature prints, or nil when either cannot be decoded.
typealias LibraryPrintDistance = @Sendable (Data, Data) -> Float?

/// Read-only review of an explicit asset subset. Reports exact duplicate
/// groups (resource-group identity), similar neighbor pairs, closed-eye and
/// blurry candidates with the folder cleanup thresholds. Only the first
/// `windowLimit` assets are inspected so memory and pair comparisons stay
/// bounded; progress streams per asset and a cancelled or superseded scan
/// never reports. Nothing here writes, rates, moves or downloads anything.
@MainActor
final class LibraryCleanupScan {
    nonisolated static let windowLimit = 2000
    /// Similar photos are compared with their nearby neighbors in scope order,
    /// which keeps the comparisons linear and matches burst sequences.
    nonisolated static let neighborWindow = 8

    struct Progress: Equatable {
        var checked = 0
        var indexed = 0
        var verified = 0
        var total = 0
    }

    struct Results {
        var groups: [CleanupCategory: [[LibraryImageItem]]] = [:]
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
            var byPixels: [String: [LibraryImageItem]] = [:]
            var prints: [(LibraryImageItem, Int, Data)] = []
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
                    if let digest = analysis.pixelDigest { byPixels[digest, default: []].append(item) }
                    if let print = metrics.featurePrint { prints.append((item, offset, print)) }
                }
                onUpdate(.progress(results.progress))
            }

            // Only assets that share rendition pixels have their resource
            // groups read; the verdict itself comes from the full group.
            var exact: [LibraryResourceIdentity: [LibraryImageItem]] = [:]
            for candidates in byPixels.values where candidates.count > 1 {
                for item in candidates {
                    guard !Task.isCancelled else { return }
                    let verified = await identity(item)
                    guard !Task.isCancelled else { return }
                    if let verified {
                        exact[verified, default: []].append(item)
                        results.progress.verified += 1
                    }
                    onUpdate(.progress(results.progress))
                }
            }
            let order = Dictionary(uniqueKeysWithValues: window.enumerated().map { ($1.id, $0) })
            results.positions = order
            results.groups[.duplicate] = exact.values.filter { $0.count > 1 }.sorted {
                order[$0[0].id, default: 0] < order[$1[0].id, default: 0]
            }

            let exactIDs = Set(exact.values.flatMap { $0.dropFirst().map(\.id) })
            results.groups[.similar] = await Self.similarGroups(prints, excluding: exactIDs, distance: distance)
            guard !Task.isCancelled else { return }
            onUpdate(.finished(results))
        }
    }

    func cancel() {
        active?.cancel()
        active = nil
    }

    /// Each photo keeps its closest earlier neighbor within the window, so a
    /// burst yields a chain of adjacent pairs rather than every combination.
    nonisolated private static func similarGroups(
        _ prints: [(LibraryImageItem, Int, Data)], excluding exactIDs: Set<String>,
        distance: LibraryPrintDistance?
    ) async -> [[LibraryImageItem]] {
        let threshold = CleanupResult.similarDistance
        var groups: [[LibraryImageItem]] = []
        var observations: [Int: VNFeaturePrintObservation] = [:]
        func decode(_ position: Int) -> VNFeaturePrintObservation? {
            autoreleasepool {
                try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: prints[position].2)
            }
        }
        for (index, entry) in prints.enumerated() {
            guard !Task.isCancelled else { return [] }
            guard !exactIDs.contains(entry.0.id) else { continue }
            var best: (LibraryImageItem, Float)?
            let start = max(0, index - neighborWindow)
            observations = observations.filter { $0.key >= start }
            let current = distance == nil ? decode(index) : nil
            observations[index] = current
            for prior in start..<index {
                let candidate = prints[prior]
                guard entry.1 - candidate.1 <= neighborWindow && !exactIDs.contains(candidate.0.id) else { continue }
                let value: Float
                if let distance, let measured = distance(entry.2, candidate.2) {
                    value = measured
                } else if let current, let previous = observations[prior] {
                    var measured: Float = .infinity
                    guard (try? current.computeDistance(&measured, to: previous)) != nil else { continue }
                    value = measured
                } else { continue }
                guard value <= threshold else { continue }
                if best.map({ value <= $0.1 }) ?? true { best = (candidate.0, value) }
            }
            if let best { groups.append([best.0, entry.0]) }
        }
        return groups
    }
}
