import Foundation
import os

/// The window owns confirmation and review state. Only completed writes are reported as successes.
@MainActor
final class CleanupMutation {
    private static var active: UUID?
    static var busy: Bool { active != nil }
    private var operation: UUID?
    private var history: [(outcome: Trash.Outcome, time: TimeInterval)] = []
    private(set) var fileRevision = 0
    var isBusy: Bool { operation != nil }
    var canUndo: Bool { !Self.busy && !Trash.busy && !history.isEmpty }

    // A rescan can create a newer draft while a file restore is still available.
    func hasUndo(after reviewTime: TimeInterval?) -> Bool {
        guard let last = history.last else { return false }
        return reviewTime.map { last.time > $0 } ?? true
    }

    private func begin() -> UUID? {
        guard !Self.busy else { return nil }
        let token = UUID()
        Self.active = token
        operation = token
        return token
    }

    private func finish(_ token: UUID) -> Bool {
        guard operation == token else { return false }
        Self.active = nil
        operation = nil
        return true
    }

    func trash(_ files: [String: [URL]], known: [URL], expected: [URL: RawFileSafety.FileIdentity],
               whileCurrent: @escaping () -> Bool = { true },
               completion: @escaping (Set<String>, String?) -> Void) {
        let units = Array(files.values)
        let urls = units.flatMap { $0 }
        guard !urls.isEmpty, files[""] == nil, !units.contains(where: \.isEmpty),
              urls.allSatisfy(\.isFileURL), Set(urls.map(\.standardizedFileURL)).count == urls.count,
              !QuietTest.on || RawPairSelfTest.requestedFixtures != nil,
              let token = begin() else {
            completion([], RawFileSafety.unverifiedMessage)
            return
        }
        Task {
            for unit in units {
                guard let primary = unit.first else { continue }
                for movie in unit where Video.isVideo(movie) {
                    do { try await LivePair.verify(primary, movie) }
                    catch {
                        if finish(token) { completion([], RawFileSafety.unverifiedMessage) }
                        return
                    }
                }
            }
            guard whileCurrent() else {
                if finish(token) { completion([], RawFileSafety.unverifiedMessage) }
                return
            }
            moveVerified(files, units: units, known: known, expected: expected, token: token, completion: completion)
        }
    }

    private func moveVerified(_ files: [String: [URL]], units: [[URL]], known: [URL],
                              expected: [URL: RawFileSafety.FileIdentity], token: UUID,
                              completion: @escaping (Set<String>, String?) -> Void) {
        Trash.trash(units.flatMap { $0 }, known: known, expected: expected, units: units, reviewedCleanup: true) { [self] outcome in
            guard finish(token) else { return }
            let moved = Set(outcome.moved.keys)
            let successes = Set(files.compactMap { id, members in
                moved.isSuperset(of: members) ? id : nil
            })
            if !moved.isEmpty {
                fileRevision += 1
                history.append((outcome, ProcessInfo.processInfo.systemUptime))
                for url in moved { ImageLoader.shared.evict(url: url) }
            }
            // A partially moved unit is undoable, but stays in review.
            let affected = files.values.filter { !moved.isDisjoint(with: $0) }.count
            completion(successes, Trash.summary(outcome, count: affected))
        }
    }

    func undo(completion: @escaping (String?) -> Void) {
        guard canUndo, let record = history.last?.outcome else { return completion(nil) }
        do { try ViewerViewController.prepareTrashRestore() }
        catch { return completion(error.localizedDescription) }
        guard let token = begin() else { return completion(nil) }
        Trash.writes.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Trash.restore(record.moved, identities: record.trashedIdentities,
                                       originalVolumeUUIDs: record.originalVolumeUUIDs)
            DispatchQueue.main.async { [self] in
                defer { Trash.writes.leave(); result.recovery.publish() }
                guard finish(token) else { return }
                let step = history.removeLast()
                var pending = step.outcome
                pending.moved = pending.moved.filter { !result.restored.contains($0.key) }
                pending.trashedIdentities = result.identities ?? record.trashedIdentities
                for url in result.restored { ImageLoader.shared.evict(url: url) }
                var message = L10n.f("cleanup.restored", "已恢复 %d 个文件", result.restored.count)
                if !pending.moved.isEmpty {
                    history.append((pending, step.time))
                    message += " · " + L10n.f("msg.batchFailed", "%d 个文件没能处理", pending.moved.count)
                }
                if let reason = result.blockedReason { message += " · " + reason }
                completion(message)
            }
        }
    }

    // PhotoKit can ask again inside performChangesAndWait. A cached approval
    // could outlive a decision change, but waiting indefinitely for the UI
    // could deadlock the transaction. Reject the write if it cannot be checked.
    private nonisolated static func checkReview(_ current: @escaping @MainActor () -> Bool) -> Bool {
        if Thread.isMainThread { return MainActor.assumeIsolated { current() } }
        let log = DeletionTrace.log
        let id = log.makeSignpostID()
        let span = log.beginInterval("ReviewRoundTrip", id: id)
        defer { log.endInterval("ReviewRoundTrip", span) }
        let result = OSAllocatedUnfairLock(initialState: false)
        let check = DispatchWorkItem {
            log.emitEvent("ReviewOnMain", id: id)
            let valid = MainActor.assumeIsolated { current() }
            result.withLock { $0 = valid }
        }
        DispatchQueue.main.async(execute: check)
        guard check.wait(timeout: .now() + 2) == .success else {
            check.cancel()
            return false
        }
        return result.withLock { $0 }
    }

    func delete(_ items: [LibraryImageItem], source: SystemLibraryProviding, removingFrom album: LibraryAlbum?,
                whileCurrent: @escaping () -> Bool, uncertain: @escaping () -> Void = {},
                completion: @escaping (Set<String>, String?) -> Void) {
        var versions: [String: LibraryImageItem] = [:]
        var selection: [LibraryImageItem] = []
        for item in items {
            if let prior = versions[item.id] {
                guard prior == item else { return completion([], LibraryDeletionError.changed.errorDescription) }
            } else {
                versions[item.id] = item
                selection.append(item)
            }
        }
        guard !selection.isEmpty, versions[""] == nil, let token = begin() else {
            return completion([], LibraryDeletionError.changed.errorDescription)
        }
        let complete: (Set<String>, String?) -> Void = { [self] ids, message in
            guard finish(token) else { return }
            completion(ids, message)
        }
        guard source.permission == .allowed else { return complete([], LibraryDeletionError.permission.errorDescription) }
        guard whileCurrent() else { return complete([], LibraryDeletionError.changed.errorDescription) }
        let current = { [self] in
            Self.checkReview { self.operation == token && whileCurrent() }
        }

        guard let album else {
            guard let provider = source.deletionProvider else {
                return complete([], LibraryDeletionError.unsupported.errorDescription)
            }
            let ids = Set(versions.keys)
            provider.delete(selection, whileCurrent: current) { result in
                switch result {
                case .success: complete(ids, nil)
                case .failure(let error):
                    if case .failed = error, self.operation == token { uncertain() }
                    complete([], error.errorDescription)
                }
            }
            return
        }

        let reject: (Error) -> Void = { error in
            complete([], LibraryMembershipText.message(for: error as? LibraryMembershipError ?? .transaction))
        }
        guard source.canEditAlbumMembership else { return reject(LibraryMembershipError.permission) }
        guard !album.id.isEmpty, album.membership.contains(.remove), let provider = source.membershipProvider else {
            return reject(LibraryMembershipError.unavailable)
        }
        let intent = LibraryMembershipIntent(action: .remove, target: album, sourceAlbumID: album.id, selection: selection)
        provider.prepare(intent, reversing: nil) { [self] result in
            guard operation == token else { return }
            do {
                let plan = try result.get()
                guard whileCurrent(), source.canEditAlbumMembership, plan.delta == intent.selection else {
                    throw LibraryMembershipError.stale
                }
                provider.commit(plan, whileCurrent: current) { result in
                    switch result {
                    case .success: complete(Set(plan.delta.map(\.id)), nil)
                    case .failure(let error): reject(error)
                    }
                }
            } catch { reject(error) }
        }
    }
}
