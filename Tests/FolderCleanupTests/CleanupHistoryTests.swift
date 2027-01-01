import AppKit
import AVFoundation
import Photos
import XCTest
@testable import Flipic

final class CleanupHistoryTests: XCTestCase {
    @MainActor func testDeniedLibraryPropertyWriteHoldsQuitThroughCompletion() async {
        let access = Library()
        access.status = .denied
        let source = SystemPhotoLibrarySource(access: access)
        let writes = SystemPhotoLibraryEditing.writes
        let item = LibraryImageItem(id: "fixture", pixelSize: .zero, modificationDate: nil)
        let accepted = await withCheckedContinuation { continuation in
            source.setFavorites(true, items: [item]) { success in
                XCTAssertEqual(writes.wait(timeout: .now()), .timedOut)
                continuation.resume(returning: success)
            }
            XCTAssertEqual(writes.wait(timeout: .now()), .timedOut)
        }
        XCTAssertFalse(accepted)
        XCTAssertEqual(writes.wait(timeout: .now()), .success)
    }

    // Like PHPersistentChangeToken, NSUUID is a securely archived value object.
    private struct Change {
        let token: NSUUID
        var inserted: Set<String> = []
        var updated: Set<String> = []
        var deleted: Set<String> = []
        var unavailable = false
    }

    private final class Library: PhotoKitAccess, @unchecked Sendable {
        var status: PHAuthorizationStatus = .authorized
        var changeDuringFetch = false
        var identifier: String? = "library"
        let start = NSUUID()
        var head = NSUUID()
        var changes = [Change]()

        func snapshot(_ sort: LibrarySortOrder = .init()) -> CleanupHistory? {
            CleanupHistory.allPhotos(sort: sort, authorizedIdentifier: { self.identifier }, currentToken: { self.head },
                fetch: { previous in
                    XCTAssertFalse(Thread.isMainThread)
                    guard previous == self.start else { throw CocoaError(.fileReadUnknown) }
                    return self.changes
                }, details: { change in
                    guard !change.unavailable else { throw CocoaError(.fileReadCorruptFile) }
                    return (change.token, change.inserted, change.updated, change.deleted)
                })
        }

        func checkpoint() throws -> Data {
            try NSKeyedArchiver.archivedData(withRootObject: start, requiringSecureCoding: true)
        }

        func cleanupHistory(sort: LibrarySortOrder) -> CleanupHistory? {
            XCTAssertFalse(Thread.isMainThread)
            return snapshot(sort)
        }

        private final class Album: PHAssetCollection, @unchecked Sendable {
            override var localIdentifier: String { "album" }
            override var localizedTitle: String? { "Album" }
            override var assetCollectionType: PHAssetCollectionType { .smartAlbum }
            override var assetCollectionSubtype: PHAssetCollectionSubtype { .smartAlbumUserLibrary }
        }
        private final class Collections: PHFetchResult<PHCollection>, @unchecked Sendable {
            override var count: Int { 1 }
            override func object(at index: Int) -> PHCollection { Album() }
        }
        private final class Assets: PHFetchResult<PHAsset>, @unchecked Sendable {
            override var count: Int { 0 }
        }
        func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> { Collections() }
        func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> {
            if changeDuringFetch { head = NSUUID() }
            return Assets()
        }
        func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) { preconditionFailure() }
        func originalFilename(for asset: PHAsset) -> String? { preconditionFailure() }
        func originalSize(for asset: PHAsset) -> CGSize? { preconditionFailure() }
        func asset(id: String) -> PHAsset? { preconditionFailure() }
        func assets(ids: [String]) -> PHFetchResult<PHAsset> { preconditionFailure() }
        func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                     result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 { preconditionFailure() }
        func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                              result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 { preconditionFailure() }
        func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                          result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 { preconditionFailure() }
        func cancel(_ id: Int32) { preconditionFailure() }
        func register(_ observer: PHPhotoLibraryChangeObserver) { preconditionFailure() }
        func unregister(_ observer: PHPhotoLibraryChangeObserver) { preconditionFailure() }
        func transact(_ changes: @escaping () throws -> Void) throws { preconditionFailure() }
    }

    @MainActor func testOnlyStableAuthorizedAllPhotosFetchPublishesHistory() async throws {
        let library = Library()
        let source = SystemPhotoLibrarySource(access: library)
        let sort = LibrarySortOrder(key: .modificationDate, reversed: true)
        func load(_ album: String? = nil) async -> LibraryAssets {
            await withCheckedContinuation { continuation in
                source.load(albumID: album, sort: sort) { _, assets in continuation.resume(returning: assets) }
            }
        }
        let all = await load()
        let history = try XCTUnwrap(all.cleanupHistory)
        XCTAssertEqual(history.scope, library.snapshot(sort)?.scope)
        let picks = try XCTUnwrap(LibraryFilteredAssets(base: all, filter: .init(picksOnly: true), state: .init()))
        XCTAssertNil(picks.cleanupHistory)
        XCTAssertNil(picks.cleanupReloadScope)
        let album = await load("album")
        XCTAssertNil(album.cleanupHistory)
        XCTAssertNil(album.cleanupReloadScope)
        library.status = .limited
        let limited = await load()
        XCTAssertNil(limited.cleanupHistory)
        XCTAssertNil(limited.cleanupReloadScope)
        library.status = .authorized
        library.changeDuringFetch = true
        let raced = await load()
        XCTAssertNil(raced.cleanupHistory)
        XCTAssertEqual(raced.cleanupReloadScope?.scope, history.scope)
        XCTAssertEqual(raced.cleanupReloadScope?.libraryIdentifier, history.libraryIdentifier)
        library.changeDuringFetch = false
        let retried = await load()
        XCTAssertTrue(retried.cleanupHistory?.isCurrent() == true, "A raced fetch must not poison the next All Photos load")
    }

    @MainActor func testChangesEndAtSnapshotEvenWhenMoreArrive() async throws {
        let library = Library()
        let history = try XCTUnwrap(library.snapshot())
        XCTAssertTrue(history.isCurrent())
        let unchanged = await history.changes(history.token)
        XCTAssertEqual(unchanged, [])
        library.changes = [Change(token: NSUUID(), inserted: ["a", "b"], deleted: ["c"]),
                           Change(token: library.head, updated: ["b", "d"], deleted: ["a"])]
        library.head = NSUUID()
        library.changes.append(Change(token: library.head, inserted: ["later"]))
        XCTAssertFalse(history.isCurrent())
        let ids = await history.changes(try library.checkpoint())
        XCTAssertEqual(ids, ["a", "b", "c", "d"])
    }

    func testOnlyCompleteDeletionHistoryQualifiesAndCategoriesNeverCancel() async throws {
        let library = Library()
        let history = try XCTUnwrap(library.snapshot())
        let previous = try library.checkpoint()
        let unchanged = await history.delta(history.token)
        XCTAssertEqual(unchanged?.onlyDeletes, false)
        library.changes = [Change(token: NSUUID(), deleted: ["a"])]
        let partial = await history.delta(previous)
        XCTAssertNil(partial)
        library.changes += [Change(token: library.head, deleted: ["b"]), Change(token: NSUUID(), inserted: ["later"])]
        let pure = await history.delta(previous)
        XCTAssertEqual(pure?.deleted, ["a", "b"])
        XCTAssertEqual(pure?.onlyDeletes, true)
        for inserted in ["a", "new"] {
            library.changes[1] = Change(token: library.head, inserted: [inserted], deleted: ["b"])
            let mixed = await history.delta(previous)
            XCTAssertEqual(mixed?.onlyDeletes, false)
            XCTAssertEqual(mixed?.inserted, [inserted])
            XCTAssertEqual(mixed?.deleted, ["a", "b"])
        }
        library.changes = [Change(token: NSUUID(), updated: ["a"]), Change(token: library.head, deleted: ["a"])]
        let edited = await history.delta(previous)
        XCTAssertEqual(edited?.onlyDeletes, false)
        XCTAssertEqual(edited?.updated, ["a"])
        XCTAssertEqual(edited?.touched, ["a"])
        library.identifier = "other"
        let switched = await history.delta(previous)
        XCTAssertNil(switched)
    }

    func testUnprovenCoverageNeverLooksUnchanged() async throws {
        let library = Library()
        let history = try XCTUnwrap(library.snapshot())
        let previous = try library.checkpoint()
        let corrupt = await history.changes(Data([0xff]))
        XCTAssertNil(corrupt)
        let expired = await history.changes(try Library().checkpoint())
        XCTAssertNil(expired)
        let missing = await history.changes(previous)
        XCTAssertNil(missing)
        library.changes = [Change(token: NSUUID(), updated: ["partial"])]
        let incomplete = await history.changes(previous)
        XCTAssertNil(incomplete)
        library.changes.append(Change(token: library.head, unavailable: true))
        let unavailable = await history.changes(previous)
        XCTAssertNil(unavailable)
        library.changes = [Change(token: library.head)]
        let noAssetChanges = await history.changes(previous)
        XCTAssertEqual(noAssetChanges, [])
    }

    func testAccessAndLibraryIdentityAreRecheckedEvenForEqualTokens() async throws {
        let library = Library()
        let history = try XCTUnwrap(library.snapshot())
        XCTAssertEqual(history.libraryIdentifier, "library")
        for identifier in ["other", "", nil] {
            library.identifier = identifier
            XCTAssertFalse(history.isCurrent())
            let ids = await history.changes(history.token)
            XCTAssertNil(ids)
            if identifier != "other" { XCTAssertNil(library.snapshot()) }
        }
    }

    func testAllPhotosScopeIncludesSortAndDirection() throws {
        let library = Library()
        var scopes = Set<String>()
        for key in [LibrarySortKey.libraryOrder, .captureDate, .modificationDate, .name] {
            for reversed in [false, true] {
                let sort = LibrarySortOrder(key: key, reversed: reversed)
                let scope = try XCTUnwrap(library.snapshot(sort)?.scope)
                XCTAssertEqual(library.snapshot(sort)?.scope, scope)
                XCTAssertTrue(scopes.insert(scope).inserted)
            }
        }
        let search: LibraryAssets = LibrarySearchFilter([])
        XCTAssertNil(search.cleanupHistory)
    }

    func testLibraryItemsRoundTripWithMediaAndMetadata() throws {
        let media: [LibraryImageItem.Media] = [.photo, .livePhoto, .video(duration: 7.25)]
        let items = media.enumerated().map { index, kind in
            LibraryImageItem(id: "\(index)", pixelSize: CGSize(width: 2048, height: 1024),
                             modificationDate: Date(timeIntervalSince1970: 123), media: kind, hasAdjustments: true,
                             isFavorite: true, nativeRating: 4, captureDate: Date(timeIntervalSince1970: 42))
        }
        let data = try PropertyListEncoder().encode(items)
        XCTAssertEqual(try PropertyListDecoder().decode([LibraryImageItem].self, from: data), items)
    }
}
