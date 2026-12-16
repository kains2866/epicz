import Foundation
import Darwin
import CryptoKit

enum RawRestoreJournal {
    private typealias Move = RawFileSafety.FileMove
    private typealias Identity = RawFileSafety.FileIdentity

    private struct Record: Codable {
        let originals: [URL]
        let moves: [Move]
        let holding: [Move]
        let staging: URL
        var originalVolumeUUIDs: [URL: String]?
        var stagingIdentity: Identity?
        var prepared: [Move] = []
        var publishedIdentities: [Identity]?
        var publishedDigests: [Data]?
        var heldIdentities: [Identity]?
        var sourceCleanupComplete = false
        var directCommitted: Bool?
        // Keyed by original path for the ledger, by Trash path for the journal.
        // A non-nil legacy table means that only these members had trusted receipts.
        var legacyReceipts: [URL: Identity]?
        var ledgerMembers: Set<URL>?
        var movedReceipts: [URL: Identity]?
        var rollbackReceipts: [URL: Identity]?

        var paths: [URL] {
            originals + moves.flatMap { [$0.source, $0.destination] }
                + holding.map(\.destination) + prepared.map(\.source) + [staging]
        }

        var committed: Bool { publishedIdentities != nil }

        func backup(at index: Int) -> URL { staging.appendingPathComponent("backup-\(index)") }
    }

    static var fileURL: URL { TrashLedger.fileURL.deletingLastPathComponent().appendingPathComponent("raw-restore.json") }
    static var lockURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("raw-restore.lock") }
    static var hasPending: Bool { RawFileSafety.pathExists(fileURL) }

    static func restore(_ moves: [RawFileSafety.FileMove], originals: [URL],
                        originalVolumeUUIDs: [URL: String], in destination: URL, direct: Bool,
                        legacyReceipts: [URL: RawFileSafety.FileIdentity]?) throws -> String? {
        try withLock {
            guard !hasPending, moves.count == originals.count else { throw recoveryError() }
            let token = FolderWatcher.tempPrefix + UUID().uuidString
            let staging = destination.appendingPathComponent(token, isDirectory: true)
            let holding = moves.enumerated().map { index, move in
                Move(source: move.source, destination: RawFileSafety.parent(of: move.source)
                        .appendingPathComponent("\(token)-\(index)"), identity: move.identity)
            }
            var record = Record(originals: originals, moves: moves, holding: holding, staging: staging,
                                originalVolumeUUIDs: originalVolumeUUIDs.isEmpty ? nil : originalVolumeUUIDs,
                                legacyReceipts: legacyReceipts,
                                ledgerMembers: try TrashLedger.restoreMembers(originals: originals, moves: moves),
                                movedReceipts: [:])
            try validateTestPaths(record)
            // Rename changes ctime. Save the resulting snapshot before any long-running
            // copy or interruption, so a restart can distinguish an edit from that rename.
            func recordMove(_ move: Move) throws {
                guard let current = Identity(at: move.destination), move.identity.isSameFile(as: current)
                else { throw recoveryError() }
                record.movedReceipts?[move.source] = current
                try write(record)
            }
            if direct {
                record.directCommitted = false
                try write(record)
                do {
                    try RawFileSafety.moveTogether(moves) { count in
                        try recordMove(moves[count - 1])
                        if count == 1 { RawPairSelfTest.restoreCheckpoint("same-first") }
                        if count == 2 { RawPairSelfTest.restoreCheckpoint("same-second") }
                    }
                } catch {
                    let restored = try reconcileDirect(record, returned: (error as? RawFileSafety.MoveError)?.rolledBack ?? [:],
                                                        recovering: false)
                    throw RawFileSafety.MoveError(cause: error, remaining: [], rolledBack: restored)
                }
                record.directCommitted = true
                try write(record)
                RawPairSelfTest.restoreCheckpoint("same-committed")
                _ = try reconcileDirect(record)
                return nil
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard let stagingIdentity = Identity(at: staging, directory: true) else { throw recoveryError() }
            record.stagingIdentity = stagingIdentity
            do { try write(record) }
            catch {
                if !hasPending, ownsStaging(record) { _ = rmdir(staging.path) }
                throw error
            }
            do {
                try RawFileSafety.moveTogether(holding) { count in
                    try recordMove(holding[count - 1])
                    if count == 1 { RawPairSelfTest.restoreCheckpoint("partial-holding") }
                }
                RawPairSelfTest.restoreCheckpoint("before-copy")
                var heldIdentities: [Identity] = []
                for (index, (move, held)) in zip(moves, holding).enumerated() {
                    guard let identity = record.movedReceipts?[held.source], identity.stillMatches(held.destination)
                    else { throw recoveryError() }
                    let copy = staging.appendingPathComponent(move.destination.lastPathComponent)
                    try FileManager.default.copyItem(at: held.destination, to: copy)
                    RawPairSelfTest.restoreCheckpoint("unrecorded-copy")
                    guard try RawFileSafety.matchingContents(held.destination, copy), identity.stillMatches(held.destination)
                    else { throw recoveryError() }
                    guard let copied = Identity(at: copy) else { throw recoveryError() }
                    record.prepared.append(Move(source: copy, destination: move.destination, identity: copied))
                    try write(record)
                    try FileManager.default.linkItem(at: copy, to: record.backup(at: index))
                    guard let linked = Identity(at: copy), copied.isSameFile(as: linked) else { throw recoveryError() }
                    record.prepared[index] = Move(source: copy, destination: move.destination, identity: linked)
                    heldIdentities.append(identity)
                    try write(record)
                    if index == 0 { RawPairSelfTest.restoreCheckpoint("mid-copy") }
                }
                try RawFileSafety.moveTogether(record.prepared) { count in
                    if count == 1 { RawPairSelfTest.restoreCheckpoint("partial-publish") }
                }
                let published = try zip(record.prepared, zip(holding, heldIdentities)).map { move, source in
                    let (held, identity) = source
                    guard let current = Identity(at: move.destination), move.identity.isSameFile(as: current),
                          try RawFileSafety.matchingContents(held.destination, move.destination),
                          identity.stillMatches(held.destination), current.stillMatches(move.destination)
                    else { throw recoveryError() }
                    return current
                }
                record.heldIdentities = heldIdentities
                record.publishedIdentities = published
                record.publishedDigests = try zip(moves, published).map { move, stamp in
                    let digest = try digest(at: move.destination)
                    guard stamp.stillMatches(move.destination) else { throw recoveryError() }
                    return digest
                }
                try write(record)
            } catch {
                let cause = (error as? RawFileSafety.MoveError)?.cause ?? error
                let stamps: [URL: Identity]
                do {
                    let saved = try read()
                    guard !saved.committed else { return recoveryError(cause).localizedDescription }
                    stamps = try rollback(saved, recovering: false, returned: (error as? RawFileSafety.MoveError)?.rolledBack ?? [:])
                } catch {
                    let remaining = holding.filter { RawFileSafety.pathExists($0.destination) }
                    throw RawFileSafety.MoveError(cause: recoveryError(error), remaining: remaining)
                }
                throw RawFileSafety.MoveError(cause: cause, remaining: [], rolledBack: stamps)
            }
            RawPairSelfTest.restoreCheckpoint("committed", sourceDirectory: RawFileSafety.parent(of: moves[0].source),
                                              destination: moves[0].destination)
            do {
                try finishCommit(record)
                return nil
            } catch {
                return recoveryError(error).localizedDescription
            }
        }
    }

    static func recoverPending(restoreMissingTargets: Bool = false) throws {
        guard hasPending else { return }
        try withLock {
            guard hasPending else { return }
            var record = try read()
            try validateTestPaths(record)
            if record.directCommitted != nil {
                _ = try reconcileDirect(record)
            } else if record.committed {
                if restoreMissingTargets { try relinkMissingTargets(&record) }
                try finishCommit(record)
            } else {
                _ = try rollback(record, recovering: true, preserveUnsupported: restoreMissingTargets)
            }
        }
    }

    private static func reconcileDirect(_ saved: Record, returned: [URL: Identity] = [:],
                                        recovering: Bool = true) throws -> [URL: Identity] {
        var record = saved
        guard let committed = record.directCommitted else { throw recoveryError() }
        var stamps = record.rollbackReceipts ?? [:]
        for (source, receipt) in returned where receipt.stillMatches(source) { stamps[source] = receipt }
        if !committed { try saveRollback(stamps, in: &record) }
        var rollbacks: [Move] = []
        for move in record.moves {
            if !committed, let source = Identity(at: move.source), move.identity.isSameFile(as: source) {
                if let target = Identity(at: move.destination), source.isSameFile(as: target) { throw recoveryError() }
                continue
            }
            guard let target = Identity(at: move.destination), move.identity.isSameFile(as: target),
                  record.movedReceipts == nil || record.movedReceipts?[move.source]?.matchesSnapshot(target) == true,
                  RawFileSafety.pathStatus(move.source) == .vacant else { throw recoveryError() }
            if !committed {
                rollbacks.append(Move(source: move.destination, destination: move.source, identity: target))
            }
        }
        do {
            try RawFileSafety.moveTogether(rollbacks) { count in
                let move = rollbacks[count - 1]
                guard let current = Identity(at: move.destination), move.identity.isSameFile(as: current)
                else { throw recoveryError() }
                stamps[move.destination] = current
                try saveRollback(stamps, in: &record)
            }
        } catch let failure as RawFileSafety.MoveError {
            // If a later return failed, moveTogether put earlier files back at the
            // restore target. Only its confirmed renames can replace those receipts.
            if !failure.rolledBack.isEmpty {
                for move in rollbacks {
                    guard let receipt = failure.rolledBack[move.source] else { continue }
                    record.movedReceipts?[move.destination] = receipt
                    record.rollbackReceipts?[move.destination] = nil
                }
                try write(record)
            }
            throw failure
        }
        for move in record.moves {
            let path = committed ? move.destination : move.source
            guard let current = Identity(at: path), move.identity.isSameFile(as: current) else { throw recoveryError() }
            // A file that never moved may have been edited during the interruption.
            // Its current ctime cannot replace the user's original receipt.
            if committed { stamps[move.source] = current }
        }
        try TrashLedger.reconcileRestore(originals: record.originals, sources: record.moves.map(\.source),
                                         identities: stamps, originalVolumeUUIDs: record.originalVolumeUUIDs ?? [:],
                                         committed: committed, recovering: recovering, originalMoves: record.moves,
                                         ledgerMembers: record.ledgerMembers, legacyReceipts: record.legacyReceipts)
        try FileManager.default.removeItem(at: fileURL)
        return stamps
    }

    // Ledger replacement can fail after the files are already back in Trash. A
    // second recovery must replay the first receipt, never sample a new version.
    private static func saveRollback(_ stamps: [URL: Identity], in record: inout Record) throws {
        guard !stamps.isEmpty, record.rollbackReceipts != stamps else { return }
        record.rollbackReceipts = stamps
        try write(record)
    }

    static func recoveryError(_ cause: Error? = nil) -> Error {
        let message = RawFileSafety.unverifiedMessage + "\n" + fileURL.path
        return RawFileSafety.safetyError(cause.map { message + "\n" + $0.localizedDescription } ?? message)
    }

    private static func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw recoveryError() }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw recoveryError() }
        return try body()
    }

    private static func write(_ record: Record) throws {
        try JSONEncoder().encode(record).write(to: fileURL, options: .atomic)
        let file = try FileHandle(forWritingTo: fileURL)
        defer { try? file.close() }
        try file.synchronize()
    }

    private static func read() throws -> Record {
        guard Identity(at: fileURL) != nil else { throw recoveryError() }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: fileURL))
        guard !record.moves.isEmpty, record.moves.count == record.originals.count,
              Set(record.moves.map(\.source)).count == record.moves.count,
              record.holding.count == record.moves.count,
              record.prepared.count <= record.moves.count,
              !record.committed || (record.publishedIdentities?.count == record.moves.count
                  && record.prepared.count == record.moves.count
                  && record.publishedDigests?.count == record.moves.count
                  && record.heldIdentities?.count == record.moves.count)
        else { throw recoveryError() }
        let token = record.staging.lastPathComponent
        let prefix = FolderWatcher.tempPrefix
        guard token.hasPrefix(prefix), UUID(uuidString: String(token.dropFirst(prefix.count))) != nil else {
            throw recoveryError()
        }
        for (index, (move, holding)) in zip(record.moves, record.holding).enumerated() {
            guard RawFileSafety.parent(of: record.staging) == RawFileSafety.parent(of: move.destination),
                  holding.source == move.source, holding.identity == move.identity,
                  holding.destination.path == RawFileSafety.parent(of: move.source).appendingPathComponent("\(token)-\(index)").path
            else { throw recoveryError() }
        }
        for (copy, move) in zip(record.prepared, record.moves) {
            guard copy.destination == move.destination,
                  copy.source.path == record.staging.appendingPathComponent(move.destination.lastPathComponent).path
            else { throw recoveryError() }
        }
        return record
    }

    private static func validateTestPaths(_ record: Record) throws {
        if let fixtures = RawPairSelfTest.requestedFixtures,
           !record.paths.allSatisfy({ RawPairSelfTest.contains($0.resolvingSymlinksInPath(), in: fixtures) }) {
            throw recoveryError()
        }
    }

    private static func rollback(_ saved: Record, recovering: Bool, preserveUnsupported: Bool = false,
                                 returned: [URL: Identity] = [:]) throws -> [URL: Identity] {
        var record = saved
        let directory = RawFileSafety.parent(of: record.staging)
        let preserve = preserveUnsupported && record.prepared.isEmpty
            && (try? directory.resourceValues(forKeys: [.volumeSupportsHardLinksKey]).volumeSupportsHardLinks) == false
        guard preserve || record.stagingIdentity?.sharesVolume(withDirectory: directory) == true
        else { throw recoveryError() }
        var sources: [URL: Identity] = [:]
        var restored = record.rollbackReceipts ?? [:]
        for move in record.holding {
            let heldSource = RawFileSafety.pathStatus(move.source) == .vacant
            if heldSource {
                guard let held = Identity(at: move.destination), move.identity.isSameFile(as: held),
                      record.movedReceipts == nil || record.movedReceipts?[move.source]?.matchesSnapshot(held) == true else {
                    throw recoveryError()
                }
                try RawFileSafety.renameExclusively(move.destination, to: move.source)
            }
            guard let current = Identity(at: move.source), move.identity.isSameFile(as: current),
                  RawFileSafety.pathStatus(move.destination) == .vacant else { throw recoveryError() }
            sources[move.source] = current
            if heldSource { restored[move.source] = current }
            else if let receipt = returned[move.source], receipt.matchesSnapshot(current) { restored[move.source] = receipt }
            try saveRollback(restored, in: &record)
        }
        for (copy, move) in zip(record.prepared, record.moves) {
            guard let visible = Identity(at: copy.destination), copy.identity.isSameFile(as: visible) else { continue }
            guard ownsStaging(record), let original = sources[move.source],
                  try RawFileSafety.matchingContents(move.source, copy.destination),
                  original.stillMatches(move.source), visible.stillMatches(copy.destination)
            else { throw recoveryError() }
            try RawFileSafety.renameExclusively(copy.destination, to: copy.source)
        }
        try TrashLedger.reconcileRestore(originals: record.originals, sources: record.moves.map(\.source),
                                         identities: restored, originalVolumeUUIDs: record.originalVolumeUUIDs ?? [:],
                                         committed: false, recovering: recovering, originalMoves: record.moves,
                                         ledgerMembers: record.ledgerMembers, legacyReceipts: record.legacyReceipts)
        if preserve {
            let archive = fileURL.deletingLastPathComponent().appendingPathComponent("raw-restore-preserved-\(UUID().uuidString).json")
            try RawFileSafety.renameExclusively(fileURL, to: archive)
            throw RawFileSafety.safetyError(CocoaError(.featureUnsupported).localizedDescription + "\n" + record.staging.path + "\n" + archive.path)
        }
        try removeStaging(record, allowCopies: true)
        try FileManager.default.removeItem(at: fileURL)
        return restored
    }

    private static func relinkMissingTargets(_ record: inout Record) throws {
        guard var stamps = record.publishedIdentities, let digests = record.publishedDigests else { throw recoveryError() }
        for (index, move) in record.moves.enumerated() {
            let expected = stamps[index]
            if record.sourceCleanupComplete && RawFileSafety.pathExists(record.prepared[index].source) {
                continue
            }
            if expected.stillMatches(move.destination) { continue }
            let status = RawFileSafety.pathStatus(move.destination)
            let backup = record.backup(at: index)
            if record.sourceCleanupComplete && RawFileSafety.pathStatus(backup) == .vacant {
                try verifyDestination(move.destination, identity: expected, digest: digests[index])
                continue
            }
            guard ownsStaging(record), let actual = Identity(at: backup), expected.isSameFile(as: actual),
                  status == .vacant || actual.stillMatches(move.destination),
                  try digest(at: backup) == digests[index], actual.stillMatches(backup)
            else { throw recoveryError() }
            if status == .vacant { try FileManager.default.linkItem(at: backup, to: move.destination) }
            guard let current = Identity(at: backup), expected.isSameFile(as: current),
                  current.stillMatches(move.destination), try digest(at: backup) == digests[index],
                  current.stillMatches(backup), current.stillMatches(move.destination)
            else { throw recoveryError() }
            stamps[index] = current
            record.publishedIdentities = stamps
            try write(record)
        }
    }

    private static func digest(at url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty { hasher.update(data: bytes) }
        return Data(hasher.finalize())
    }

    private static func verifyDestination(_ url: URL, identity: Identity, digest expected: Data) throws {
        if identity.stillMatches(url) { return }
        guard let current = Identity(at: url), identity.isSameFile(as: current),
              try digest(at: url) == expected, current.stillMatches(url) else { throw recoveryError() }
    }

    private static func finishCommit(_ saved: Record) throws {
        var record = saved
        guard let published = record.publishedIdentities, let digests = record.publishedDigests,
              let held = record.heldIdentities else { throw recoveryError() }
        if !record.sourceCleanupComplete {
            let destinationsAreProtected = {
                zip(record.moves, published).enumerated().allSatisfy { index, entry in
                    entry.1.stillMatches(entry.0.destination) && entry.1.stillMatches(record.backup(at: index))
                }
            }
            guard ownsStaging(record), destinationsAreProtected() else { throw recoveryError() }
            for (move, identity) in zip(record.holding, held) {
                guard identity.sharesVolume(withDirectory: RawFileSafety.parent(of: move.destination)) == true
                else { throw recoveryError() }
                if RawFileSafety.pathStatus(move.destination) == .vacant { continue }
                guard destinationsAreProtected(), identity.stillMatches(move.destination) else { throw recoveryError() }
                try FileManager.default.removeItem(at: move.destination)
                RawPairSelfTest.restoreCheckpoint("partial-cleanup", sourceDirectory: RawFileSafety.parent(of: move.source),
                                                  destination: record.moves[0].destination)
            }
            guard destinationsAreProtected() else { throw recoveryError() }
            record.sourceCleanupComplete = true
            try write(record)
        }
        func verifyTargets() throws {
            for (index, move) in record.moves.enumerated() {
                let staged = record.prepared[index].source
                if RawFileSafety.pathExists(staged) {
                    guard ownsStaging(record), RawFileSafety.pathStatus(move.destination) == .vacant
                    else { throw recoveryError() }
                    try verifyDestination(staged, identity: published[index], digest: digests[index])
                } else {
                    try verifyDestination(move.destination, identity: published[index], digest: digests[index])
                }
            }
        }
        try verifyTargets()
        for (index, (move, identity)) in zip(record.moves, published).enumerated() {
            let backup = record.backup(at: index)
            let staged = record.prepared[index].source
            if !RawFileSafety.pathExists(backup) && !RawFileSafety.pathExists(staged) { continue }
            guard ownsStaging(record) else { throw recoveryError() }
            if RawFileSafety.pathStatus(staged) == .vacant {
                guard let copy = Identity(at: backup), identity.isSameFile(as: copy),
                      copy.stillMatches(move.destination) else { throw recoveryError() }
                try RawFileSafety.renameExclusively(move.destination, to: staged)
                guard let actual = Identity(at: staged), identity.isSameFile(as: actual) else {
                    try RawFileSafety.renameExclusively(staged, to: move.destination)
                    throw recoveryError()
                }
            }
            guard RawFileSafety.pathStatus(move.destination) == .vacant else { throw recoveryError() }
            try verifyDestination(staged, identity: identity, digest: digests[index])
            if RawFileSafety.pathExists(backup) {
                guard let copy = Identity(at: backup), identity.isSameFile(as: copy), copy.stillMatches(staged)
                else { throw recoveryError() }
                RawPairSelfTest.restoreCheckpoint("before-backup-removal", destination: move.destination)
                try FileManager.default.removeItem(at: backup)
                RawPairSelfTest.restoreCheckpoint("retiring-target")
            }
            try RawFileSafety.renameExclusively(staged, to: move.destination)
            RawPairSelfTest.restoreCheckpoint("finished-source-cleanup")
        }
        try verifyTargets()
        try removeStaging(record, allowCopies: false)
        try TrashLedger.reconcileRestore(originals: record.originals, sources: record.moves.map(\.source),
                                         identities: Dictionary(uniqueKeysWithValues: record.moves.map { ($0.source, $0.identity) }),
                                         committed: true, recovering: true, ledgerMembers: record.ledgerMembers)
        try FileManager.default.removeItem(at: fileURL)
    }

    private static func ownsStaging(_ record: Record) -> Bool {
        guard let expected = record.stagingIdentity, let actual = Identity(at: record.staging, directory: true)
        else { return false }
        return expected.isSameFile(as: actual)
    }

    private static func removeStaging(_ record: Record, allowCopies: Bool) throws {
        if RawFileSafety.pathStatus(record.staging) == .vacant { return }
        guard ownsStaging(record) else { throw recoveryError() }
        if allowCopies {
            for (index, move) in record.moves.enumerated() {
                let copy = record.staging.appendingPathComponent(move.destination.lastPathComponent)
                let expected = record.prepared.indices.contains(index) ? record.prepared[index].identity : nil
                for path in [copy, record.backup(at: index)] where RawFileSafety.pathStatus(path) != .vacant {
                    guard let current = Identity(at: path), let expected, expected.isSameFile(as: current),
                          let original = Identity(at: move.source), move.identity.isSameFile(as: original),
                          try RawFileSafety.matchingContents(move.source, path),
                          original.stillMatches(move.source), current.stillMatches(path)
                    else { throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage + "\n" + path.path + "\n" + fileURL.path) }
                    try FileManager.default.removeItem(at: path)
                }
            }
        }
        guard rmdir(record.staging.path) == 0 else { throw recoveryError() }
    }
}
