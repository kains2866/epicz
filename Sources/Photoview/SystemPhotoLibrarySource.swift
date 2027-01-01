import AppKit
import AVFoundation
import Photos

enum LibraryPhotoPackage {
    static func contains(_ url: URL) -> Bool {
        func containsPackage(_ path: URL) -> Bool {
            path.pathComponents.contains { ($0 as NSString).pathExtension.lowercased() == "photoslibrary" }
        }
        return containsPackage(url.standardizedFileURL) || containsPackage(url.resolvingSymlinksInPath())
    }
}

enum LibraryPermission { case unknown, allowed, denied, restricted }
struct LibraryAlbum {
    let id: String
    let title: String
    let parentIDs: [String]
    let membership: LibraryMembershipCapabilities
    let displayTitle: String

    init(id: String, title: String, parentIDs: [String] = [], membership: LibraryMembershipCapabilities = [], ordinal: Int? = nil) {
        self.id = id
        self.title = title
        self.parentIDs = parentIDs
        self.membership = membership
        displayTitle = ordinal.map { "\(title) (\($0))" } ?? title
    }

    static func disambiguate(_ albums: [Self]) -> [Self] {
        let counts = Dictionary(grouping: albums, by: \.title).mapValues(\.count)
        var seen: [String: Int] = [:]
        return albums.map { album in
            guard counts[album.title, default: 0] > 1 else { return album }
            seen[album.title, default: 0] += 1
            return Self(id: album.id, title: album.title, parentIDs: album.parentIDs, membership: album.membership,
                        ordinal: seen[album.title])
        }
    }
}
enum LibrarySortKey: String { case libraryOrder, captureDate, modificationDate, name }
struct LibrarySortOrder: Equatable {
    var key: LibrarySortKey = .libraryOrder
    var reversed = false
}

/// Date ranges in the order supplied by the active Photos snapshot. Unknown
/// dates are grouped at the end. The grouping reads asset metadata only, so it
/// never changes iCloud loading.
struct LibraryDateGroup: Equatable {
    let date: Date?
    let indices: [Int]
    let title: String

    var firstIndex: Int { indices[0] }
}

enum LibraryDateGrouping {
    static func groups(in assets: LibraryAssets, sort: LibrarySortOrder,
                      calendar: Calendar = .current, locale: Locale = .current) -> [LibraryDateGroup] {
        guard sort.key == .captureDate || sort.key == .modificationDate else { return [] }
        return groups(count: assets.count, sort: sort, calendar: calendar, locale: locale) { index in
            let item = assets.item(at: index)
            return sort.key == .modificationDate ? item.modificationDate : item.captureDate
        }
    }

    static func groups(count: Int, sort: LibrarySortOrder, calendar: Calendar = .current,
                       locale: Locale = .current, dateAt: (Int) -> Date?) -> [LibraryDateGroup] {
        guard count > 0, (sort.key == .captureDate || sort.key == .modificationDate) else { return [] }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        func title(for date: Date?) -> String {
            guard let date else { return L10n.t("photoLibrary.unknownDate", "未知日期") }
            return formatter.string(from: date)
        }
        func day(_ date: Date?) -> Date? { date.map { calendar.startOfDay(for: $0) } }

        var result: [LibraryDateGroup] = []
        var positions: [DateComponents: Int] = [:]
        var indices: [[Int]] = []
        var dates: [Date?] = []
        var unknown: [Int] = []
        for index in 0..<count {
            guard let raw = dateAt(index) else {
                unknown.append(index)
                continue
            }
            let normalized = day(raw)!
            let components = calendar.dateComponents([.calendar, .era, .year, .month, .day], from: normalized)
            if let existing = positions[components] {
                indices[existing].append(index)
            } else {
                positions[components] = indices.count
                dates.append(normalized)
                indices.append([index])
            }
        }
        for (date, range) in zip(dates, indices) {
            result.append(LibraryDateGroup(date: date, indices: range, title: title(for: date)))
        }
        if !unknown.isEmpty {
            result.append(LibraryDateGroup(date: nil, indices: unknown,
                                           title: title(for: nil)))
        }
        return result
    }

    static func groups(dates: [Date?], sort: LibrarySortOrder, calendar: Calendar = .current,
                       locale: Locale = .current) -> [LibraryDateGroup] {
        guard !dates.isEmpty else { return [] }
        return groups(count: dates.count, sort: sort, calendar: calendar, locale: locale) { dates[$0] }
    }

    static func group(containing index: Int, in groups: [LibraryDateGroup]) -> Int? {
        groups.firstIndex { $0.indices.contains(index) }
    }
}

extension LibraryAssets {
    func dateGroups(for sort: LibrarySortOrder) -> [LibraryDateGroup] {
        LibraryDateGrouping.groups(in: self, sort: sort)
    }
}
struct LibraryImageItem: Equatable, Codable {
    enum Media: Equatable, Codable { case photo, livePhoto, video(duration: TimeInterval) }

    let id: String
    let pixelSize: CGSize
    let modificationDate: Date?
    let captureDate: Date?
    let media: Media
    let hasAdjustments: Bool
    let isFavorite: Bool
    let nativeRating: Int?
    var isLivePhoto: Bool { media == .livePhoto }
    var videoDuration: TimeInterval? {
        if case let .video(duration) = media { return duration }
        return nil
    }
    var isVideo: Bool { videoDuration != nil }

    init(id: String, pixelSize: CGSize, modificationDate: Date?, isLivePhoto: Bool = false, hasAdjustments: Bool = false,
         isFavorite: Bool = false, nativeRating: Int? = nil, captureDate: Date? = nil) {
        self.init(id: id, pixelSize: pixelSize, modificationDate: modificationDate, media: isLivePhoto ? .livePhoto : .photo, hasAdjustments: hasAdjustments,
                  isFavorite: isFavorite, nativeRating: nativeRating, captureDate: captureDate)
    }

    init(id: String, pixelSize: CGSize, modificationDate: Date?, media: Media, hasAdjustments: Bool = false,
         isFavorite: Bool = false, nativeRating: Int? = nil, captureDate: Date? = nil) {
        self.id = id
        self.pixelSize = pixelSize
        self.modificationDate = modificationDate
        self.captureDate = captureDate
        self.media = media
        self.hasAdjustments = hasAdjustments
        self.isFavorite = isFavorite
        self.nativeRating = nativeRating
    }

    init(asset: PHAsset) {
        let media: Media
        if asset.mediaType == .video {
            let duration = asset.duration
            media = .video(duration: duration.isFinite && duration > 0 ? duration : 0)
        } else {
            media = asset.mediaSubtypes.contains(.photoLive) || asset.playbackStyle == .livePhoto ? .livePhoto : .photo
        }
        self.init(id: asset.localIdentifier, pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                  modificationDate: asset.modificationDate, media: media, hasAdjustments: asset.hasAdjustments,
                  isFavorite: asset.isFavorite, nativeRating: PhotoKitRating.read(asset), captureDate: asset.creationDate)
    }
}

enum LibraryAssetFetch {
    static func contains(_ asset: PHAsset, inAlbum id: String) -> Bool {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return false }
        return PHAsset.fetchAssets(in: album, options: visible()).contains(asset)
    }

    static func visible() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.predicate = NSPredicate(format: "(mediaType == %d OR mediaType == %d) AND hidden == NO",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return options
    }
}
enum LibraryImageResult { case image(CGImage, final: Bool), cloud, failure }
enum LibraryVideoResult { case item(AVPlayerItem), cloud, failure }

protocol LibraryVideoProviding {
    func requestVideo(_ item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                      completion: @escaping (LibraryVideoResult) -> Void) -> Int32
}
enum LibraryLivePhotoResult { case photo(PHLivePhoto), cloud, missingResource, failure }

protocol LibraryLivePhotoProviding {
    func requestLivePhoto(_ item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryLivePhotoResult) -> Void) -> Int32
}

enum LibraryImageStatus: Equatable {
    case ready, loading, empty, cloud, downloading(Int), failure(network: Bool), missingLiveResource

    static var downloadFailureMessage: String { L10n.t("clip.err.network", "下载没有完成，请检查网络后重试") }

    func advancingDownload(to fraction: Double) -> Self? {
        guard case .downloading(let previous) = self, fraction.isFinite else { return nil }
        // Wait for a usable rendition or player item before treating the download as complete.
        let percent = min(99, Int((min(1, max(0, fraction)) * 100).rounded()))
        return percent > previous ? .downloading(percent) : nil
    }

    var awaitingAction: Self? {
        switch self {
        case .cloud, .failure: return self
        default: return nil
        }
    }
}

/// Preserve every category seen through the snapshot, including a deletion
/// followed by a restore of the same identifier.
struct CleanupDelta: Sendable {
    var inserted = Set<String>()
    var updated = Set<String>()
    var deleted = Set<String>()
    /// True when inserted, updated, and deleted come from distinct change categories
    /// (such as PhotoKit persistent changes) rather than an undifferentiated ID set.
    var exactCategories = true
    var touched: Set<String> { inserted.union(updated).union(deleted) }
    var onlyDeletes: Bool { !deleted.isEmpty && inserted.isEmpty && updated.isEmpty }
}

struct CleanupHistory: Sendable {
    let scope: String
    let libraryIdentifier: String
    let token: Data
    /// Changes after the supplied checkpoint through this snapshot, or nil for incomplete history.
    let delta: @Sendable (Data) async -> CleanupDelta?
    func changes(_ checkpoint: Data) async -> Set<String>? { await delta(checkpoint)?.touched }
    let isCurrent: @Sendable () -> Bool
    var dateSort: LibrarySortOrder? = nil

    /// PhotoKit has no documented tie breaker for equal dates. Keep the
    /// fetch's primary order and give each tie a stable Cleanup-only order.
    func orderTies(_ items: inout [LibraryImageItem]) {
        guard let sort = dateSort, sort.key != .name else { return }
        func date(_ item: LibraryImageItem) -> Date? {
            sort.key == .modificationDate ? item.modificationDate : item.captureDate
        }
        var start = 0
        while start < items.count {
            var end = start + 1
            while end < items.count && date(items[end]) == date(items[start]) { end += 1 }
            if end > start + 1 {
                items[start..<end].sort { sort.reversed ? $0.id > $1.id : $0.id < $1.id }
            }
            start = end
        }
    }
}

protocol LibraryAssets {
    var count: Int { get }
    var photoCount: Int { get }
    var cleanupHistory: CleanupHistory? { get }
    func item(at index: Int) -> LibraryImageItem
    func index(of id: String) -> Int?
    func positions(of ids: [String]) -> [Int: String]
    func dateGroups(for sort: LibrarySortOrder) -> [LibraryDateGroup]
    func dateValues(for sort: LibrarySortOrder) -> [Date?]
}

extension LibraryAssets {
    var photoCount: Int { (0..<count).lazy.filter { !self.item(at: $0).isVideo }.count }
    var cleanupHistory: CleanupHistory? { nil }

    // A fetch interrupted by a library change can be repeated in the same scope.
    // It has no usable checkpoint for comparisons, publishing or deletion.
    var cleanupReloadScope: (libraryIdentifier: String, scope: String)? {
        if let history = cleanupHistory, !history.token.isEmpty { return (history.libraryIdentifier, history.scope) }
        return (self as? PhotoSnapshot)?.interruptedScope
    }

    func dateValues(for sort: LibrarySortOrder) -> [Date?] {
        guard sort.key == .captureDate || sort.key == .modificationDate else { return [] }
        return (0..<count).map { index in
            let item = item(at: index)
            return sort.key == .modificationDate ? item.modificationDate : item.captureDate
        }
    }

    func positions(of ids: [String]) -> [Int: String] {
        var positions: [Int: String] = [:]
        for id in ids { if let i = index(of: id) { positions[i] = id } }
        return positions
    }
}

protocol SystemLibraryProviding: AnyObject {
    var canCreateStill: Bool { get }
    var permission: LibraryPermission { get }
    var hasLimitedAccess: Bool { get }
    var isAvailable: Bool { get }
    var cleanupNamespace: String? { get }
    func observeAvailability(_ changed: @escaping () -> Void)
    func stopAvailabilityObservation()
    /// Namespace for Flipic-local picks, colors and fallback ratings (issue #39).
    var libraryIdentifier: String { get }
    /// True when this runtime exposes the native per-asset rating (macOS 27).
    var supportsNativeRatings: Bool { get }
    func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool
    var deletionProvider: LibraryDeletionProviding? { get }
    var liveEditingAccess: LiveEditingAccess? { get }
    func isCurrent(_ item: LibraryImageItem) -> Bool
    func areCurrent(_ items: [LibraryImageItem]) -> Bool
    @MainActor func checkReviewVersions(_ review: LibraryReviewVersions) async -> Bool
    func validateGalleryItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem?
    func validateCanvasItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem?
    func authorize(_ completion: @escaping (LibraryPermission) -> Void)
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void)
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void)
    func invalidateLoadCache()
    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32
    func requestDisplay(_ item: LibraryImageItem, hdr: Bool, network: Bool, progress: @escaping (Double) -> Void,
                        completion: @escaping (LibraryImageResult) -> Void) -> Int32
    func requestLocalAnalysis(item: LibraryImageItem, size: CGSize,
                              completion: @escaping (LibraryImageResult) -> Void) -> Int32
    func cancel(_ request: Int32)
    /// Read-only original filename of the asset's photo resource, when it can
    /// be read locally. The default reports no name.
    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void)
    func analysisFilename(for item: LibraryImageItem, completion: @escaping (String?) -> Void)
    func reviewCandidate(for item: LibraryImageItem) async -> String?
    @MainActor func reviewMetadata(for item: LibraryImageItem, includeName: Bool) async -> (candidate: String?, filename: String?)
    func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity?
    /// Changed IDs for incremental updates without removals. Nil requires immediate invalidation.
    func observe(_ changed: @escaping (Set<String>?) -> Void)
    func stop()
    /// Production-only PhotoKit writes; tests must inject synthetic results instead.
    func setFavorites(_ favorite: Bool, items: [LibraryImageItem], completion: @escaping (Bool) -> Void)
    func setNativeRatings(_ rating: Int, items: [LibraryImageItem], completion: @escaping (Bool) -> Void)
    var membershipProvider: SystemPhotoLibraryMembership? { get }
    var canEditAlbumMembership: Bool { get }
}

extension SystemLibraryProviding {
    func areCurrent(_ items: [LibraryImageItem]) -> Bool {
        guard permission == .allowed, !items.isEmpty else { return false }
        let ids = items.map(\.id)
        guard !ids.contains(""), Set(ids).count == ids.count else { return false }
        return items.allSatisfy(isCurrent)
    }
    @MainActor func checkReviewVersions(_ review: LibraryReviewVersions) async -> Bool { review.matches(self) }

    func invalidateLoadCache() {}

    func validateCanvasItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        validateGalleryItem(item, completion: completion)
    }

    func validateGalleryItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        completion(isCurrent(item))
        return nil
    }

    func requestDisplay(_ item: LibraryImageItem, hdr: Bool, network: Bool, progress: @escaping (Double) -> Void,
                        completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        request(item: item, size: PHImageManagerMaximumSize, network: network, progress: progress, completion: completion)
    }

    func request(item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        request(item: item, size: size, version: .current, resize: .fast, network: network,
                progress: progress) { result, _ in completion(result) }
    }

    func requestLocalAnalysis(item: LibraryImageItem, size: CGSize,
                              completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        request(item: item, size: size, version: .current, resize: .fast, network: false,
                progress: { _ in }) { result, _ in completion(result) }
    }
    /// Read-only original filename of the asset's photo resource, when it can
    /// be read locally. The default reports no name.
    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        completion(nil)
    }
    func analysisFilename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        filename(for: item, completion: completion)
    }
    func reviewCandidate(for item: LibraryImageItem) async -> String? { nil }
    @MainActor func reviewMetadata(for item: LibraryImageItem, includeName: Bool) async -> (candidate: String?, filename: String?) {
        let candidate = await reviewCandidate(for: item)
        guard includeName, !Task.isCancelled else { return (candidate, nil) }
        let filename: String? = await withCheckedContinuation { continuation in
            analysisFilename(for: item) { continuation.resume(returning: $0) }
        }
        return (candidate, filename)
    }
    func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity? { nil }
    var membershipProvider: SystemPhotoLibraryMembership? { nil }
    var hasLimitedAccess: Bool { false }
    var isAvailable: Bool { true }
    var cleanupNamespace: String? { nil }
    func observeAvailability(_ changed: @escaping () -> Void) {}
    func stopAvailabilityObservation() {}
    var canEditAlbumMembership: Bool { false }
    var deletionProvider: LibraryDeletionProviding? { nil }
    var liveEditingAccess: LiveEditingAccess? { nil }
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, completion: completion)
    }
    var libraryIdentifier: String { "system" }
    var canCreateStill: Bool { false }
    var supportsNativeRatings: Bool { false }
    func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool { false }
    func setFavorites(_ favorite: Bool, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) { completion(false) }
    func setNativeRatings(_ rating: Int, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) { completion(false) }
}

// The system boundary can be replaced without creating a PhotoKit manager or opening a library.
protocol PhotoKitAccess: AnyObject, Sendable {
    var status: PHAuthorizationStatus { get }
    var isAvailable: Bool { get }
    var searchLibraryIdentifier: String? { get }
    func cleanupHistory(sort: LibrarySortOrder) -> CleanupHistory?
    func photosIndexChanges(since checkpoint: Data?, libraryIdentifier: String) throws -> PhotoSearchIndex.PhotosChanges?
    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void)
    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection>
    func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset>
    func originalFilename(for asset: PHAsset) -> String?
    func reviewMetadata(for asset: PHAsset, includeName: Bool) -> (candidate: String?, filename: String?)
    func originalSize(for asset: PHAsset) -> CGSize?
    func asset(id: String) -> PHAsset?
    func assets(ids: [String]) -> PHFetchResult<PHAsset>
    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32
    func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                          result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32
    func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                      result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32
    func cancel(_ id: Int32)
    func register(_ observer: PHPhotoLibraryChangeObserver)
    func unregister(_ observer: PHPhotoLibraryChangeObserver)
    func registerAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver)
    func unregisterAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver)
    func transact(_ changes: @escaping () throws -> Void) throws
}

extension PhotoKitAccess {
    var isAvailable: Bool { true }
    var searchLibraryIdentifier: String? { nil }
    func registerAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver) {}
    func unregisterAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver) {}
    func cleanupHistory(sort: LibrarySortOrder) -> CleanupHistory? { nil }
    func reviewMetadata(for asset: PHAsset, includeName: Bool) -> (candidate: String?, filename: String?) {
        let candidate: String?
        if asset.mediaType == .image {
            let resources = PHAssetResource.assetResources(for: asset).map {
                "\($0.type.rawValue):\($0.uniformTypeIdentifier)"
            }.sorted()
            let dimensions = "\(asset.pixelWidth)x\(asset.pixelHeight):\(asset.mediaSubtypes.rawValue)"
            candidate = resources.isEmpty ? nil : ([dimensions] + resources).joined(separator: "|")
        } else {
            candidate = nil
        }
        return (candidate, includeName ? originalFilename(for: asset) : nil)
    }
    func photosIndexChanges(since checkpoint: Data?, libraryIdentifier: String) throws -> PhotoSearchIndex.PhotosChanges? { nil }
}

extension CleanupHistory {
    // A union-only source has no evidence that any identifier was deleted.
    init(scope: String, libraryIdentifier: String, token: Data,
         changes: @escaping @Sendable (Data) async -> Set<String>?, isCurrent: @escaping @Sendable () -> Bool,
         dateSort: LibrarySortOrder? = nil) {
        self.init(scope: scope, libraryIdentifier: libraryIdentifier, token: token, delta: { checkpoint in
            await changes(checkpoint).map { CleanupDelta(updated: $0, exactCategories: false) }
        }, isCurrent: isCurrent, dateSort: dateSort)
    }

    static func allPhotos<Token: NSObject & NSSecureCoding & Sendable, Changes: Sequence>(
        sort: LibrarySortOrder, authorizedIdentifier: @escaping @Sendable () -> String?,
        currentToken: @escaping @Sendable () -> Token,
        fetch: @escaping @Sendable (Token) throws -> Changes,
        details: @escaping @Sendable (Changes.Element) throws -> (
            token: Token, inserted: Set<String>, updated: Set<String>, deleted: Set<String>)
    ) -> Self? {
        guard let identifier = authorizedIdentifier(), !identifier.isEmpty else { return nil }
        let head = currentToken()
        // Compare opaque token values, never archive bytes. Require equality to survive persistence.
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: head, requiringSecureCoding: true),
              let snapshot = try? NSKeyedUnarchiver.unarchivedObject(ofClass: Token.self, from: data),
              snapshot == head else { return nil }

        let direction = sort.reversed ? "reverse" : "forward"
        let locale = sort.key == .name ? ":\(Locale.current.identifier)" : ""
        let scope = "all:\(sort.key.rawValue):\(direction)\(locale)"
        return Self(scope: scope, libraryIdentifier: identifier, token: data, delta: { checkpoint in
            guard !Task.isCancelled,
                  let previous = try? NSKeyedUnarchiver.unarchivedObject(ofClass: Token.self, from: checkpoint),
                  authorizedIdentifier() == identifier else { return nil }
            if previous == snapshot { return CleanupDelta() }
            var delta = CleanupDelta()
            do {
                for change in try fetch(previous) {
                    guard !Task.isCancelled else { return nil }
                    let batch = try details(change)
                    delta.inserted.formUnion(batch.inserted)
                    delta.updated.formUnion(batch.updated)
                    delta.deleted.formUnion(batch.deleted)
                    // The library may already contain transactions newer than the asset fetch.
                    if batch.token == snapshot {
                        return !Task.isCancelled && authorizedIdentifier() == identifier ? delta : nil
                    }
                }
            } catch { return nil }
            return nil // Different tokens without a path to the snapshot cannot prove coverage.
        }, isCurrent: {
            authorizedIdentifier() == identifier && currentToken() == snapshot
        }, dateSort: sort.key == .name ? nil : sort)
    }
}

/// Native per-asset rating (macOS 27 SDK and runtime). Missing capability maps
/// to nil so older systems fall back to the local store without data loss.
enum PhotoKitRating {
    static func read(_ asset: PHAsset) -> Int? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return max(0, Int(asset.rating.rawValue)) }
        #endif
        return nil
    }

    static var isSupported: Bool {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return true }
        #endif
        return false
    }

    /// Applies `rating` inside a performChanges batch. Production only.
    static func apply(_ rating: Int, to assets: [PHAsset]) throws {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            guard let value = PHAsset.Rating(rawValue: rating) else { throw CocoaError(.featureUnsupported) }
            for asset in assets {
                PHAssetChangeRequest(for: asset).rating = value
            }
            return
        }
        #endif
        throw CocoaError(.featureUnsupported)
    }
}

enum LibraryPhotoFilename {
    static func original(for resource: PHAssetResource) -> String? {
        let name: String?
        #if compiler(>=6.4)
        if #available(macOS 27, *) { name = resource.filename } else { name = resource.originalFilename }
        #else
        name = resource.originalFilename
        #endif
        guard let name, !name.isEmpty else { return nil }
        return (name as NSString).lastPathComponent
    }

    static func original(for asset: PHAsset) -> String? {
        let names = PHAssetResource.assetResources(for: asset).map { ($0.type, original(for: $0)) }
        return original(in: names, mediaType: asset.mediaType)
    }

    static func original(in resources: [(type: PHAssetResourceType, filename: String?)],
                         mediaType: PHAssetMediaType = .image) -> String? {
        let types: [PHAssetResourceType] = mediaType == .video ? [.video, .fullSizeVideo] : [.photo, .fullSizePhoto, .alternatePhoto]
        for type in types {
            if let name = resources.first(where: { $0.type == type && $0.filename?.isEmpty == false })?.filename {
                return (name as NSString).lastPathComponent
            }
        }
        return nil
    }
}

private final class SystemPhotos: NSObject, PhotoKitAccess {
    private let manager = PHCachingImageManager()

    func transact(_ changes: @escaping () throws -> Void) throws {
        var validation: Result<Void, Error>?
        try PHPhotoLibrary.shared().performChangesAndWait { validation = Result { try changes() } }
        guard let validation else { throw CocoaError(.userCancelled) }
        try validation.get()
    }

    var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    var isAvailable: Bool { PHPhotoLibrary.shared().unavailabilityReason == nil }

    func registerAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver) {
        PHPhotoLibrary.shared().register(observer)
    }

    func unregisterAvailabilityObserver(_ observer: PHPhotoLibraryAvailabilityObserver) {
        PHPhotoLibrary.shared().unregisterAvailabilityObserver(observer)
    }

    var searchLibraryIdentifier: String? {
        // PhotoKit's public API exposes this persistent collection ID for the current system library.
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumUserLibrary, options: nil)
            .firstObject?.localIdentifier
    }

    func cleanupHistory(sort: LibrarySortOrder) -> CleanupHistory? {
        let library = PHPhotoLibrary.shared()
        return CleanupHistory.allPhotos(sort: sort, authorizedIdentifier: { [self] in
            guard status == .authorized, library.unavailabilityReason == nil else { return nil }
            return searchLibraryIdentifier
        }, currentToken: { library.currentChangeToken }, fetch: { try library.fetchPersistentChanges(since: $0) }) { change in
            let details = try change.changeDetails(for: .asset)
            return (change.changeToken, details.insertedLocalIdentifiers, details.updatedLocalIdentifiers,
                    details.deletedLocalIdentifiers)
        }
    }

    func photosIndexChanges(since checkpoint: Data?, libraryIdentifier: String) throws -> PhotoSearchIndex.PhotosChanges? {
        // Limited access may omit changes to inaccessible assets. Keep the last
        // complete token so full access can catch up later.
        guard status == .authorized, searchLibraryIdentifier == libraryIdentifier else { return nil }
        let library = PHPhotoLibrary.shared()
        func save(_ token: PHPersistentChangeToken, deleted: Set<String> = [],
                  reset: Bool = false) throws -> PhotoSearchIndex.PhotosChanges? {
            guard status == .authorized, searchLibraryIdentifier == libraryIdentifier else { return nil }
            let data = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
            return .init(token: data, deleted: deleted, reset: reset)
        }
        let current = library.currentChangeToken
        guard let checkpoint else { return try save(current) }
        guard let previous = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: checkpoint)
        else { return try save(current, reset: true) }
        do {
            var latest: PHPersistentChangeToken?
            var deleted = Set<String>()
            for change in try library.fetchPersistentChanges(since: previous) {
                let details = try change.changeDetails(for: .asset)
                deleted.formUnion(details.deletedLocalIdentifiers)
                latest = change.changeToken
            }
            return try latest.flatMap { try save($0, deleted: deleted) }
        } catch let error as NSError where error.domain == PHPhotosErrorDomain &&
            [PHPhotosError.Code.persistentChangeTokenExpired.rawValue,
             PHPhotosError.Code.persistentChangeDetailsUnavailable.rawValue].contains(error.code) {
            return try save(current, reset: true)
        }
    }

    func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite, handler: callback)
    }

    func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> {
        if let folder { return PHCollection.fetchCollections(in: folder, options: nil) }
        return PHCollection.fetchTopLevelUserCollections(with: nil)
    }

    func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> {
        let options = LibraryAssetFetch.visible()
        if !sortDescriptors.isEmpty {
            options.sortDescriptors = sortDescriptors
        } else if album == nil {
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        }
        if let album { return PHAsset.fetchAssets(in: album, options: options) }
        return PHAsset.fetchAssets(with: options)
    }

    func asset(id: String) -> PHAsset? {
        assets(ids: [id]).firstObject
    }

    func assets(ids: [String]) -> PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: LibraryAssetFetch.visible())
    }

    func originalSize(for asset: PHAsset) -> CGSize? {
        guard let original = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
              original.pixelWidth > 0, original.pixelHeight > 0 else { return nil }
        return CGSize(width: original.pixelWidth, height: original.pixelHeight)
    }

    func originalFilename(for asset: PHAsset) -> String? {
        LibraryPhotoFilename.original(for: asset)
    }

    func reviewMetadata(for asset: PHAsset, includeName: Bool) -> (candidate: String?, filename: String?) {
        let resources = PHAssetResource.assetResources(for: asset)
        let candidate: String?
        if asset.mediaType == .image, !resources.isEmpty {
            let descriptors = resources.map { "\($0.type.rawValue):\($0.uniformTypeIdentifier)" }.sorted()
            let dimensions = "\(asset.pixelWidth)x\(asset.pixelHeight):\(asset.mediaSubtypes.rawValue)"
            candidate = ([dimensions] + descriptors).joined(separator: "|")
        } else {
            candidate = nil
        }
        let filename: String?
        if includeName {
            let names = resources.map { ($0.type, LibraryPhotoFilename.original(for: $0)) }
            filename = LibraryPhotoFilename.original(in: names, mediaType: asset.mediaType)
        } else {
            filename = nil
        }
        return (candidate, filename)
    }

    func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                 result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestImage(for: asset, targetSize: size, contentMode: size == PHImageManagerMaximumSize ? .default : .aspectFit,
                             options: options, resultHandler: result)
    }

    func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                          result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestLivePhoto(for: asset, targetSize: size, contentMode: .aspectFit,
                                 options: options, resultHandler: result)
    }

    func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                      result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 {
        manager.requestPlayerItem(forVideo: asset, options: options, resultHandler: result)
    }

    func cancel(_ id: Int32) { manager.cancelImageRequest(id) }
    func register(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().register(observer) }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
}

private struct CachedFilename {
    let modificationDate: Date?
    let name: String?
}

private struct PhotoSortIndex {
    let fetchIndices: [Int]
    let positions: [String: Int]

    init?(result: PHFetchResult<PHAsset>, operation: Operation, reversed: Bool,
          filename: (PHAsset) -> String?) {
        var entries: [(fetchIndex: Int, id: String, name: String?)] = []
        entries.reserveCapacity(result.count)
        for index in 0..<result.count {
            guard !operation.isCancelled else { return nil }
            entries.append(autoreleasepool {
                let asset = result.object(at: index)
                return (index, asset.localIdentifier, filename(asset))
            })
        }
        do {
            try entries.sort {
                guard !operation.isCancelled else { throw CancellationError() }
                switch ($0.name, $1.name) {
                case let (a?, b?):
                    let order = a.localizedStandardCompare(b)
                    if order != .orderedSame { return order == (reversed ? .orderedDescending : .orderedAscending) }
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
                return reversed ? $1.id < $0.id : $0.id < $1.id
            }
        } catch { return nil }

        var indices: [Int] = []
        var positions: [String: Int] = [:]
        indices.reserveCapacity(entries.count)
        positions.reserveCapacity(entries.count)
        for entry in entries {
            guard !operation.isCancelled else { return nil }
            positions[entry.id] = indices.count
            indices.append(entry.fetchIndex)
        }
        self.fetchIndices = indices
        self.positions = positions
    }
}

private struct PhotoSnapshot: LibraryAssets {
    let result: PHFetchResult<PHAsset>?
    var photoCount: Int { result?.countOfAssets(with: .image) ?? 0 }
    let access: PhotoKitAccess
    let count: Int
    let sortIndex: PhotoSortIndex?
    let reversed: Bool
    let cleanupHistory: CleanupHistory?
    let interruptedScope: (libraryIdentifier: String, scope: String)?
    let captureDates: [Date?]?
    let modificationDates: [Date?]?
    // PhotoKit tracks changes to outstanding fetches. Retain folder membership fetches
    // too, so an album-only change can invalidate the visible album menu.
    let collections: [PHFetchResult<PHCollection>]

    private func oriented(_ index: Int) -> Int { reversed ? count - 1 - index : index }

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        let position = oriented(index)
        let asset = result!.object(at: sortIndex?.fetchIndices[position] ?? position)
        return LibraryImageItem(asset: asset)
    }

    func positions(of ids: [String]) -> [Int: String] {
        guard let result, !ids.isEmpty else { return [:] }
        var positions: [Int: String] = [:]
        if let sortIndex {
            for id in ids { if let i = sortIndex.positions[id] { positions[oriented(i)] = id } }
        } else {
            let selected = access.assets(ids: ids)
            for i in 0..<selected.count {
                let asset = selected.object(at: i)
                let index = result.index(of: asset)
                if index != NSNotFound { positions[oriented(index)] = asset.localIdentifier }
            }
        }
        return positions
    }

    func index(of id: String) -> Int? {
        if let sortIndex { return sortIndex.positions[id].map(oriented) }
        guard let result, let asset = access.asset(id: id) else { return nil }
        let index = result.index(of: asset)
        return index == NSNotFound ? nil : oriented(index)
    }

    func dateGroups(for sort: LibrarySortOrder) -> [LibraryDateGroup] {
        LibraryDateGrouping.groups(dates: dateValues(for: sort), sort: sort)
    }

    func dateValues(for sort: LibrarySortOrder) -> [Date?] {
        switch sort.key {
        case .captureDate: return captureDates ?? []
        case .modificationDate: return modificationDates ?? []
        default: return []
        }
    }
}

private extension LibraryPermission {
    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized, .limited: self = .allowed
        case .notDetermined: self = .unknown
        case .restricted: self = .restricted
        case .denied: self = .denied
        @unknown default: self = .restricted
        }
    }
}

private func currentAsset(for item: LibraryImageItem, using access: PhotoKitAccess) -> PHAsset? {
    guard LibraryPermission(access.status) == .allowed, let asset = access.asset(id: item.id),
          !asset.isHidden, (asset.mediaType == .image || asset.mediaType == .video), LibraryImageItem(asset: asset) == item else { return nil }
    return asset
}

private final class LibraryChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    let changed: (PHChange) -> Void
    init(_ changed: @escaping (PHChange) -> Void) { self.changed = changed }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.changed(changeInstance) }
    }
}

private final class PhotoLibraryAvailabilityRelay: NSObject, PHPhotoLibraryAvailabilityObserver {
    let changed: () -> Void
    init(_ changed: @escaping () -> Void) { self.changed = changed }

    func photoLibraryDidBecomeUnavailable(_ photoLibrary: PHPhotoLibrary) {
        DispatchQueue.main.async { [weak self] in self?.changed() }
    }
}

private final class PendingPhotoKitRequest {
    let operation = BlockOperation()
    // Main-thread state outlives the lookup operation until PhotoKit returns its ID.
    var nativeID: Int32?
    var cancelled = false
}

// Public entry points and session state belong to the main thread. Each window owns its
// observer and request IDs. PhotoKit may call back before requestImage returns its ID.
final class SystemPhotoLibrarySource: SystemLibraryProviding, LibraryLivePhotoProviding, LibraryVideoProviding {
    var canCreateStill: Bool { permission == .allowed }
    private let access: PhotoKitAccess
    private let cleanupOnly: Bool
    let membershipProvider: SystemPhotoLibraryMembership?

    var canEditAlbumMembership: Bool { SystemPhotoLibraryMembership.canEditMembership(access.status) }
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    // PhotoKit's resource filename lookup is synchronous. A cancelled sort can
    // still be inside one lookup, so reserve the browsing queue for other work.
    private let nameSortQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let analysisQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var loadOperation: BlockOperation?
    // Main-thread cache from the most recent completed name index in this window.
    private var cachedNames: [String: CachedFilename] = [:]
    private var nameCacheGeneration: UInt = 0
    private static let nameCacheLimit = 50_000
    private var requests: [Int32: PendingPhotoKitRequest] = [:]
    private var nextID: Int32 = 0
    private var generation: UInt = 0
    private var observer: LibraryChangeObserver?
    private var availabilityObserver: PhotoLibraryAvailabilityRelay?
    private var changed: ((Set<String>?) -> Void)?
    private var observedSnapshot: PhotoSnapshot?
    private struct CachedLoad {
        let albumID: String?
        let sort: LibrarySortOrder
        let status: PHAuthorizationStatus
        let albums: [LibraryAlbum]
        let snapshot: PhotoSnapshot
    }
    private var cachedLoad: CachedLoad?
    private var loadCacheRevision = 0
    private let photoSearchIndex: PhotoSearchIndex?
    private var photoSearchIndexSource: PhotoSearchIndex.OpenSource?

    let deletionProvider: LibraryDeletionProviding?
    private(set) var liveEditingAccess: LiveEditingAccess?

    convenience init() {
        self.init(access: SystemPhotos(), membershipProvider: .shared,
                  deletionProvider: SystemPhotoLibraryDeletion(access: PhotoKitLibraryDeletionAccess()),
                  photoSearchIndex: QuietTest.on ? nil : .shared)
        liveEditingAccess = SystemEditingAccess()
    }

    init(access: PhotoKitAccess, membershipProvider: SystemPhotoLibraryMembership? = nil,
         deletionProvider: LibraryDeletionProviding? = nil, photoSearchIndex: PhotoSearchIndex? = nil,
         cleanupOnly: Bool = false) {
        self.access = access
        self.cleanupOnly = cleanupOnly
        self.membershipProvider = membershipProvider
        self.deletionProvider = deletionProvider
        self.photoSearchIndex = photoSearchIndex
    }
    deinit { stop() }

    var permission: LibraryPermission { LibraryPermission(access.status) }
    var hasLimitedAccess: Bool { access.status == .limited }
    var isAvailable: Bool { access.isAvailable }

    var cleanupNamespace: String? { access.status == .authorized ? access.searchLibraryIdentifier : nil }

    static func backgroundCleanup() -> SystemPhotoLibrarySource {
        SystemPhotoLibrarySource(access: SystemPhotos(),
                                 deletionProvider: SystemPhotoLibraryDeletion(access: PhotoKitLibraryDeletionAccess()),
                                 cleanupOnly: true)
    }

    // A new loader has its own generation, observation and sort queue. Loading
    // All Photos must never replace the album snapshot used by the parent.
    func cleanupLoader() -> SystemPhotoLibrarySource { SystemPhotoLibrarySource(access: access) }

    func isCurrent(_ item: LibraryImageItem) -> Bool { currentAsset(for: item, using: access) != nil }

    func areCurrent(_ items: [LibraryImageItem]) -> Bool {
        checkedAssets(items, operation: nil) != nil
    }

    @MainActor func checkReviewVersions(_ review: LibraryReviewVersions) async -> Bool {
        // Only native, immutable PhotoKit snapshots can leave the main actor.
        guard review.snapshot == nil || review.snapshot is PhotoSnapshot else { return review.matches(self) }
        return await withCheckedContinuation { continuation in
            let work = DispatchWorkItem { [access] in
                let valid = review.matches { items, deleting in
                    Self.checkedAssets(items, operation: deleting ? .delete : nil, access: access) != nil
                }
                continuation.resume(returning: valid)
            }
            galleryValidation.async(execute: work)
        }
    }

    // A local-identifier fetch can block. Preserve draft/final order off the UI thread.
    private let galleryValidation = DispatchQueue(label: "epicz.gallery.validation", qos: .userInitiated)
    private let canvasValidation = DispatchQueue(label: "epicz.canvas.validation", qos: .userInitiated)
    func validateCanvasItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        validate(item, on: canvasValidation, completion: completion)
    }

    func validateGalleryItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        validate(item, on: galleryValidation, completion: completion)
    }

    private func validate(_ item: LibraryImageItem, on queue: DispatchQueue, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        let work = DispatchWorkItem { [access] in
            let valid = currentAsset(for: item, using: access) != nil
            DispatchQueue.main.async { completion(valid) }
        }
        queue.async(execute: work)
        return work
    }

    func authorize(_ completion: @escaping (LibraryPermission) -> Void) {
        let deliver: (PHAuthorizationStatus) -> Void = { [weak self, generation] status in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                let permission = LibraryPermission(status)
                self.registerObserverIfNeeded(permission)
                completion(permission)
            }
        }
        let status = access.status
        if status == .notDetermined { access.authorize(deliver) } else { deliver(status) }
    }

    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
    }

    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loadOperation?.cancel()
        loadOperation = nil
        let revision = loadCacheRevision
        let status = access.status
        if let cachedLoad, cachedLoad.albumID == albumID, cachedLoad.sort == sort,
           cachedLoad.status == status, cachedLoad.snapshot.cleanupHistory?.isCurrent() != false {
            observedSnapshot = cachedLoad.snapshot
            completion(cachedLoad.albums, cachedLoad.snapshot)
            return
        }
        let operation = BlockOperation()
        loadOperation = operation
        let previousNames = sort.key == .name ? cachedNames : [:]
        if cleanupOnly { operation.qualityOfService = .background }
        operation.addExecutionBlock { [weak self, weak operation, access, nameCacheGeneration, cleanupOnly] in
            guard let operation, !operation.isCancelled else { return }
            var albums: [LibraryAlbum] = []
            var selected: PHAssetCollection?
            var collectionResults: [PHFetchResult<PHCollection>] = []

            let canEditMembership = SystemPhotoLibraryMembership.canEditMembership(access.status)
            func visit(_ folder: PHCollectionList?, prefix: String, parentIDs: [String]) {
                let collections = access.collections(in: folder)
                collectionResults.append(collections)
                for index in 0..<collections.count {
                    guard !operation.isCancelled else { return }
                    let collection = collections.object(at: index)
                    let name = collection.localizedTitle ?? collection.localIdentifier
                    let path = prefix + name
                    if let child = collection as? PHCollectionList {
                        visit(child, prefix: path + " / ", parentIDs: parentIDs + [child.localIdentifier])
                    } else if let album = collection as? PHAssetCollection {
                        let membership = canEditMembership ? SystemPhotoLibraryMembership.capabilities(for: album) : []
                        albums.append(LibraryAlbum(id: album.localIdentifier, title: path, parentIDs: parentIDs, membership: membership))
                        if album.localIdentifier == albumID { selected = album }
                    }
                }
            }

            var result: PHFetchResult<PHAsset>?
            var history: CleanupHistory?
            let hasAccess = LibraryPermission(access.status) == .allowed
            if hasAccess {
                if !cleanupOnly { visit(nil, prefix: "", parentIDs: []) }
                guard !operation.isCancelled else { return }
                if albumID == nil || selected != nil {
                    let descriptors: [NSSortDescriptor]
                    switch sort.key {
                    case .captureDate: descriptors = [NSSortDescriptor(key: "creationDate", ascending: sort.reversed)]
                    case .modificationDate: descriptors = [NSSortDescriptor(key: "modificationDate", ascending: sort.reversed)]
                    default: descriptors = []
                    }
                    if albumID == nil, access.status == .authorized { history = access.cleanupHistory(sort: sort) }
                    result = access.assets(in: selected, sortDescriptors: descriptors)
                }
            }
            var sortIndex: PhotoSortIndex?
            var nextNames: [String: CachedFilename] = [:]
            var captureDates: [Date?]?
            var modificationDates: [Date?]?
            if (sort.key == .captureDate || sort.key == .modificationDate), let result {
                var captures: [Date?] = []
                var modifications: [Date?] = []
                captures.reserveCapacity(result.count)
                modifications.reserveCapacity(result.count)
                for index in 0..<result.count {
                    guard !operation.isCancelled else { return }
                    let asset = result.object(at: index)
                    captures.append(asset.creationDate)
                    modifications.append(asset.modificationDate)
                }
                captureDates = captures
                modificationDates = modifications
            }
            if sort.key == .name, let result {
                nextNames.reserveCapacity(min(result.count, Self.nameCacheLimit))
                sortIndex = PhotoSortIndex(result: result, operation: operation, reversed: sort.reversed) { asset in
                    let id = asset.localIdentifier
                    let date = asset.modificationDate
                    let entry: CachedFilename
                    if let cached = previousNames[id], cached.modificationDate == date {
                        entry = cached
                    } else {
                        let name = access.originalFilename(for: asset)
                        entry = CachedFilename(modificationDate: date, name: name == "" ? nil : name)
                    }
                    if nextNames.count < Self.nameCacheLimit { nextNames[id] = entry }
                    return entry.name
                }
            }
            guard !operation.isCancelled else { return }
            let stableHistory = history?.isCurrent() == true ? history : nil
            let snapshot = PhotoSnapshot(result: result, access: access, count: result?.count ?? 0,
                                         sortIndex: sortIndex, reversed: sort.key == .libraryOrder && sort.reversed,
                                         cleanupHistory: stableHistory,
                                         interruptedScope: stableHistory == nil ? history.map { ($0.libraryIdentifier, $0.scope) } : nil,
                                         captureDates: captureDates, modificationDates: modificationDates,
                                         collections: collectionResults)
            DispatchQueue.main.async { [weak self, albums, nextNames] in
                guard let self, self.loadOperation === operation else { return }
                self.loadOperation = nil
                if !cleanupOnly { self.observedSnapshot = snapshot }
                if !cleanupOnly, revision == self.loadCacheRevision, status == access.status, hasAccess,
                   snapshot.interruptedScope == nil {
                    self.cachedLoad = CachedLoad(albumID: albumID, sort: sort, status: status,
                                                 albums: albums, snapshot: snapshot)
                }
                if !hasAccess {
                    self.invalidateCachedNames()
                } else if sort.key == .name, self.nameCacheGeneration == nameCacheGeneration {
                    self.cachedNames = nextNames
                }
                completion(albums, snapshot)
            }
        }
        (sort.key == .name ? nameSortQueue : queue).addOperation(operation)
    }

    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        readSearchMetadata(for: item, on: queue) { completion($0?.filename) }
    }

    func analysisFilename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        readSearchMetadata(for: item, on: analysisQueue) { completion($0?.filename) }
    }

    @MainActor
    func searchIndexMetadata(for item: LibraryImageItem) async -> LibrarySearchMetadata? {
        guard let source = photoSearchIndexSource else { return nil }
        let metadata: LibrarySearchMetadata? = await withCheckedContinuation { continuation in
            readSearchMetadata(for: item, on: analysisQueue) { continuation.resume(returning: $0) }
        }
        guard photoSearchIndexSource === source, permission == .allowed else { return nil }
        return metadata
    }

    private func readSearchMetadata(for item: LibraryImageItem, on queue: OperationQueue,
                                    completion: @escaping (LibrarySearchMetadata?) -> Void) {
        let operation = BlockOperation()
        operation.addExecutionBlock { [access] in
            let metadata = currentAsset(for: item, using: access).map {
                LibrarySearchMetadata(filename: access.originalFilename(for: $0))
            }
            DispatchQueue.main.async { completion(metadata) }
        }
        queue.addOperation(operation)
    }

    /// Metadata only. The scanner can refine this bucket with a preview fingerprint
    /// before requesting any original bytes through reviewIdentity.
    func reviewCandidate(for item: LibraryImageItem) async -> String? {
        await reviewMetadata(for: item, includeName: false).candidate
    }

    /// Reads both the exact-duplicate bucket descriptor and the original filename
    /// in a single PhotoKit asset + resource lookup.
    @MainActor func reviewMetadata(for item: LibraryImageItem, includeName: Bool) async -> (candidate: String?, filename: String?) {
        guard !Task.isCancelled else { return (nil, nil) }
        let metadata: (String?, String?) = await withCheckedContinuation { continuation in
            analysisQueue.addOperation { [access] in
                guard let asset = currentAsset(for: item, using: access) else {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                continuation.resume(returning: access.reviewMetadata(for: asset, includeName: includeName))
            }
        }
        return Task.isCancelled ? (nil, nil) : metadata
    }

    /// Exact-duplicate identity for the read-only quality review. The whole
    /// resource group is hashed from local PhotoKit data (originals, RAW
    /// alternates, Live Photo video) without network access, so two assets
    /// only group when every resource carries the same bytes. nil means the
    /// group could not be verified locally and the asset is left out.
    func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity? {
        guard !Task.isCancelled else { return nil }
        let resources: [PHAssetResource]? = await withCheckedContinuation { continuation in
            let operation = BlockOperation()
            operation.addExecutionBlock { [access] in
                guard let asset = currentAsset(for: item, using: access) else {
                    continuation.resume(returning: nil)
                    return
                }
                let group = PHAssetResource.assetResources(for: asset)
                continuation.resume(returning: group.isEmpty ? nil : group)
            }
            analysisQueue.addOperation(operation)
        }
        guard let resources, !Task.isCancelled else { return nil }
        var fingerprints: [LibraryResourceFingerprint] = []
        for resource in resources {
            guard LibraryPermission(access.status) == .allowed, !Task.isCancelled,
                  let fingerprint = await read(resource), !Task.isCancelled else { return nil }
            fingerprints.append(fingerprint)
        }
        guard currentAsset(for: item, using: access) != nil, !Task.isCancelled else { return nil }
        return LibraryResourceIdentity(fingerprints)
    }

    private func read(_ resource: PHAssetResource) async -> LibraryResourceFingerprint? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let digest = await LibraryResourceDigest().read { data, completion in
            let request = PHAssetResourceManager.default().requestData(
                for: resource, options: options, dataReceivedHandler: data, completionHandler: completion)
            return { PHAssetResourceManager.default().cancelDataRequest(request) }
        }
        guard let digest else { return nil }
        return LibraryResourceFingerprint(type: resource.type.rawValue,
                                          format: resource.uniformTypeIdentifier, digest: digest)
    }

    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        requestImage(item: item, size: size, version: version, resize: resize, network: network,
                     delivery: .opportunistic, progress: progress, completion: completion)
    }

    // Only the main still canvas requests HDR. Analysis, thumbnails and exports keep their own rendition policy.
    func requestDisplay(_ item: LibraryImageItem, hdr: Bool, network: Bool, progress: @escaping (Double) -> Void,
                        completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        requestImage(item: item, size: PHImageManagerMaximumSize, version: .current, resize: .fast, network: network,
                     delivery: .opportunistic, hdr: hdr, progress: progress) { result, _ in completion(result) }
    }

    /// Search and the read-only review need the best local rendition rather
    /// than the fast opportunistic preview used for browsing.
    func requestLocalAnalysis(item: LibraryImageItem, size: CGSize,
                              completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        requestImage(item: item, size: size, version: .current, resize: .fast, network: false,
                     delivery: .highQualityFormat, operationQueue: analysisQueue,
                     progress: { _ in }) { result, _ in completion(result) }
    }

    static func imageRequestOptions(hdr: Bool) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        // The macOS 27 SDK first declares preferHDR, but PhotoKit can provide it on macOS 14+.
        // Keep the default SDR request on runtimes without the setter, including macOS 13.
        if #available(macOS 14, *), hdr, options.responds(to: NSSelectorFromString("setPreferHDR:")) {
            options.setValue(true, forKey: "preferHDR")
        }
        return options
    }

    private func requestImage(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                              resize: PHImageRequestOptionsResizeMode, network: Bool,
                              delivery: PHImageRequestOptionsDeliveryMode, operationQueue: OperationQueue? = nil, hdr: Bool = false,
                              progress: @escaping (Double) -> Void,
                              completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        requestAsset(item, size: size, failure: (LibraryImageResult.failure, nil as CGSize?), progress: progress,
                     completion: { completion($0.0, $0.1) }, isFinal: { result in
                         if case .image(_, final: false) = result.0 { return false }
                         return true
                     }, operationQueue: operationQueue) { access, asset, progress, deliver in
            let options = Self.imageRequestOptions(hdr: hdr)
            options.version = version
            options.deliveryMode = delivery
            options.resizeMode = resize
            let allowNetwork = network && asset.mediaType == .image
            options.isNetworkAccessAllowed = allowNetwork
            if allowNetwork { options.progressHandler = { value, error, _, _ in progress(value, error) } }
            let originalSize = version == .original ? access.originalSize(for: asset) : nil
            return access.request(asset, size: size, options: options) { image, info in
                deliver(Self.renditionResults(image, info: info, network: allowNetwork).map { ($0, originalSize) })
            }
        }
    }

    func requestLivePhoto(_ item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryLivePhotoResult) -> Void) -> Int32 {
        requestAsset(item, size: size, failure: .failure, progress: progress, completion: completion,
                     isFinal: { _ in true }) { access, asset, progress, deliver in
            guard item.isLivePhoto else { return PHInvalidImageRequestID }
            let options = PHLivePhotoRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = network
            if network { options.progressHandler = { value, error, _, _ in progress(value, error) } }
            return access.requestLivePhoto(asset, size: size, options: options) { photo, info in
                guard let result = Self.livePhotoResult(photo, info: info, network: network) else { return }
                deliver([currentAsset(for: item, using: access) == nil ? .failure : result])
            }
        }
    }

    func requestVideo(_ item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                      completion: @escaping (LibraryVideoResult) -> Void) -> Int32 {
        requestAsset(item, failure: .failure, progress: progress, completion: completion,
                     isFinal: { _ in true }) { access, asset, progress, deliver in
            guard item.isVideo else { return PHInvalidImageRequestID }
            let options = PHVideoRequestOptions()
            options.version = .current
            options.isNetworkAccessAllowed = network
            if network { options.progressHandler = { value, error, _, _ in progress(value, error) } }
            return access.requestVideo(asset, options: options) { playerItem, info in
                if info?[PHImageCancelledKey] as? Bool == true { deliver([.failure]); return }
                let error = info?[PHImageErrorKey] as? NSError
                let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
                if !network && (needsNetwork || (playerItem == nil && info?[PHImageResultIsInCloudKey] as? Bool == true)) {
                    deliver([.cloud]); return
                }
                guard error == nil, let playerItem, currentAsset(for: item, using: access) != nil else { deliver([.failure]); return }
                deliver([.item(playerItem)])
            }
        }
    }

    private func requestAsset<Result>(_ item: LibraryImageItem, size: CGSize? = nil, failure: Result,
                                      progress: @escaping (Double) -> Void,
                                      completion: @escaping (Result) -> Void, isFinal: @escaping (Result) -> Bool,
                                      operationQueue: OperationQueue? = nil,
                                      start: @escaping (PhotoKitAccess, PHAsset, @escaping (Double, Error?) -> Void,
                                                        @escaping ([Result]) -> Void) -> Int32) -> Int32 {
        repeat { nextID = nextID == Int32.max ? 1 : nextID + 1 } while requests[nextID] != nil
        let token = nextID
        let pending = PendingPhotoKitRequest()
        let operation = pending.operation
        requests[token] = pending
        #if DEBUG || PAGING_TRACE
        let scope = PagingTrace.requestScope
        #endif
        let deliver: ([Result]) -> Void = { [weak self, weak operation] results in
            #if DEBUG || PAGING_TRACE
            scope?.mark(.sourceCallback)
            #endif
            DispatchQueue.main.async {
                for result in results {
                    guard let self, let operation, self.requests[token]?.operation === operation else {
                        #if DEBUG || PAGING_TRACE
                        scope?.mark(.discard)
                        #endif
                        return
                    }
                    if isFinal(result) { self.requests.removeValue(forKey: token) }
                    completion(result)
                }
            }
        }
        let reportProgress: (Double, Error?) -> Void = { [weak self, weak operation] value, error in
            DispatchQueue.main.async {
                guard let self, let operation, self.requests[token]?.operation === operation else { return }
                if error != nil {
                    self.cancel(token)
                    completion(failure)
                } else {
                    progress(value)
                }
            }
        }
        operation.addExecutionBlock { [weak pending, access] in
            guard let pending, !pending.operation.isCancelled else { return }
            #if DEBUG || PAGING_TRACE
            scope?.mark(.queueStart)
            #endif
            let operation = pending.operation
            let validSize = size.map {
                $0 == PHImageManagerMaximumSize || ($0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0)
            } ?? true
            guard validSize, let asset = currentAsset(for: item, using: access) else {
                deliver([failure])
                return
            }
            guard !operation.isCancelled else { return }
            #if DEBUG || PAGING_TRACE
            scope?.mark(.request)
            #endif
            let nativeID = start(access, asset, reportProgress, deliver)
            guard nativeID != PHInvalidImageRequestID else {
                deliver([failure])
                return
            }
            DispatchQueue.main.async {
                if pending.cancelled {
                    access.cancel(nativeID)
                } else {
                    pending.nativeID = nativeID
                }
            }
        }
        #if DEBUG || PAGING_TRACE
        scope?.mark(.queueEnter)
        #endif
        (operationQueue ?? queue).addOperation(operation)
        return token
    }

    private static func renditionResults(_ image: NSImage?, info: [AnyHashable: Any]?, network: Bool) -> [LibraryImageResult] {
        if info?[PHImageCancelledKey] as? Bool == true { return [.failure] }
        let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
        let error = info?[PHImageErrorKey] as? NSError
        let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
        if !network && (needsNetwork || (info?[PHImageResultIsInCloudKey] as? Bool == true && (image == nil || degraded))) {
            if degraded, let preview = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return [.image(preview, final: false), .cloud]
            }
            return [.cloud]
        }
        guard error == nil, let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return [.failure]
        }
        return [.image(cgImage, final: !degraded)]
    }

    private static func livePhotoResult(_ photo: PHLivePhoto?, info: [AnyHashable: Any]?, network: Bool) -> LibraryLivePhotoResult? {
        if info?[PHImageCancelledKey] as? Bool == true { return .failure }
        let error = info?[PHImageErrorKey] as? NSError
        let needsNetwork = error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.networkAccessRequired.rawValue
        let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
        if !network && (needsNetwork || (info?[PHImageResultIsInCloudKey] as? Bool == true && (photo == nil || degraded))) {
            return .cloud
        }
        if error?.domain == PHPhotosErrorDomain && error?.code == PHPhotosError.Code.missingResource.rawValue {
            return .missingResource
        }
        if error != nil { return .failure }
        if degraded { return nil }
        guard let photo else { return .failure }
        return .photo(photo)
    }

    func cancel(_ request: Int32) {
        guard let pending = requests.removeValue(forKey: request) else { return }
        pending.cancelled = true
        pending.operation.cancel()
        if let nativeID = pending.nativeID { access.cancel(nativeID) }
    }

    var supportsNativeRatings: Bool { PhotoKitRating.isSupported }

    func setFavorites(_ favorite: Bool, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) {
        performProductionWrite(items: items, completion: completion) { assets in
            for asset in assets {
                PHAssetChangeRequest(for: asset).isFavorite = favorite
            }
        }
    }

    func setNativeRatings(_ rating: Int, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) {
        guard PhotoKitRating.isSupported, (0...5).contains(rating) else { completion(false); return }
        performProductionWrite(items: items, completion: completion) { assets in
            try PhotoKitRating.apply(rating, to: assets)
        }
    }

    func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool {
        checkedAssets(items, operation: operation) != nil
    }

    private func checkedAssets(_ items: [LibraryImageItem], operation: PHAssetEditOperation?) -> [PHAsset]? {
        Self.checkedAssets(items, operation: operation, access: access)
    }

    private static func checkedAssets(_ items: [LibraryImageItem], operation: PHAssetEditOperation?, access: PhotoKitAccess) -> [PHAsset]? {
        guard LibraryPermission(access.status) == .allowed, !items.isEmpty else { return nil }
        let ids = items.map(\.id)
        guard !ids.contains(""), Set(ids).count == ids.count else { return nil }
        let fetched = access.assets(ids: ids)
        guard fetched.count == items.count else { return nil }
        var byID = [String: PHAsset]()
        for index in 0..<fetched.count {
            let asset = fetched.object(at: index)
            guard !asset.isHidden, asset.mediaType == .image || asset.mediaType == .video else { return nil }
            if let operation, !asset.canPerform(operation) { return nil }
            if operation == .content {
                guard asset.mediaType == .image, asset.playbackStyle == .image, !asset.mediaSubtypes.contains(.photoLive) else { return nil }
            }
            byID[asset.localIdentifier] = asset
        }
        var ordered = [PHAsset]()
        for item in items {
            guard let asset = byID[item.id], LibraryImageItem(asset: asset) == item else { return nil }
            ordered.append(asset)
        }
        return LibraryPermission(access.status) == .allowed ? ordered : nil
    }

    func performProductionWrite(items: [LibraryImageItem], completion: @escaping (Bool) -> Void,
                                changes: @escaping ([PHAsset]) throws -> Void) {
        SystemPhotoLibraryEditing.writes.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result {
                guard canPerform(.properties, on: items) else { throw CocoaError(.fileWriteNoPermission) }
                try access.transact { [self] in
                    guard let assets = checkedAssets(items, operation: .properties) else { throw CocoaError(.fileWriteNoPermission) }
                    try changes(assets)
                }
            }
            DispatchQueue.main.async {
                defer { SystemPhotoLibraryEditing.writes.leave() }
                switch result {
                case .success: completion(true)
                case .failure: completion(false)
                }
            }
        }
    }

    func observe(_ changed: @escaping (Set<String>?) -> Void) {
        self.changed = changed
        registerObserverIfNeeded(permission)
    }

    func invalidateLoadCache() {
        loadCacheRevision &+= 1
        cachedLoad = nil
    }

    func observeAvailability(_ changed: @escaping () -> Void) {
        stopAvailabilityObservation()
        let observer = PhotoLibraryAvailabilityRelay(changed)
        availabilityObserver = observer
        access.registerAvailabilityObserver(observer)
    }

    func stopAvailabilityObservation() {
        if let availabilityObserver { access.unregisterAvailabilityObserver(availabilityObserver) }
        availabilityObserver = nil
    }

    private func registerObserverIfNeeded(_ permission: LibraryPermission) {
        guard changed != nil, observer == nil, permission == .allowed else { return }
        let observer = LibraryChangeObserver { [weak self, generation] change in
            guard let self, self.generation == generation else { return }
            self.refreshSearchIndexSource(synchronizeChanges: true)
            var changedIDs: Set<String>?
            if self.access.status == .authorized, let snapshot = self.observedSnapshot, let result = snapshot.result {
                let details = change.changeDetails(for: result)
                if details == nil && self.loadOperation == nil && snapshot.cleanupHistory?.isCurrent() != false &&
                    !snapshot.collections.contains(where: { change.changeDetails(for: $0) != nil }) {
                    return
                }
                if let details, details.hasIncrementalChanges, details.removedIndexes?.isEmpty != false {
                    changedIDs = Set(details.changedObjects.map(\.localIdentifier))
                } else if details == nil && self.loadOperation == nil {
                    // Only the album menu changed.
                    changedIDs = []
                }
            }
            self.invalidateLoadCache()
            self.invalidateCachedNames()
            self.changed?(changedIDs)
        }
        self.observer = observer
        access.register(observer)
        refreshSearchIndexSource()
    }

    func searchIndexSourceForScan() -> PhotoSearchIndex.OpenSource? {
        refreshSearchIndexSource(synchronizeChanges: true)
        return photoSearchIndexSource
    }

    private func refreshSearchIndexSource(synchronizeChanges: Bool = false) {
        guard observer != nil, let photoSearchIndex else { return }
        let identifier = permission == .allowed ? access.searchLibraryIdentifier : nil
        let source = identifier.flatMap { identifier in
            identifier.isEmpty ? nil : PhotoSearchIndex.Source.photos(identifier)
        }
        let changedSource = source != photoSearchIndexSource?.source
        if changedSource {
            photoSearchIndexSource?.close()
            photoSearchIndexSource = source.map(photoSearchIndex.open)
        }
        if (changedSource || synchronizeChanges), let identifier, let lease = photoSearchIndexSource {
            Task(priority: .utility) { [access] in
                try? await lease.synchronizePhotos { token in
                    try access.photosIndexChanges(since: token, libraryIdentifier: identifier)
                }
            }
        }
    }

    private func invalidateCachedNames() {
        cachedNames.removeAll()
        nameCacheGeneration &+= 1
    }

    func stop() {
        stopAvailabilityObservation()
        photoSearchIndexSource?.close()
        photoSearchIndexSource = nil
        invalidateCachedNames()
        generation &+= 1
        loadOperation?.cancel()
        loadOperation = nil
        for id in requests.keys { cancel(id) }
        changed = nil
        observedSnapshot = nil
        cachedLoad = nil
        if let observer { access.unregister(observer) }
        observer = nil
    }
}
