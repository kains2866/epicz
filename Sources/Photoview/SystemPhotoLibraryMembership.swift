import Foundation
import Photos

struct LibraryMembershipCapabilities: OptionSet {
    let rawValue: Int
    static let add = Self(rawValue: 1 << 0)
    static let remove = Self(rawValue: 1 << 1)
}

enum LibraryMembershipAction: Equatable {
    case add, remove

    var capability: LibraryMembershipCapabilities { self == .add ? .add : .remove }
    var inverse: Self { self == .add ? .remove : .add }
}

struct LibraryMembershipIntent {
    let action: LibraryMembershipAction
    let target: LibraryAlbum
    let sourceAlbumID: String?
    let selection: [LibraryImageItem]
}

struct LibraryMembershipState {
    let targetPath: String
    let capabilities: LibraryMembershipCapabilities
    let assets: [LibraryImageItem]
    let targetMembers: Set<String>
    let sourceContainsSelection: Bool
}

enum LibraryMembershipError: Error, Equatable {
    case permission, unavailable, stale, unchanged, transaction
}

struct LibraryMembershipReversal {
    let intent: LibraryMembershipIntent
    let revision: UUID
    let isCurrent: () -> Bool
}

struct LibraryMembershipPlan {
    let intent: LibraryMembershipIntent
    let delta: [LibraryImageItem]
    let albumRevision: UUID?
    let reversing: LibraryMembershipReversal?

    init(intent: LibraryMembershipIntent, state: LibraryMembershipState, albumRevision: UUID? = nil,
         reversing: LibraryMembershipReversal? = nil) throws {
        guard state.capabilities.contains(intent.action.capability) else { throw LibraryMembershipError.unavailable }
        guard state.targetPath == intent.target.title, state.assets == intent.selection, state.sourceContainsSelection,
              Set(intent.selection.map(\.id)).count == intent.selection.count else { throw LibraryMembershipError.stale }
        let delta = intent.selection.filter { state.targetMembers.contains($0.id) == (intent.action == .remove) }
        guard reversing == nil || delta == intent.selection else { throw LibraryMembershipError.stale }
        guard !delta.isEmpty else { throw LibraryMembershipError.unchanged }
        self.intent = intent
        self.delta = delta
        self.albumRevision = albumRevision
        self.reversing = reversing
    }

    func validate(_ state: LibraryMembershipState) throws {
        do {
            let current = try Self(intent: intent, state: state)
            guard current.delta == delta else { throw LibraryMembershipError.stale }
        } catch LibraryMembershipError.unchanged {
            throw LibraryMembershipError.stale
        }
    }

    var reversal: LibraryMembershipIntent {
        LibraryMembershipIntent(action: intent.action.inverse, target: intent.target, sourceAlbumID: nil, selection: delta)
    }
}

protocol LibraryMembershipAccess {
    func inspect(_ intent: LibraryMembershipIntent) throws -> LibraryMembershipState
    // A successful write may return without a reversal when Photos cannot confirm its precise delta.
    func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool) throws -> (() -> Bool)?
}

/// One queue serializes preparation and commits across windows of the same library.
final class SystemPhotoLibraryMembership {
    static let shared = SystemPhotoLibraryMembership(access: PhotoKitMembershipAccess())
    static let didChange = Notification.Name("SystemPhotoLibraryMembership.didChange")

    private let access: LibraryMembershipAccess
    private let queue = DispatchQueue(label: "SystemPhotoLibraryMembership", qos: .userInitiated)
    private var albumRevisions: [String: UUID] = [:]

    init(access: LibraryMembershipAccess) { self.access = access }

    func prepare(_ intent: LibraryMembershipIntent, reversing: LibraryMembershipReversal?,
                 completion: @escaping (Result<LibraryMembershipPlan, Error>) -> Void) {
        queue.async { [self] in
            let result = Result {
                let revision = albumRevisions[intent.target.id]
                if let reversing, revision != reversing.revision || !reversing.isCurrent() { throw LibraryMembershipError.stale }
                return try LibraryMembershipPlan(intent: intent, state: access.inspect(intent), albumRevision: revision,
                                                 reversing: reversing)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool,
                completion: @escaping (Result<LibraryMembershipReversal?, Error>) -> Void) {
        SystemPhotoLibraryEditing.writes.enter()
        queue.async { [self] in
            let result = Result { () throws -> LibraryMembershipReversal? in
                let albumID = plan.intent.target.id
                let current = { whileCurrent() && (plan.reversing?.isCurrent() ?? true) }
                guard current(), albumRevisions[albumID] == plan.albumRevision else { throw LibraryMembershipError.stale }
                try plan.validate(access.inspect(plan.intent))
                let verified = try access.commit(plan, whileCurrent: current)
                let revision = UUID()
                albumRevisions[albumID] = revision
                guard plan.reversing == nil, let verified else { return nil }
                return LibraryMembershipReversal(intent: plan.reversal, revision: revision, isCurrent: verified)
            }
            DispatchQueue.main.async {
                defer { SystemPhotoLibraryEditing.writes.leave() }
                completion(result)
                if case .success = result {
                    NotificationCenter.default.post(name: Self.didChange, object: self,
                                                    userInfo: ["albumID": plan.intent.target.id])
                }
            }
        }
    }

    static func canEditMembership(_ status: PHAuthorizationStatus) -> Bool { status == .authorized }

    static func capabilities(for collection: PHAssetCollection) -> LibraryMembershipCapabilities {
        capabilities(type: collection.assetCollectionType, subtype: collection.assetCollectionSubtype) { operation in
            collection.canPerform(operation)
        }
    }

    static func capabilities(type: PHAssetCollectionType, subtype: PHAssetCollectionSubtype,
                             allows: (PHCollectionEditOperation) -> Bool) -> LibraryMembershipCapabilities {
        guard type == .album, subtype == .albumRegular else { return [] }
        let add: LibraryMembershipCapabilities = allows(.addContent) ? .add : []
        let remove: LibraryMembershipCapabilities = allows(.removeContent) ? .remove : []
        return add.union(remove)
    }
}

private final class AlbumMembershipRevision: NSObject {
    let members: PHFetchResult<PHAsset>
    private let lock = NSLock()
    private var valid = true

    init(_ members: PHFetchResult<PHAsset>) { self.members = members }

    func isCurrent() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return valid
    }

    func receive(_ change: PHChange) {
        guard let details = change.changeDetails(for: members),
              !details.hasIncrementalChanges || !details.insertedObjects.isEmpty || !details.removedObjects.isEmpty else { return }
        lock.lock()
        valid = false
        lock.unlock()
    }
}

// Photos retains its observer. The undo receipt owns the registration separately
// so dropping the receipt also unregisters the observer, even on a failed verification.
private final class MembershipObservation {
    private final class Observer: NSObject, PHPhotoLibraryChangeObserver {
        private let lock = NSLock()
        private var pending = [PHChange]()
        private var revision: AlbumMembershipRevision?
        private static let limit = 32

        func photoLibraryDidChange(_ change: PHChange) {
            let current = lock.withLock {
                if revision == nil, pending.count < Self.limit { pending.append(change) }
                return revision
            }
            current?.receive(change)
        }

        func watch(_ revision: AlbumMembershipRevision) -> Bool {
            let changes = lock.withLock {
                self.revision = revision
                defer { pending.removeAll() }
                return pending
            }
            guard changes.count < Self.limit else { return false }
            changes.forEach(revision.receive)
            return revision.isCurrent()
        }
    }

    private let observer = Observer()
    private let library = PHPhotoLibrary.shared()
    init() { library.register(observer) }
    deinit { library.unregisterChangeObserver(observer) }

    func receipt(for revision: AlbumMembershipRevision) -> (() -> Bool)? {
        guard observer.watch(revision) else { return nil }
        return { [self] in withExtendedLifetime(self) { revision.isCurrent() } }
    }
}

private final class PhotoKitMembershipAccess: NSObject, LibraryMembershipAccess {

    private struct Resolved {
        let state: LibraryMembershipState
        let target: PHAssetCollection
        let members: PHFetchResult<PHAsset>
        let assets: [String: PHAsset]
    }

    func inspect(_ intent: LibraryMembershipIntent) throws -> LibraryMembershipState { try resolve(intent).state }

    func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool) throws -> (() -> Bool)? {
        try checkPermission()
        let library = PHPhotoLibrary.shared()
        var validation = Result<PHFetchResult<PHAsset>, Error>.failure(LibraryMembershipError.transaction)
        do {
            try library.performChangesAndWait { [self] in
                validation = Result {
                    guard whileCurrent() else { throw LibraryMembershipError.stale }
                    let resolved = try resolve(plan.intent)
                    try plan.validate(resolved.state)
                    let assets = plan.delta.compactMap { resolved.assets[$0.id] }
                    guard assets.count == plan.delta.count, whileCurrent() else { throw LibraryMembershipError.stale }
                    try checkPermission()
                    guard let request = PHAssetCollectionChangeRequest(for: resolved.target, assets: resolved.members) else {
                        throw LibraryMembershipError.unavailable
                    }
                    switch plan.intent.action {
                    case .add: request.addAssets(assets as NSArray)
                    case .remove: request.removeAssets(assets as NSArray)
                    }
                    return resolved.members
                }
            }
        } catch {
            try checkPermission()
            _ = try validation.get()
            throw LibraryMembershipError.transaction
        }
        let before = try validation.get()
        guard plan.reversing == nil else { return nil }
        return verifyReversal(for: plan, before: before)
    }

    private func verifyReversal(for plan: LibraryMembershipPlan, before: PHFetchResult<PHAsset>) -> (() -> Bool)? {
        // Buffer notifications while taking and verifying the snapshot so the new watcher sees the full interval.
        let observation = MembershipObservation()
        guard let after = try? resolve(plan.reversal) else { return nil }
        let difference = PHFetchResultChangeDetails(from: before, to: after.members, changedObjects: [])
        let changed = plan.intent.action == .add ? difference.insertedObjects : difference.removedObjects
        let unexpected = plan.intent.action == .add ? difference.removedObjects : difference.insertedObjects
        guard difference.hasIncrementalChanges, unexpected.isEmpty,
              Set(changed.map(\.localIdentifier)) == Set(plan.delta.map(\.id)),
              after.state.targetPath == plan.intent.target.title, after.state.assets == plan.delta else { return nil }

        return observation.receipt(for: AlbumMembershipRevision(after.members))
    }

    private func checkPermission() throws {
        // Limited and add-only authorization do not grant editing access to user albums.
        guard SystemPhotoLibraryMembership.canEditMembership(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else {
            throw LibraryMembershipError.permission
        }
    }

    private func resolve(_ intent: LibraryMembershipIntent) throws -> Resolved {
        try checkPermission()
        guard collection(intent.target.id) != nil else { throw LibraryMembershipError.unavailable }
        let (target, path) = try targetAlbum(intent.target)
        let capabilities = SystemPhotoLibraryMembership.capabilities(for: target)
        guard capabilities.contains(intent.action.capability) else { throw LibraryMembershipError.unavailable }

        let ids = intent.selection.map(\.id)
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        var assets: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            if !asset.isHidden { assets[asset.localIdentifier] = asset }
        }
        let selected = ids.compactMap { assets[$0] }
        let versions = selected.map(LibraryImageItem.init(asset:))
        // Retain the unfiltered album fetch for Photos to track membership positions, including hidden or other media.
        let memberOptions = PHFetchOptions()
        memberOptions.includeHiddenAssets = true
        let members = PHAsset.fetchAssets(in: target, options: memberOptions)
        let contained = Set(selected.filter { members.index(of: $0) != NSNotFound }.map(\.localIdentifier))
        let inSource: Bool
        if let sourceID = intent.sourceAlbumID {
            guard let source = collection(sourceID) else { throw LibraryMembershipError.stale }
            let sourceMembers = sourceID == intent.target.id ? members : PHAsset.fetchAssets(in: source, options: memberOptions)
            inSource = selected.allSatisfy { sourceMembers.index(of: $0) != NSNotFound }
        } else {
            inSource = true
        }
        let state = LibraryMembershipState(targetPath: path, capabilities: capabilities, assets: versions, targetMembers: contained,
                                           sourceContainsSelection: inSource)
        return Resolved(state: state, target: target, members: members, assets: assets)
    }

    private func targetAlbum(_ expected: LibraryAlbum) throws -> (PHAssetCollection, String) {
        var collections = PHCollection.fetchTopLevelUserCollections(with: nil)
        var names: [String] = []
        func find(_ id: String) -> PHCollection? {
            for index in 0..<collections.count {
                let collection = collections.object(at: index)
                if collection.localIdentifier == id { return collection }
            }
            return nil
        }
        for parentID in expected.parentIDs {
            guard let parent = find(parentID) as? PHCollectionList else { throw LibraryMembershipError.stale }
            names.append(parent.localizedTitle ?? parentID)
            collections = PHCollection.fetchCollections(in: parent, options: nil)
        }
        guard let album = find(expected.id) as? PHAssetCollection else { throw LibraryMembershipError.stale }
        names.append(album.localizedTitle ?? expected.id)
        return (album, names.joined(separator: " / "))
    }

    private func collection(_ id: String) -> PHAssetCollection? {
        let result = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        return result?.localIdentifier == id ? result : nil
    }
}
