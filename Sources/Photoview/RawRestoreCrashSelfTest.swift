#if DEBUG
import AppKit
import Darwin

extension RawPairSelfTest {
    private static let restoreChild = "--rawpair-restore-child"
    private static let restoreNames = ["case.jpg", "case.nef", "case.xmp"]
    private static var restoreMode: String?

    static func runRestoreChildIfRequested() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: restoreChild) else { return }
        guard let root = requestedFixtures, arguments.count == index + 4 else { exit(2) }
        let source = canonical(arguments[index + 2])
        let destination = canonical(arguments[index + 3])
        guard source != destination, contains(source, in: root), contains(destination, in: root) else { exit(2) }
        restoreMode = arguments[index + 1]
        if restoreMode == "trash-ledger" {
            let photo = source.appendingPathComponent(restoreNames[0])
            Trash.trash([photo]) { outcome in
                guard outcome.moved[photo] != nil else { exit(3) }
                TrashLedger.save(.init(moved: outcome.moved, photo: photo, trashedIdentities: outcome.trashedIdentities,
                                       originalVolumeUUIDs: outcome.originalVolumeUUIDs))
                exit(0)
            }
            dispatchMain()
        }
        if restoreMode == "retry-ledger" || restoreMode == "retry-original" {
            guard let record = TrashLedger.load() else { exit(3) }
            let result = Trash.restore(record.moved, identities: record.trashedIdentities,
                                       originalVolumeUUIDs: record.originalVolumeUUIDs,
                                       rollbackIdentities: record.rollbackIdentities,
                                       to: restoreMode == "retry-original" ? nil : destination)
            if let reason = result.blockedReason { fputs("\(reason)\n", stderr) }
            guard result.restored == Set(record.moved.keys), result.blockedReason == nil else { exit(4) }
            TrashLedger.save(nil)
            exit(0)
        }
        if restoreMode == "recover" || restoreMode == "recover-missing" {
            do {
                try RawRestoreJournal.recoverPending(restoreMissingTargets: restoreMode == "recover-missing")
                exit(0)
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(4)
            }
        }
        let pairs = Dictionary(uniqueKeysWithValues: restoreNames.map { name in
            let nested = restoreMode == "stamped-same-second" && name == restoreNames[1]
            return (destination.appendingPathComponent(name), source.appendingPathComponent(nested ? "nested/\(name)" : name))
        })
        if restoreMode == "try-selection" {
            let result = Trash.restore(pairs, identities: nil)
            if let reason = result.blockedReason { fputs("\(reason)\n", stderr) }
            exit(result.restored == Set(pairs.keys) ? 0 : 4)
        }
        let stamped = restoreMode?.hasPrefix("stamped-") == true
        if stamped { restoreMode = String(arguments[index + 1].dropFirst("stamped-".count)) }
        let record = ViewerViewController.TrashRecord(moved: pairs, photo: nil,
            trashedIdentities: stamped ? pairs.compactMapValues { RawFileSafety.FileIdentity(at: $0) } : nil)
        if restoreMode == "unrelated-ledger" {
            // Cleanup is undoing a newer deletion at the same original paths.
            // The main window's previous receipt must survive the interruption intact.
            let other = source.appendingPathComponent("earlier.jpg")
            let original = destination.appendingPathComponent(restoreNames[0])
            do { try Data("earlier".utf8).write(to: other, options: .withoutOverwriting) }
            catch { exit(3) }
            TrashLedger.save(.init(moved: [original: other], photo: original))
        } else { TrashLedger.save(record) }
        let result = Trash.restore(pairs, identities: record.trashedIdentities)
        if let reason = result.blockedReason { fputs("\(reason)\n", stderr) }
        let pending = pairs.filter { !result.restored.contains($0.key) }
        TrashLedger.save(pending.isEmpty ? nil : ViewerViewController.TrashRecord(moved: pending, photo: nil))
        exit(0)
    }

    static func restoreCheckpoint(_ phase: String, sourceDirectory: URL? = nil, destination: URL? = nil) {
        if restoreMode == "last-link-race", phase == "before-backup-removal", let destination {
            if unlink(destination.path) != 0 && errno != ENOENT { exit(3) }
        }
        if restoreMode == phase || (["holding-conflict", "ledger-conflict", "unrelated-ledger"].contains(restoreMode) && phase == "partial-holding")
            || (restoreMode == "final-target-moved" && phase == "finished-source-cleanup") {
            kill(getpid(), SIGKILL)
        }
        if restoreMode == "cleanup-failure", phase == "partial-cleanup", let sourceDirectory {
            guard chmod(sourceDirectory.path, 0o500) == 0 else { exit(3) }
        }
        if (restoreMode == "missing-target" && phase == "committed"
            || restoreMode == "missing-target-after-cleanup" && phase == "partial-cleanup"), let destination {
            guard unlink(destination.path) == 0 else { exit(3) }
        }
    }

    static func testInterruptedRestore(in fixtures: URL, volume: URL, check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        for phase in ["partial-holding", "holding-conflict", "ledger-conflict", "unrelated-ledger", "before-copy", "unrecorded-copy", "mid-copy", "partial-publish",
                      "committed", "partial-cleanup", "finished-source-cleanup", "final-target-moved",
                      "cleanup-failure", "missing-target", "missing-target-after-cleanup", "retiring-target", "last-link-race"] {
            let caseID = UUID().uuidString
            let source = fixtures.appendingPathComponent(caseID, isDirectory: true)
            let destination = volume.appendingPathComponent(caseID, isDirectory: true)
            try fm.createDirectory(at: source, withIntermediateDirectories: false)
            try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            for name in restoreNames { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
            func child(_ mode: String) throws -> Process {
                let process = Process()
                process.executableURL = executable
                process.arguments = ["--rawpairtest", fixtures.path, restoreChild, mode, source.path, destination.path]
                try process.run()
                process.waitUntilExit()
                return process
            }
            let interrupted = try child(phase)
            let missingTarget = phase.hasPrefix("missing-target")
            let expectsCommit = ["committed", "partial-cleanup", "finished-source-cleanup", "final-target-moved",
                                 "retiring-target", "last-link-race", "cleanup-failure"].contains(phase) || missingTarget
            let injectError = phase == "cleanup-failure" || missingTarget
            check(injectError || phase == "last-link-race" ? interrupted.terminationStatus == 0
                  : interrupted.terminationReason == .uncaughtSignal && interrupted.terminationStatus == SIGKILL,
                  "restore child reached \(phase)")
            if injectError {
                check(RawRestoreJournal.hasPending && TrashLedger.load()?.moved.count == restoreNames.count,
                      "cleanup failure retains both the journal and the complete undo record for \(phase)")
                if phase == "missing-target-after-cleanup" { TrashLedger.save(nil) }
            }
            if phase == "cleanup-failure" { _ = chmod(source.path, 0o700) }
            if phase == "holding-conflict" {
                let original = source.appendingPathComponent(restoreNames[0])
                let unrelated = Data("replacement that must survive".utf8)
                try unrelated.write(to: original, options: .withoutOverwriting)
                let collision = try child("recover")
                let held = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                check(collision.terminationStatus == 4 && RawRestoreJournal.hasPending
                      && (try? Data(contentsOf: original)) == unrelated
                      && held.contains { (try? Data(contentsOf: $0)) == Data(restoreNames[0].utf8) },
                      "recovery leaves an unrelated file and its held original untouched when the Trash pathname is occupied")
                try fm.moveItem(at: original, to: fixtures.appendingPathComponent(UUID().uuidString))
            }
            if phase == "unrelated-ledger" {
                let saved = try Data(contentsOf: TrashLedger.fileURL)
                let restarted = try child("recover")
                check(restarted.terminationStatus == 0 && !RawRestoreJournal.hasPending &&
                      (try? Data(contentsOf: TrashLedger.fileURL)) == saved &&
                      (try? fm.contentsOfDirectory(atPath: destination.path).isEmpty) == true && restoreNames.allSatisfy {
                    (try? Data(contentsOf: source.appendingPathComponent($0))) == Data($0.utf8)
                }, "interrupted cleanup rolls back without merging the group into an unrelated ledger")
                continue
            }
            if phase == "ledger-conflict" {
                let original = destination.appendingPathComponent(restoreNames[0])
                let unrelated = source.appendingPathComponent("unrelated.jpg")
                try Data("different deletion".utf8).write(to: unrelated, options: .withoutOverwriting)
                TrashLedger.save(.init(moved: [original: unrelated], photo: nil))
                let collision = try child("recover")
                check(collision.terminationStatus == 4 && RawRestoreJournal.hasPending
                      && TrashLedger.load()?.moved[original] == unrelated,
                      "conflicting undo record survives rollback and leaves the journal retryable")
                try fm.moveItem(at: unrelated, to: fixtures.appendingPathComponent(UUID().uuidString))
                TrashLedger.save(nil)
            }
            if phase == "unrecorded-copy" {
                let staging = try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)[0]
                let partial = staging.appendingPathComponent(restoreNames[0])
                let payload = Data("incomplete copy of unknown ownership".utf8)
                try payload.write(to: partial)
                let recovery = try child("recover")
                check(recovery.terminationStatus == 4 && RawRestoreJournal.hasPending
                      && (try? Data(contentsOf: partial)) == payload
                      && TrashLedger.load()?.moved.count == restoreNames.count && restoreNames.allSatisfy {
                          (try? Data(contentsOf: source.appendingPathComponent($0))) == Data($0.utf8)
                      }, "unrecorded partial copy is preserved with the journal after every original returns to Trash")
                try fm.moveItem(at: partial, to: volume.appendingPathComponent(UUID().uuidString))
            }
            if phase == "mid-copy" {
                let staging = try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)[0]
                let copy = staging.appendingPathComponent(restoreNames[0])
                let saved = volume.appendingPathComponent(UUID().uuidString)
                let replacement = Data("different staging file".utf8)
                try fm.moveItem(at: copy, to: saved)
                try replacement.write(to: copy, options: .withoutOverwriting)
                let collision = try child("recover")
                check(collision.terminationStatus == 4 && RawRestoreJournal.hasPending
                      && (try? Data(contentsOf: copy)) == replacement,
                      "rollback preserves a replacement inside the staging directory")
                if fm.fileExists(atPath: copy.path) {
                    try fm.moveItem(at: copy, to: volume.appendingPathComponent(UUID().uuidString))
                    try fm.moveItem(at: saved, to: copy)
                }
            }
            if phase == "final-target-moved" {
                let target = destination.appendingPathComponent(restoreNames[0])
                let elsewhere = volume.appendingPathComponent(UUID().uuidString)
                try fm.moveItem(at: target, to: elsewhere)
                let retry = try child("recover-missing")
                check(retry.terminationStatus == 4 && RawRestoreJournal.hasPending
                      && (try? Data(contentsOf: elsewhere)) == Data(restoreNames[0].utf8),
                      "missing target after its backup retires preserves the journal and surviving backups")
                try fm.moveItem(at: elsewhere, to: target)
            }
            if phase == "retiring-target" {
                let target = destination.appendingPathComponent(restoreNames[0])
                if RawFileSafety.pathStatus(target) == .vacant {
                    let unrelated = Data("unrelated final target".utf8)
                    try unrelated.write(to: target, options: .withoutOverwriting)
                    let retry = try child("recover-missing")
                    check(retry.terminationStatus == 4 && RawRestoreJournal.hasPending
                          && (try? Data(contentsOf: target)) == unrelated,
                          "final publication preserves a new occupant and retains its staged original")
                    try fm.moveItem(at: target, to: volume.appendingPathComponent(UUID().uuidString))
                } else {
                    check(false, "interrupted final publication retains a protected original for exclusive retry")
                }
            }
            let restarted = try child("recover")
            if missingTarget {
                let held = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                let enumerator = fm.enumerator(at: destination, includingPropertiesForKeys: [.isRegularFileKey])
                let copies = enumerator?.allObjects.compactMap { $0 as? URL }.filter {
                    (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                } ?? []
                let payloads = try Set((held + copies).map { try Data(contentsOf: $0) })
                check(restarted.terminationStatus == 4 && RawRestoreJournal.hasPending && payloads == Set(restoreNames.map { Data($0.utf8) })
                      && held.count == (phase == "missing-target" ? 3 : 2),
                      "missing target after \(phase) blocks cleanup and leaves a recoverable copy of every member")
                let repaired = try child("recover-missing")
                check(repaired.terminationStatus == 0 && !RawRestoreJournal.hasPending && restoreNames.allSatisfy {
                    (try? Data(contentsOf: destination.appendingPathComponent($0))) == Data($0.utf8)
                } && (try? fm.contentsOfDirectory(atPath: source.path).isEmpty) == true,
                      "explicit retry restores the missing target from its verified backup after \(phase)")
                continue
            }
            let survivors = expectsCommit ? destination : source
            let emptied = expectsCommit ? source : destination
            let remaining = try fm.contentsOfDirectory(atPath: emptied.path)
            check(restarted.terminationStatus == 0 && !RawRestoreJournal.hasPending && remaining.isEmpty && restoreNames.allSatisfy {
                (try? Data(contentsOf: survivors.appendingPathComponent($0))) == Data($0.utf8)
            } && (expectsCommit ? TrashLedger.load() == nil : TrashLedger.load()?.moved.count == restoreNames.count),
                  "restarted child reconciles files and ledger after \(phase)")
        }
        TrashLedger.save(nil)
    }

    static func testInterruptedDirectRestore(in fixtures: URL, check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let source = fixtures.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = fixtures.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for dir in [source, destination] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        for name in restoreNames { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
        func child(_ mode: String) throws -> Process {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--rawpairtest", fixtures.path, restoreChild, mode, source.path, destination.path]
            try process.run()
            process.waitUntilExit()
            return process
        }
        let interrupted = try child("stamped-same-first")
        guard interrupted.terminationReason == .uncaughtSignal, interrupted.terminationStatus == SIGKILL,
              RawRestoreJournal.hasPending else { throw CocoaError(.fileWriteUnknown) }
        let unmoved = source.appendingPathComponent(restoreNames[1])
        let handle = try FileHandle(forWritingTo: unmoved)
        let changed = Data("in-place edit after interruption".utf8)
        try handle.write(contentsOf: changed)
        try handle.close()
        let recovery = try child("recover")
        check(recovery.terminationStatus == 0 && !RawRestoreJournal.hasPending, "direct recovery rolls back the interrupted move")
        let retry = try child("retry-original")
        check(retry.terminationStatus == 4 && (try? Data(contentsOf: unmoved)) == changed &&
              restoreNames.allSatisfy { RawFileSafety.pathExists(source.appendingPathComponent($0)) },
              "journal recovery cannot certify a modified member that never moved")
        try TrashLedger.persist(nil)
    }
}
#endif
