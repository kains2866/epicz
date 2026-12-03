import CryptoKit
import Foundation
import Photos
import Vision

/// One read-only resource descriptor of a library asset. Types are stored as
/// PhotoKit raw values so tests can describe RAW alternates and paired videos
/// without fetching real assets.
struct LibraryResourceInfo: Equatable, Sendable {
    let type: PHAssetResourceType
    let filename: String?

    /// The resource-group signature used for exact-duplicate identity: two
    /// assets can only be exact duplicates when every resource (photo, RAW
    /// alternate, paired video) matches in type, name and content.
    var signature: String {
        "\(type.rawValue)|\(filename ?? "")"
    }
}

/// Supplies resource descriptors and content fingerprints without mutating
/// anything. A review scan only reads.
protocol LibraryResourceProviding: AnyObject {
    /// nil when the asset's resource group cannot be verified locally (for
    /// example a cloud-only photo); such assets are never exact candidates.
    func resources(for item: LibraryImageItem) -> [LibraryResourceInfo]?
    /// Stable content fingerprint of one resource, or nil when the resource
    /// cannot be read locally. No implementation may download to answer this.
    func fingerprint(of resource: LibraryResourceInfo, in item: LibraryImageItem) -> String?
}

/// PhotoKit-backed provider. Resources are hashed from local data only; cloud
/// resources fail the read and return nil so the verdict stays conservative.
final class SystemPhotoLibraryResources: LibraryResourceProviding {
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "epicz.library-resources"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    func resources(for item: LibraryImageItem) -> [LibraryResourceInfo]? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: options).firstObject
        else { return nil }
        let descriptors = PHAssetResource.assetResources(for: asset).map { resource in
            LibraryResourceInfo(type: resource.type, filename: Self.filename(of: resource))
        }
        return descriptors.isEmpty ? nil : descriptors
    }

    func fingerprint(of resource: LibraryResourceInfo, in item: LibraryImageItem) -> String? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject
        else { return nil }
        let match = PHAssetResource.assetResources(for: asset).first {
            $0.type == resource.type && Self.filename(of: $0) == resource.filename
        }
        guard let match else { return nil }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let box = FingerprintBox()
        var digest: String?
        let done = DispatchSemaphore(value: 0)
        PHAssetResourceManager.default().requestData(
            for: match, options: options,
            dataReceivedHandler: { data in
                box.lock.lock()
                box.hasher.update(data: data)
                box.lock.unlock()
            },
            completionHandler: { error in
                box.lock.lock()
                digest = error == nil ? box.hasher.finalize().map { String(format: "%02x", $0) }.joined() : nil
                box.lock.unlock()
                done.signal()
            }
        )
        done.wait()
        return digest
    }

    private static func filename(of resource: PHAssetResource) -> String? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return resource.filename }
        #endif
        return resource.originalFilename
    }

    private final class FingerprintBox {
        let lock = NSLock()
        var hasher = SHA256()
    }
}

/// Quality verdicts for one asset, computed from locally readable pixels.
/// The review stays read-only: candidates are surfaced for the user, never
/// rated, edited or deleted.
struct LibraryQualityMetrics: Sendable {
    let stamp: LibraryImageItem
    let sharpness: Float
    let faceCount: Int
    let closedFaces: Int
    let featurePrint: Data?
}

typealias LibraryQualityAnalyzer = @Sendable (LibraryImageItem) async -> LibraryQualityMetrics?

/// Compares stored feature prints. Injectable so tests can describe similar
/// and dissimilar assets without running Vision.
typealias LibrarySimilarity = @Sendable (Data, Data) -> Float?

/// Groups exact duplicates only when the full resource groups are equivalent.
/// Approximate similarity never upgrades to an exact verdict: two assets that
/// merely show the same frame but differ in RAW alternates or paired video
/// stay out of the exact groups.
enum LibraryResourceGroups {
    static func exactGroups(
        of items: [LibraryImageItem],
        resources: (LibraryImageItem) -> [LibraryResourceInfo]?,
        fingerprint: (LibraryResourceInfo, LibraryImageItem) -> String?
    ) -> [[LibraryImageItem]] {
        var bySignature: [String: [LibraryImageItem]] = [:]
        var order: [String] = []
        for item in items {
            guard let descriptors = resources(item), !descriptors.isEmpty else { continue }
            let signature = descriptors.map(\.signature).sorted().joined(separator: ";")
            if bySignature[signature] == nil { order.append(signature) }
            bySignature[signature, default: []].append(item)
        }

        var groups: [[LibraryImageItem]] = []
        for signature in order {
            var byPrints: [[String]: [LibraryImageItem]] = [:]
            for item in bySignature[signature]! {
                guard var prints = fingerprints(of: item, resources: resources, fingerprint: fingerprint)
                else { continue }
                byPrints[prints, default: []].append(item)
            }
            for (_, group) in byPrints where group.count > 1 {
                groups.append(group)
            }
        }
        return groups
    }

    private static func fingerprints(
        of item: LibraryImageItem,
        resources: (LibraryImageItem) -> [LibraryResourceInfo]?,
        fingerprint: (LibraryResourceInfo, LibraryImageItem) -> String?
    ) -> [String]? {
        guard let descriptors = resources(item)?.sorted(by: { $0.signature < $1.signature }),
              !descriptors.isEmpty else { return nil }
        var prints: [String] = []
        for descriptor in descriptors {
            guard let print = fingerprint(descriptor, item) else { return nil }
            prints.append(print)
        }
        return prints
    }
}

/// Read-only scan of the current library scope: exact duplicates (verified by
/// equivalent resource groups), approximate similar pairs, and low-quality
/// candidates. Only the explicit item subset is inspected, progress streams
/// per item, and every run is tagged so a superseded scan cannot report.
@MainActor
final class LibraryCleanupScan {
    struct Results {
        var exactGroups: [[LibraryImageItem]] = []
        var similarPairs: [(LibraryImageItem, LibraryImageItem)] = []
        var blurry: [LibraryImageItem] = []
        var closedEyes: [LibraryImageItem] = []
        var skipped = 0
    }

    enum Event {
        case progress(item: LibraryImageItem, processed: Int, total: Int)
        case finished(Results)
    }

    /// Same blur verdict as the folder cleanup mode.
    static let blurThreshold: Float = CleanupResult.blurThreshold

    private let items: [LibraryImageItem]
    private let analyzer: LibraryQualityAnalyzer
    private let resourceProvider: LibraryResourceProviding?
    private let similarity: LibrarySimilarity
    private let similarThreshold: Float
    private var active: Task<Void, Never>?

    init(
        items: [LibraryImageItem], analyzer: @escaping LibraryQualityAnalyzer,
        resourceProvider: LibraryResourceProviding?, similarity: @escaping LibrarySimilarity,
        similarThreshold: Float = 20.0
    ) {
        self.items = items
        self.analyzer = analyzer
        self.resourceProvider = resourceProvider
        self.similarity = similarity
        self.similarThreshold = similarThreshold
    }

    deinit { active?.cancel() }

    @discardableResult
    func run(requestID: UUID = UUID(), onUpdate: @escaping @MainActor (UUID, Event) -> Void) -> UUID {
        active?.cancel()
        let items = self.items
        let analyzer = self.analyzer
        let resourceProvider = self.resourceProvider
        let similarity = self.similarity
        let similarThreshold = self.similarThreshold
        active = Task(priority: .utility) {
            var metrics: [String: LibraryQualityMetrics] = [:]
            var order: [String] = []
            var skipped = 0
            for item in items {
                guard !Task.isCancelled else { return }
                let value = await analyzer(item)
                guard !Task.isCancelled else { return }
                if let value {
                    metrics[value.stamp.id] = value
                    order.append(value.stamp.id)
                } else {
                    skipped += 1
                }
                onUpdate(requestID, .progress(item: item, processed: order.count + skipped, total: items.count))
            }
            guard !Task.isCancelled else { return }

            var results = Results()
            results.skipped = skipped
            if let resourceProvider {
                results.exactGroups = LibraryResourceGroups.exactGroups(
                    of: items,
                    resources: { resourceProvider.resources(for: $0) },
                    fingerprint: { resourceProvider.fingerprint(of: $0, in: $1) }
                )
            }
            if !Task.isCancelled {
                // Exact duplicates already imply identical pixels; approximate
                // pairs cover the similar-but-not-identical remainder and are
                // reported separately from exact groups.
                let exact = Set(results.exactGroups.flatMap { group in group.map { $0.id } })
                let indexed = order.compactMap { metrics[$0] }.sorted { $0.stamp.id < $1.stamp.id }
                var pairs: [(LibraryImageItem, LibraryImageItem)] = []
                for i in 0..<indexed.count {
                    guard !Task.isCancelled else { return }
                    for j in (i + 1)..<indexed.count {
                        let a = indexed[i], b = indexed[j]
                        guard !exact.contains(a.stamp.id) || !exact.contains(b.stamp.id) else { continue }
                        guard let distance = similarity(a.featurePrint ?? Data(), b.featurePrint ?? Data())
                        else { continue }
                        if distance <= similarThreshold { pairs.append((a.stamp, b.stamp)) }
                    }
                }
                results.similarPairs = pairs
            }
            if !Task.isCancelled {
                for id in order {
                    guard let value = metrics[id] else { continue }
                    if value.faceCount > 0, value.closedFaces > 0 {
                        results.closedEyes.append(value.stamp)
                    } else if value.sharpness < Self.blurThreshold {
                        results.blurry.append(value.stamp)
                    }
                }
            }
            guard !Task.isCancelled else { return }
            onUpdate(requestID, .finished(results))
        }
        return requestID
    }

    func cancel() { active?.cancel() }
}
