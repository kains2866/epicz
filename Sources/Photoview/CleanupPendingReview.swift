import CleanupCore
import Foundation
import os
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

/// PhotoKit can block on both the snapshot lookup and the current-version fetch.
/// Only immutable inputs cross to the production validation queue.
struct LibraryReviewVersions {
    let items: [LibraryImageItem]
    var snapshot: LibraryAssets?
    var peers: [LibraryImageItem] = []

    func matches(_ provider: SystemLibraryProviding) -> Bool {
        matches { items, deleting in
            provider.areCurrent(items) && (!deleting || provider.canPerform(.delete, on: items))
        }
    }

    func matches(check: ([LibraryImageItem], Bool) -> Bool) -> Bool {
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { return false }
        guard let snapshot else { return check(items, false) }
        let positions = snapshot.positions(of: items.map(\.id))
        let expected = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        guard positions.count == items.count, Set(positions.values) == Set(expected.keys),
              positions.allSatisfy({ index, id in
                  (0..<snapshot.count).contains(index) && snapshot.item(at: index) == expected[id]
              }), check(items, true) else { return false }
        return peers.isEmpty || check(peers, false)
    }
}

/// A draft is a versioned request, not evidence that its asset still exists.
/// Keep these reads separate from the ordered scanner and any restored preview.
@MainActor final class CleanupPendingReview {
    private(set) var photos = [String: CleanupPhoto]()
    private(set) var order = [String]()
    private var requested = Set<CleanupKey>()
    private(set) var unresolved = Set<CleanupKey>()
    private(set) var unavailable = Set<CleanupKey>()
    private(set) var requiresRescan = false
    private var task: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var recheckToken: UUID?
    private var verified = false
    var isChecking: Bool { task != nil }

    func cancel() {
        task?.cancel()
        task = nil
        recheck?.cancel()
        recheck = nil
        recheckToken = nil
        verified = false
    }

    func resolve(run: CleanupRun, decisions: CleanupDecisions) {
        guard !requiresRescan, !run.finished || isChecking || !unavailable.isEmpty,
              case let .photos(provider, assets, _, _, _) = run.source,
              let namespace = run.namespace, !provider.hasLimitedAccess, run.valid else {
            cancel()
            return
        }
        let prefix = namespace + ":"
        let drafts = decisions.staged.filter { $0.id.hasPrefix(prefix) }
        if requested == drafts && (isChecking || verified) { return }
        // Only a successfully verified queue can reuse digests after an edit.
        // Removing every failed item or interrupting a retry still requires a full check.
        let recheckAll = !verified
        cancel()
        // A suspended window can resume this run. Keep failures until the same
        // versions pass again, even when a queue edit interrupts a retry.
        unavailable.formIntersection(drafts)
        requested = drafts
        unresolved = []
        photos = photos.filter { drafts.contains($0.value.key) }
        order = []
        guard !drafts.isEmpty else { return }

        // Only look up the requested IDs. The positions also give us display order.
        let raw = drafts.map { String($0.id.dropFirst(prefix.count)) }
        let positions = assets.positions(of: raw)
        guard Set(positions.values).count == positions.count,
              Set(positions.values).isSubset(of: raw), !positions.values.contains(""),
              positions.keys.allSatisfy({ (0..<assets.count).contains($0) }) else { return }
        let indices = positions.keys.sorted()
        order = indices.compactMap { positions[$0].map { prefix + $0 } }
        task = Task { [self] in
            defer {
                if !Task.isCancelled {
                    task = nil
                    run.update?(true)
                }
            }
            var resolved = [String: CleanupPhoto]()
            var items = [LibraryImageItem]()
            for index in indices {
                guard !Task.isCancelled, !run.stopped else { return }
                let item = assets.item(at: index)
                guard item.id == positions[index], !item.isVideo, item.modificationDate != nil,
                      provider.isCurrent(item) else { continue }
                if let existing = photos[prefix + item.id], existing.asset == item, drafts.contains(existing.key) {
                    items.append(item)
                    resolved[existing.id] = existing
                    continue
                }
                guard let (photo, candidate) = await run.readAsset(item, respectPause: false),
                       candidate?.isEmpty == false, drafts.contains(photo.key) else { continue }
                items.append(item)
                resolved[photo.id] = photo
            }
            guard !Task.isCancelled, run.valid, run.historyCurrent else { return }
            assets.cleanupHistory?.orderTies(&items)
            order = items.map { prefix + $0.id }
            photos = resolved
            unresolved = drafts.subtracting(resolved.values.map(\.key))
            guard !resolved.isEmpty, Self.fullLibrary(run),
                  provider.canPerform(.delete, on: resolved.values.compactMap(\.asset)) else { return }

            // Publish the fixed list before reading potentially large originals.
            run.update?(true)
            var failures = Set<CleanupKey>()
            for id in order {
                guard !Task.isCancelled, !run.stopped, let photo = resolved[id] else { return }
                // Photos may evict a previously readable original between retries.
                guard recheckAll || photo.digest == nil else { continue }
                let digest = await Self.localDigest(photo, provider: provider)
                guard !Task.isCancelled, !run.stopped else { return }
                // An unreadable local resource is still a matched draft. Keep it
                // visible and retryable without clearing marks or restarting the scan.
                guard let digest else { failures.insert(photo.key); continue }
                guard photo.digest == nil || photo.digest == digest else {
                    requiresRescan = true
                    return
                }
                resolved[id]?.digest = digest
                photos[id]?.digest = digest
            }
            guard !Task.isCancelled, Self.fullLibrary(run) else { return }
            photos = resolved
            unavailable = failures
            verified = failures.isEmpty && resolved.count == drafts.count
        }
    }

    private static func localDigest(_ photo: CleanupPhoto, provider: SystemLibraryProviding) async -> String? {
        let log = DeletionTrace.log
        let id = log.makeSignpostID()
        let span = log.beginInterval("LocalResources", id: id)
        defer { log.endInterval("LocalResources", span) }
        guard let asset = photo.asset, await photo.image(Int(CleanupScanner.analysisMaxPixel), provider: provider) != nil,
              !Task.isCancelled else { return nil }
        log.emitEvent("PreviewReady", id: id)
        return await provider.reviewIdentity(for: asset)?.stableDigest
    }

    static func fullLibrary(_ run: CleanupRun) -> Bool {
        guard case let .photos(provider, assets, _, nil, false) = run.source, !provider.hasLimitedAccess,
              let history = assets.cleanupHistory, !history.libraryIdentifier.isEmpty, !history.token.isEmpty,
              run.namespace == "photos:" + history.libraryIdentifier,
              history.scope == "all" || history.scope.hasPrefix("all:") else { return false }
        return run.valid && run.historyCurrent
    }

    private enum Verification {
        case stopped, changed, unavailable(CleanupKey), checked
    }

    private static func verify(_ photo: CleanupPhoto, run: CleanupRun, provider: SystemLibraryProviding) async -> Verification {
        guard !Task.isCancelled, !run.stopped, let item = photo.asset,
              let (fresh, _) = await run.readAsset(item, respectPause: false, includeName: false) else { return .stopped }
        guard fresh.key == photo.key else { return .changed }
        guard let digest = await localDigest(photo, provider: provider) else { return .unavailable(photo.key) }
        guard photo.digest == nil || digest == photo.digest else { return .changed }
        // Completing the scan cannot replace the independently verified draft's evidence.
        if let queued = run.pendingReview.photos[photo.id], queued.key == photo.key,
           let expected = queued.digest, expected != digest { return .changed }
        return .checked
    }

    /// Availability can change without changing the Photos version. This also
    /// applies when a warm scan completes before the independent check.
    static func verifyLocal(_ targets: [CleanupPhoto], run: CleanupRun, provider: SystemLibraryProviding,
                            whileCurrent: () -> Bool = { true }, progress: (Int) -> Void = { _ in }) async -> Bool {
        guard !run.pendingReview.requiresRescan else { return false }
        let log = DeletionTrace.log
        let span = log.beginInterval("VerifyLocal", id: log.makeSignpostID(), "count=\(targets.count)")
        defer { log.endInterval("VerifyLocal", span) }
        var failures = Set<CleanupKey>()
        let valid = await withTaskGroup(of: Verification.self) { group in
            // Match the analysis queue's width. Never queue a whole library of resource reads.
            var remaining = targets.makeIterator()
            var done = 0
            for _ in 0..<2 {
                if let photo = remaining.next() { group.addTask { await verify(photo, run: run, provider: provider) } }
            }
            while let result = await group.next() {
                guard !Task.isCancelled, !run.stopped else { group.cancelAll(); return false }
                switch result {
                case .stopped: group.cancelAll(); return false
                case .changed: group.cancelAll(); return rejectChange()
                case .unavailable(let key): failures.insert(key)
                case .checked: break
                }
                done += 1
                progress(done)
                if let photo = remaining.next() { group.addTask { await verify(photo, run: run, provider: provider) } }
            }
            return done == targets.count
        }
        guard valid, !Task.isCancelled, run.valid, run.historyCurrent, whileCurrent() else { return false }
        if !failures.isEmpty {
            run.pendingReview.unavailable = failures
            run.pendingReview.verified = false
            return false
        }
        return true

        // A changed version or digest invalidates the review itself. Retrying a
        // download must never replace the evidence used for the confirmation.
        func rejectChange() -> Bool {
            if !Task.isCancelled, run.valid, run.historyCurrent, whileCurrent() {
                run.pendingReview.verified = false
                run.pendingReview.requiresRescan = true
                run.update?(true)
            }
            return false
        }
    }

    func ready(ids: Set<String>, run: CleanupRun, decisions: CleanupDecisions) -> Bool {
        guard verified, !isChecking, !ids.isEmpty, ids == Set(order), Self.fullLibrary(run), run.source.provider?.deletionProvider != nil,
              let namespace = run.namespace, decisions.canDelete,
              requested == decisions.staged.filter({ $0.id.hasPrefix(namespace + ":") }),
              requested.count == ids.count else { return false }
        return requested.allSatisfy { key in
            guard let photo = photos[key.id], photo.key == key, photo.digest != nil, ids.contains(key.id),
                  !run.missing.contains(key.id), !decisions.isLocked(key), !decisions.isKept(key) else { return false }
            // The scan can veto a conflict, but cannot fill in missing evidence.
            guard let known = run.photos[key.id] else { return !run.finished }
            return known.key == key && known.asset == photo.asset && (known.digest == nil || known.digest == photo.digest)
        }
    }

    func delete(ids: Set<String>, run: CleanupRun, decisions: CleanupDecisions, mutation: CleanupMutation,
                whileCurrent: @escaping () -> Bool, confirm: (CleanupDeletionPlan) -> Bool,
                started: (Task<Void, Never>) -> Void = { _ in },
                progress: @escaping (Int) -> Void = { _ in }, submitting: @escaping () -> Void = {},
                uncertain: @escaping () -> Void = {},
                completion: @escaping (Set<String>, String?) -> Void) {
        let reject = { completion([], cleanupText("changed")) }
        guard !run.finished, recheck == nil, ready(ids: ids, run: run, decisions: decisions), whileCurrent(),
              case let .photos(provider, assets, _, nil, false) = run.source else { return reject() }
        let targets = order.compactMap { photos[$0] }
        let items = targets.compactMap(\.asset)
        let plan = CleanupDeletionPlan(items: targets.map {
            CleanupDeletionItem(key: $0.key, favorite: $0.asset?.isFavorite ?? false,
                                edited: $0.asset?.hasAdjustments ?? false, verified: $0.digest != nil)
        }, groups: [], requested: requested, decisions: decisions, mode: .review)
        guard items.count == ids.count, plan.keys == requested, plan.requiresConfirmation else { return reject() }
        let peers = run.deletionPeers(of: ids)
        func review() -> LibraryReviewVersions? {
            let related = peers.union(run.deletionPeers(of: ids))
            let versions = related.sorted().compactMap { run.photos[$0]?.asset }
            guard related.isDisjoint(with: run.missing), related.count == versions.count else { return nil }
            return LibraryReviewVersions(items: items, snapshot: assets, peers: versions)
        }
        guard review()?.matches(provider) == true, Self.fullLibrary(run), whileCurrent() else { return reject() }
        guard confirm(plan) else { return completion([], nil) }
        let current = { [self] in
            whileCurrent() && ready(ids: ids, run: run, decisions: decisions) &&
                (try? plan.validate(in: decisions, confirmedLast: true)) != nil
        }
        guard current() else { return reject() }
        let token = UUID()
        recheckToken = token
        let task = Task { [self] in
            defer {
                if recheckToken == token {
                    recheck = nil
                    recheckToken = nil
                }
            }
            guard !Task.isCancelled, let before = review(), await provider.checkReviewVersions(before), current(),
                  await Self.verifyLocal(targets, run: run, provider: provider, whileCurrent: current, progress: progress),
                  !Task.isCancelled, let after = review(), await provider.checkReviewVersions(after),
                  !Task.isCancelled, current(), review()?.peers == after.peers else {
                return completion([], Task.isCancelled ? nil : cleanupText("changed"))
            }
            submitting()
            mutation.delete(items, source: provider, removingFrom: nil, whileCurrent: current,
                            uncertain: uncertain, completion: completion)
        }
        recheck = task
        started(task)
    }
}

extension CleanupRun {
    func deletionPeers(of ids: Set<String>) -> Set<String> {
        var peers = Set<String>()
        for group in session.duplicates.values where !ids.isDisjoint(with: group) { peers.formUnion(group) }
        for match in matches {
            if ids.contains(match.a) { peers.insert(match.b) }
            if ids.contains(match.b) { peers.insert(match.a) }
        }
        return peers.subtracting(ids)
    }
}
