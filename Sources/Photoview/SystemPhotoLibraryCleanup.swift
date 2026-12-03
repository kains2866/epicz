import CryptoKit
import Foundation
import Vision

/// Content fingerprint of one PhotoKit resource: type, format and SHA-256 of
/// its bytes, read from local data only.
struct LibraryResourceFingerprint: Hashable, Sendable {
    let type: Int
    let format: String
    let digest: SHA256.Digest

    var key: String {
        "\(type)|\(format)|" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Identity of a whole resource group as a multiset of resource fingerprints.
/// Two assets are exact duplicates only when every resource — original, RAW
/// alternate, paired Live Photo video, adjustment data — carries the same
/// bytes. Assets whose group cannot be verified locally never receive an
/// identity and therefore never become exact candidates.
struct LibraryResourceIdentity: Hashable, Sendable {
    private let resources: [LibraryResourceFingerprint: Int]

    init?(_ fingerprints: [LibraryResourceFingerprint]) {
        guard !fingerprints.isEmpty else { return nil }
        resources = Dictionary(grouping: fingerprints, by: { $0 }).mapValues(\.count)
    }

    static func == (lhs: LibraryResourceIdentity, rhs: LibraryResourceIdentity) -> Bool {
        lhs.resources == rhs.resources
    }

    func hash(into hasher: inout Hasher) {
        for fingerprint in resources.keys.sorted(by: { $0.key < $1.key }) {
            hasher.combine(fingerprint)
            hasher.combine(resources[fingerprint] ?? 0)
        }
    }
}

/// Accumulates a SHA-256 while PhotoKit streams one resource, and settles the
/// continuation even when the request is cancelled before PhotoKit replies.
final class LibraryResourceDigest: @unchecked Sendable {
    private let lock = NSLock()
    private var hasher = SHA256()
    private var readBytes = false
    private var continuation: CheckedContinuation<SHA256.Digest?, Never>?
    private var cancelRequest: (() -> Void)?
    private var isCancelled = false

    /// `start` begins the read and returns a closure that cancels it.
    func read(start: (@escaping (Data) -> Void, @escaping (Error?) -> Void) -> () -> Void) async -> SHA256.Digest? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let started = lock.withLock {
                    guard !isCancelled, !Task.isCancelled else { return false }
                    self.continuation = continuation
                    return true
                }
                guard started else { continuation.resume(returning: nil); return }
                let cancel = start({ [self] data in append(data) }, { [self] error in finish(error) })
                let cancelNow = lock.withLock {
                    if continuation != nil { cancelRequest = cancel }
                    return isCancelled
                }
                if cancelNow { cancel() }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func append(_ data: Data) {
        lock.withLock {
            guard continuation != nil, !data.isEmpty else { return }
            readBytes = true
            hasher.update(data: data)
        }
    }

    private func finish(_ error: Error?) {
        let (pending, digest) = lock.withLock {
            // A read that produced no bytes cannot vouch for the resource.
            let digest = error == nil && readBytes && continuation != nil ? hasher.finalize() : nil
            let pending = continuation
            continuation = nil
            cancelRequest = nil
            return (pending, digest)
        }
        pending?.resume(returning: digest)
    }

    private func cancel() {
        let (pending, cancel) = lock.withLock {
            isCancelled = true
            let pending = continuation
            let cancel = cancelRequest
            continuation = nil
            cancelRequest = nil
            return (pending, cancel)
        }
        cancel?()
        pending?.resume(returning: nil)
    }
}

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
        return SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
    }
}

/// Per-asset quality analysis plus the rendition digest used to prefilter
/// exact-duplicate candidates.
struct LibraryQualitySample: Sendable {
    let metrics: CleanupMetrics
    let pixelDigest: String?
}

typealias LibraryQualitySampler = @Sendable (LibraryImageItem) async -> LibraryQualitySample?
typealias LibraryIdentityResolver = @Sendable (LibraryImageItem) async -> LibraryResourceIdentity?
/// Distance between two archived feature prints, or nil when either cannot be decoded.
typealias LibraryPrintDistance = @Sendable (Data, Data) -> Float?

enum LibraryPrintDistances {
    static let vision: LibraryPrintDistance = { a, b in
        guard let first = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: a),
              let second = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: b)
        else { return nil }
        var distance: Float = .greatestFiniteMagnitude
        guard (try? first.computeDistance(&distance, to: second)) != nil else { return nil }
        return distance
    }
}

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
        distance: @escaping LibraryPrintDistance = LibraryPrintDistances.vision,
        onUpdate: @escaping @MainActor (Event) -> Void
    ) {
        cancel()
        let window = Array(items.prefix(max(0, limit)))
        active = Task(priority: .utility) {
            var results = Results()
            results.progress.total = window.count
            var byPixels: [String: [LibraryImageItem]] = [:]
            var prints: [(LibraryImageItem, Data)] = []
            for item in window {
                guard !Task.isCancelled else { return }
                let analysis = await sample(item)
                guard !Task.isCancelled else { return }
                results.progress.checked += 1
                if let analysis {
                    results.progress.indexed += 1
                    let metrics = analysis.metrics
                    if CleanupResult.isBlurry(metrics) { results.groups[.blurry, default: []].append([item]) }
                    if !metrics.closedFaces.isEmpty { results.groups[.closedEyes, default: []].append([item]) }
                    if let digest = analysis.pixelDigest { byPixels[digest, default: []].append(item) }
                    if let print = metrics.featurePrint { prints.append((item, print)) }
                }
                onUpdate(.progress(results.progress))
            }

            // Only assets that share rendition pixels have their resource
            // groups read; the verdict itself comes from the full group.
            var exact: [LibraryResourceIdentity: [LibraryImageItem]] = [:]
            for candidates in byPixels.values where candidates.count > 1 {
                for item in candidates {
                    guard !Task.isCancelled else { return }
                    if let identity = await identity(item) {
                        exact[identity, default: []].append(item)
                    }
                    results.progress.verified += 1
                    onUpdate(.progress(results.progress))
                }
            }
            let order = Dictionary(uniqueKeysWithValues: window.enumerated().map { ($1.id, $0) })
            results.groups[.duplicate] = exact.values.filter { $0.count > 1 }.sorted {
                order[$0[0].id, default: 0] < order[$1[0].id, default: 0]
            }

            let exactIDs = Set(exact.values.filter { $0.count > 1 }.flatMap { $0.map(\.id) })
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
        _ prints: [(LibraryImageItem, Data)], excluding exactIDs: Set<String>,
        distance: @escaping LibraryPrintDistance
    ) async -> [[LibraryImageItem]] {
        await Task.detached(priority: .utility) {
            let threshold = CleanupResult.similarDistance
            var groups: [[LibraryImageItem]] = []
            for (index, entry) in prints.enumerated() {
                guard !Task.isCancelled else { return [] }
                guard !exactIDs.contains(entry.0.id) else { continue }
                var best: (LibraryImageItem, Float)?
                let start = max(0, index - neighborWindow)
                for (item, print) in prints[start..<index] where !exactIDs.contains(item.id) {
                    guard let value = distance(entry.1, print), value <= threshold else { continue }
                    // Ties prefer the most recent neighbor, so a burst chains to the previous shot.
                    if best.map({ value <= $0.1 }) ?? true { best = (item, value) }
                }
                if let best { groups.append([best.0, entry.0]) }
            }
            return groups
        }.value
    }
}
