import CryptoKit
import Foundation

/// Content fingerprint of one PhotoKit resource: type, format and SHA-256 of
/// its bytes, read from local data only.
package struct LibraryResourceFingerprint: Hashable, Sendable {
    let type: Int
    let format: String
    let digest: SHA256.Digest

    package init(type: Int, format: String, digest: SHA256.Digest) {
        self.type = type
        self.format = format
        self.digest = digest
    }

    var key: String {
        "\(type)|\(format)|" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Identity of a whole resource group as a multiset of resource fingerprints.
/// Two assets are exact duplicates only when every resource — original, RAW
/// alternate, paired Live Photo video, adjustment data — carries the same
/// bytes. Assets whose group cannot be verified locally never receive an
/// identity and therefore never become exact candidates.
package struct LibraryResourceIdentity: Hashable, Sendable {
    private let resources: [LibraryResourceFingerprint: Int]

    package init?(_ fingerprints: [LibraryResourceFingerprint]) {
        guard !fingerprints.isEmpty else { return nil }
        resources = Dictionary(grouping: fingerprints, by: { $0 }).mapValues(\.count)
    }

    package static func == (lhs: LibraryResourceIdentity, rhs: LibraryResourceIdentity) -> Bool {
        lhs.resources == rhs.resources
    }

    package var stableDigest: String {
        var hash = SHA256()
        for resource in resources.keys.sorted(by: { $0.key < $1.key }) {
            let key = resource.key
            hash.update(data: Data("\(resources[resource, default: 0]):\(key.utf8.count):\(key)".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    package func hash(into hasher: inout Hasher) {
        for fingerprint in resources.keys.sorted(by: { $0.key < $1.key }) {
            hasher.combine(fingerprint)
            hasher.combine(resources[fingerprint] ?? 0)
        }
    }
}

/// Accumulates a SHA-256 while PhotoKit streams one resource, and settles the
/// continuation even when the request is cancelled before PhotoKit replies.
package final class LibraryResourceDigest: @unchecked Sendable {
    private let lock = NSLock()
    private var hasher = SHA256()
    private var readBytes = false
    private var continuation: CheckedContinuation<SHA256.Digest?, Never>?
    private var cancelRequest: (() -> Void)?
    private var isCancelled = false

    package init() {}

    /// `start` begins the read and returns a closure that cancels it.
    package func read(start: (@escaping (Data) -> Void, @escaping (Error?) -> Void) -> () -> Void) async -> SHA256.Digest? {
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
                    if self.continuation != nil { cancelRequest = cancel }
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
