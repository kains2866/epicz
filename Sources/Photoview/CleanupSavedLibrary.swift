import CleanupCore
import Foundation

/// A complete, ordered All Photos scan. Positions include videos so a PhotoKit
/// insertion index can be used directly. Feature prints stay in the asset cache.
struct CleanupSavedLibrary: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let asset: LibraryImageItem
        let version: String
        let name: String
        let bucket: String?
        let signature: Data?
        let analyzed: Bool
        let quality: Float
        let blurry: Bool
        let closed: Bool
        var digest: String?
        var retryPair = false

        init(_ photo: CleanupPhoto, asset: LibraryImageItem, bucket: String?, features: CleanupFeatures?) {
            self.asset = asset
            version = photo.key.version
            name = photo.name
            self.bucket = bucket
            signature = features?.signature?.packed
            analyzed = features != nil
            quality = photo.quality
            blurry = photo.blurry
            closed = photo.closed
            digest = photo.digest
        }

        func photo(id: String) -> CleanupPhoto {
            CleanupPhoto(key: .init(id: id, version: version), file: nil, unit: nil, asset: asset, name: name,
                         pixels: asset.pixelSize, date: asset.captureDate, quality: quality, blurry: blurry, closed: closed)
        }
    }

    var ids = [String]()
    var videoIDs = Set<String>()
    var entries = [String: Entry]()
    var matches = [CleanupMatch]()

    /// A complete deletion history can supply the final membership without
    /// fetching missing assets. Unknown IDs and outstanding reads use reconciliation.
    func canRemoveOnly(_ delta: CleanupDelta, prefix: String, count: Int) -> Bool {
        guard delta.onlyDeletes, ids.count - delta.deleted.count == count else { return false }
        return delta.deleted.allSatisfy { raw in
            let id = prefix + raw
            return entries[id] != nil || videoIDs.contains(id)
        }
    }

    mutating func orderPhotos(_ items: [LibraryImageItem], prefix: String) {
        var photos = items.makeIterator()
        for index in ids.indices where !videoIDs.contains(ids[index]) {
            if let photo = photos.next() { ids[index] = prefix + photo.id }
        }
    }

    func encoded() async throws -> Data { try PropertyListEncoder().encode(self) }

    static func decode(_ data: Data, prefix: String) async -> Self? {
        guard let value = try? PropertyListDecoder().decode(Self.self, from: data) else { return nil }
        let ids = Set(value.ids)
        guard ids.count == value.ids.count, ids.allSatisfy({ $0.hasPrefix(prefix) }),
              ids.subtracting(value.entries.keys) == value.videoIDs,
              value.entries.allSatisfy({ id, entry in
                  ids.contains(id) && id == prefix + entry.asset.id && !entry.asset.isVideo && !entry.version.isEmpty
              }), value.matches.allSatisfy({ pair in
                  value.entries[pair.a] != nil && value.entries[pair.b] != nil && pair.a != pair.b &&
                      [pair.a, pair.b].contains(pair.keeper)
              }) else { return nil }
        return value
    }

    struct Result {
        var photos = [String: CleanupPhoto]()
        var order = [String]()
        var session = CleanupScanSession()
        var missing = Set<String>()
        var analyzedCount = 0
        var needsDigest = [String]()
        var representatives = [String]()
        var ambiguous = false
    }

    // Replay cheap bucket membership in source order. Only a newly colliding
    // bucket, or a previously unavailable original, can require an actual read.
    func project(excluding excluded: Set<String> = []) async -> Result {
        var result = Result()
        var representatives = [String: String]()
        for id in ids where !excluded.contains(id) {
            guard let entry = entries[id] else { result.session.skipVideo(); continue }
            result.order.append(id)
            result.photos[id] = entry.photo(id: id)
            if !entry.analyzed || entry.bucket == nil { result.missing.insert(id) }
            for target in result.session.append(id: id, candidate: entry.bucket) {
                let digest = entries[target]?.digest
                result.session.verify(id: target, digest: digest)
                result.photos[target]?.digest = digest
                guard let digest else {
                    result.needsDigest.append(target)
                    result.missing.insert(target)
                    continue
                }
                if target != id, entries[target]?.analyzed == true {
                    // A late digest across different preview buckets can change
                    // visibility mid-scan. Replay the original pipeline in that case.
                    if representatives[digest] != nil { result.ambiguous = true }
                    else { representatives[digest] = target }
                }
            }
            guard entry.analyzed else { continue }
            result.analyzedCount += 1
            if let digest = result.photos[id]?.digest {
                guard representatives[digest] == nil else { continue }
                representatives[digest] = id
            }
            result.representatives.append(id)
        }
        return result
    }

    struct Query {
        let id: String
        let hits: [String]
        let nearby: [String]
        var peers: Set<String> { Set(hits).union(nearby.suffix(32)) }
    }

    func queries(previous: Self, before: Result, after: Result, changed: Set<String>) async -> [Query]? {
        guard !before.ambiguous, !after.ambiguous else { return nil }
        let oldIDs = Set(before.representatives), newIDs = Set(after.representatives)
        let edited = changed.intersection(newIDs).union(oldIDs.symmetricDifference(newIDs))
        // Removing a separator can join two date ties and reorder surviving
        // representatives, even when the removed photo was a duplicate.
        let oldOrder = before.representatives.lazy.filter { !edited.contains($0) }
        let newOrder = after.representatives.lazy.filter { !edited.contains($0) }
        var dirty = edited
        for (old, new) in zip(oldOrder, newOrder) where old != new { dirty.insert(new) }
        guard !dirty.isEmpty else { return [] }
        var timeBuckets = Set<Double>()
        func bucket(_ date: Date) -> Double { floor(date.timeIntervalSince1970 / 30) }
        for id in dirty {
            for date in [previous.entries[id]?.asset.captureDate, entries[id]?.asset.captureDate].compactMap({ $0 }) {
                let key = bucket(date)
                timeBuckets.formUnion([key - 1, key, key + 1])
            }
        }
        var required = dirty
        for id in after.representatives {
            if let date = entries[id]?.asset.captureDate, timeBuckets.contains(bucket(date)) { required.insert(id) }
        }
        func signatures(_ library: Self, _ order: [String]) -> [(String, CleanupVisualSignature)]? {
            var values = [(String, CleanupVisualSignature)]()
            for id in order {
                guard let bytes = library.entries[id]?.signature else { continue }
                guard let value = CleanupVisualSignature(packed: bytes) else { return nil }
                values.append((id, value))
            }
            return values
        }
        guard let old = signatures(previous, before.representatives), let new = signatures(self, after.representatives),
              !Task.isCancelled else { return nil }
        let hits = CleanupVisualSearch.affectedHits(before: old, after: new, changed: dirty, required: required)
        let bursts = CleanupBurst()
        var queries = [Query]()
        for id in after.representatives {
            let candidates = hits[id] ?? []
            let query = hits[id] != nil || required.contains(id)
            let nearby = bursts.insert(id: id, capturedAt: entries[id]?.asset.captureDate,
                                        visualCandidates: candidates, query: query, nearbyLimit: 32, isSimilar: { _ in true })
            if query { queries.append(Query(id: id, hits: candidates, nearby: nearby)) }
        }
        return queries
    }
}
