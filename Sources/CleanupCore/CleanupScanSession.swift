/// The lifetime of a candidate bucket is the scope, not a page. Only a first
/// collision schedules its earlier member, even for a very large duplicate set.
public struct CleanupScanSession: Sendable {
    public static let batchSize = 2_000
    private let fullVerification: Bool
    private var seen: Set<String> = []
    private var first: [String: String] = [:]
    private var collided: Set<String> = []
    private var pending: Set<String> = []
    private var representative: [String: String] = [:]
    public private(set) var duplicates: [String: [String]] = [:]
    public private(set) var skippedVideos = 0
    public private(set) var verified = 0
    public private(set) var unavailable = 0
    public var checked: Int { seen.count }
    public var batchComplete: Bool { checked > 0 && checked.isMultiple(of: Self.batchSize) }

    public init(fullVerification: Bool = false) { self.fullVerification = fullVerification }

    public mutating func skipVideo() { skippedVideos += 1 }

    public mutating func append(id: String, candidate: String?) -> [String] {
        guard seen.insert(id).inserted else { return [] }
        var reads = [id]
        if !fullVerification {
            guard let candidate else { unavailable += 1; return [] }
            guard let prior = first[candidate] else { first[candidate] = id; return [] }
            if collided.insert(candidate).inserted { reads.insert(prior, at: 0) }
        }
        pending.formUnion(reads)
        return reads
    }

    @discardableResult
    public mutating func verify(id: String, digest: String?) -> String? {
        guard pending.remove(id) != nil else { return nil }
        guard let digest, !digest.isEmpty else { unavailable += 1; return nil }
        verified += 1
        guard let prior = representative[digest] else { representative[digest] = id; return nil }
        duplicates[digest, default: [prior]].append(id)
        return prior
    }
}
