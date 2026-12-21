import Foundation
import ImageIO

struct ImageItem {
    let url: URL
    var pixelSize: CGSize?
    var modified: Date?
    var created: Date?
    var fileSize: Int = 0
    /// EXIF 拍摄时间；nil 表示尚未读取，读过但没有则回落为修改时间
    var captureDate: Date?
    /// 挑片标记（访达标签「epicz」）
    var marked = false
    /// 星级；nil 表示还没读过
    var rating: Int?
    /// 访达颜色标签（红橙黄绿蓝紫灰），和挑片标记、星级各管各的
    var tagColors = TagColorSet()
    /// 放进这个文件夹的时间（访达的「添加日期」）；拷卡、下载、拖进来的时间，和拍摄、修改时间都不一样
    var added: Date?
    var fileID: UInt64?
    var changed: Date?
    var thumbnailStamp: FolderWatcher.Stamp? {
        FolderWatcher.Stamp(modified: modified, size: fileSize, fileID: fileID, changed: changed)
    }
}

/// 「只看」筛选：已标记，或某个星级以上
enum PhotoFilter: Equatable {
    case marked
    case minRating(Int)
    /// 带某种访达颜色标签
    case colorTag(TagColor)
    #if FLIPIC_PRO
    /// Pro：按内容查找的结果，列表按分数从高到低排
    case content(ContentMatch)
    /// Pro：按客户文件名清单匹配的结果（按无扩展名主路径匹配，同名 RAW+JPG 自动成对）
    case nameList(Set<String>, Int)
    #endif

    func matches(_ item: ImageItem) -> Bool {
        switch self {
        case .marked: return item.marked
        case .minRating(let n): return (item.rating ?? 0) >= n
        case .colorTag(let c): return item.tagColors.contains(c)
        #if FLIPIC_PRO
        case .content(let m): return m.scores[item.url] != nil
        case .nameList(let keys, _): return keys.contains(item.url.deletingPathExtension().path)
        #endif
        }
    }
}

enum SortKey: Int, CaseIterable {
    // 原始值存在偏好设置里，新加的只能往后排；菜单里的顺序看 menuOrder
    case name, captureDate, modified, created, size, added

    /// 菜单和设置里的顺序：「添加时间」跟在「创建时间」后面
    static let menuOrder: [SortKey] = [.name, .captureDate, .modified, .created, .added, .size]

    /// 各排序方式的自然方向（与 Finder 一致）：名称 A→Z，时间新的在前，大小大的在前
    var largestFirst: Bool { self != .name }

    var title: String {
        switch self {
        case .name: return L10n.t("sort.name", "文件名")
        case .captureDate: return L10n.t("sort.captureDate", "拍摄时间")
        case .modified: return L10n.t("sort.modified", "修改时间")
        case .created: return L10n.t("sort.created", "创建时间")
        case .size: return L10n.t("sort.size", "文件大小")
        case .added: return L10n.t("sort.added", "添加时间")
        }
    }
}

/// The date field used to position a folder on its timeline.
enum FolderDateGroupKey: Equatable {
    case captureDate
    case modified
}

/// A day-sized section of the current folder projection. Indices remain in the
/// folder's existing sort order so a timeline never changes navigation order.
struct FolderDateGroup: Equatable {
    let date: Date?
    let indices: [Int]
    let title: String?

    init(date: Date?, indices: [Int], title: String? = nil) {
        self.date = date
        self.indices = indices
        self.title = title
    }

    var firstIndex: Int { indices[0] }
    var isUnknownDate: Bool { date == nil }
}

/// 文件夹里的图片列表与当前位置
final class FolderModel {
    static var mergeRawJPEG: Bool {
        get { UserDefaults.standard.bool(forKey: "mergeRawJPEG") }
        set { UserDefaults.standard.set(newValue, forKey: "mergeRawJPEG") }
    }

    private struct Pair {
        let jpeg: URL
        let raw: URL
    }

    private var baseItems: [ImageItem] = []
    private var photoSearchMatches: Set<URL>?
    var hasCleanupSearchScope: Bool { photoSearchMatches != nil }
    private var photoSearchItems: [ImageItem]?
    private var searchOffsets: [URL: Int]?
    private var searchOrder = [Int]()
    private var searchRequest: UUID?
#if DEBUG
    func seedSearchBenchmark(_ urls: [URL]) {
        baseItems = urls.map { ImageItem(url: $0) }
    }
#endif
    var items: [ImageItem] { photoSearchItems ?? baseItems }
    private(set) var index: Int = 0
    /// 筛选或有藏起来的文件时存着完整列表，items 只是其中显示的；nil 表示显示全部
    private var unfiltered: [ImageItem]?
    private(set) var filter: PhotoFilter?
    /// 不单独显示的文件（JPG 和 RAW 合并显示时藏起来的那一张），仍在整个文件夹的列表里
    private(set) var hidden: Set<URL> = []
    private var pairs: [URL: Pair] = [:]
    private var knownPairs: [URL: Pair] = [:]
    private var rawCounts: [String: Int] = [:]
    /// 打开的文件夹；照片全被删光了也还记着，别处再放进来能接着显示
    private(set) var folderURL: URL?
    private(set) var listingFailed = false
    private(set) var membershipRevision = 0
    private let photoSearchIndex: PhotoSearchIndex?
    private(set) var photoSearchIndexSource: PhotoSearchIndex.OpenSource?
    /// 当前目录里已存在的 .xmp 旁车文件无扩展名小写集合（列目录时顺带收集，0 额外磁盘探测）
    private(set) var xmpStems: Set<String> = []
    private(set) var xmpFiles: [String: URL] = [:]
    private var ambiguousXMPStems: Set<String> = []
    private var listedSidecars: [URL] = []
    private var literalStems: [String: Set<String>] = [:]
    private var countRevision = 0
    private var markedCountCache: (revision: Int, value: Int)?
    private var matchingCountCache: (revision: Int, filter: PhotoFilter?, value: Int)?

    var knownPhotoFiles: [URL] { allItems.map(\.url) + listedSidecars }

    init(photoSearchIndex: PhotoSearchIndex? = nil) {
        self.photoSearchIndex = photoSearchIndex
    }

    func hasSidecar(for url: URL) -> Bool { xmpStems.contains(Rating.sidecarStem(for: url)) }
    func noteSidecarPresent(for url: URL) { xmpStems.insert(Rating.sidecarStem(for: url)) }

    private func recordSidecars(_ files: [URL]) {
        listedSidecars = files
        xmpStems = Set(files.map(Rating.sidecarStem))
        let groups = Dictionary(grouping: files, by: Rating.sidecarStem)
        xmpFiles = groups.compactMapValues { $0.count == 1 ? $0.first : nil }
        ambiguousXMPStems = Set(groups.compactMap { $0.value.count > 1 ? $0.key : nil })
    }

    /// 排序方式与方向，跨启动记住；sortReversed 是在该方式自然方向上反过来。
    /// 跟随访达时用 finderSort，不动记住的那个；指定一种排序方式就不再跟随访达
    var sortKey: SortKey {
        get { activeFinder?.key ?? SortKey(rawValue: UserDefaults.standard.integer(forKey: "sortKey")) ?? .name }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "sortKey")
            Self.followsFinder = false
            finderSort = nil
        }
    }
    /// 跟随访达时点「倒序」只对这个文件夹有效，下次打开文件夹又按访达的
    var sortReversed: Bool {
        get { activeFinder?.reversed ?? UserDefaults.standard.bool(forKey: "sortReversed") }
        set {
            if activeFinder != nil { finderSort?.reversed = newValue }
            else { UserDefaults.standard.set(newValue, forKey: "sortReversed") }
        }
    }

    /// 跟随访达的排序：从没选过排序方式的默认跟随，选过的照旧
    static var followsFinder: Bool {
        get {
            let d = UserDefaults.standard
            return d.object(forKey: "sortFollowsFinder") as? Bool ?? (d.object(forKey: "sortKey") == nil)
        }
        set { UserDefaults.standard.set(newValue, forKey: "sortFollowsFinder") }
    }
    /// 跟随访达时，当前文件夹在访达里的排序
    private(set) var finderSort: FinderSort.Order?
    /// 别的窗口里改成了指定排序时，这个窗口也不再按访达的
    private var activeFinder: FinderSort.Order? { finderSort.flatMap { Self.followsFinder ? $0 : nil } }

    /// 打开文件夹、改了设置时重新读一次访达的排序
    func refreshFinderSort() {
        finderSort = Self.followsFinder ? folderURL.map(FinderSort.resolve) : nil
    }

    var count: Int { items.count }
    var current: ImageItem? { items.isEmpty ? nil : items[index] }

    var markedOnly: Bool { filter == .marked }
    /// 整个文件夹的列表，不受筛选影响
    var allItems: [ImageItem] { unfiltered ?? baseItems }
    /// 整个文件夹的张数，不受筛选影响；合并显示的一对算一张
    var totalCount: Int { (unfiltered?.count ?? baseItems.count) - hidden.count }
    var markedCount: Int {
        if let cache = markedCountCache, cache.revision == countRevision { return cache.value }
        let value = visibleItems(allItems, matching: .marked).count
        markedCountCache = (countRevision, value)
        return value
    }
    /// 整个文件夹里符合当前筛选条件的张数
    var matchingCount: Int {
        if let cache = matchingCountCache, cache.revision == countRevision, cache.filter == filter { return cache.value }
        let value = filter.map { visibleItems(allItems, matching: $0).count } ?? baseItems.count
        matchingCountCache = (countRevision, filter, value)
        return value
    }
    /// 还没读过星级的文件
    var urlsMissingRating: [URL] { allItems.filter { $0.rating == nil }.map(\.url) }

    /// The date field used by the folder timeline. A timeline is shown only
    /// for the two date-based folder sorts.
    var timelineDateKey: FolderDateGroupKey? {
        switch sortKey {
        case .captureDate: return .captureDate
        case .modified: return .modified
        default: return nil
        }
    }

    /// Groups the current visible projection by local calendar day. Unknown
    /// dates are kept in one group at the position where they occur in the
    /// current sort order.
    func dateGroups(for key: FolderDateGroupKey) -> [FolderDateGroup] {
        Self.dateGroups(in: items, for: key)
    }

    static func dateGroups(in items: [ImageItem], for key: FolderDateGroupKey,
                           calendar: Calendar = .current) -> [FolderDateGroup] {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = .current
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        var dates: [Date?] = []
        var groupedIndices: [[Int]] = []
        var positions: [DateComponents: Int] = [:]
        var unknownIndices: [Int] = []
        for (index, item) in items.enumerated() {
            let value: Date?
            switch key {
            case .captureDate: value = item.captureDate
            case .modified: value = item.modified
            }
            let day = value.map { calendar.dateComponents([.calendar, .era, .year, .month, .day], from: $0) }
            guard let day else {
                unknownIndices.append(index)
                continue
            }
            if let existing = positions[day] {
                groupedIndices[existing].append(index)
            } else {
                positions[day] = groupedIndices.count
                dates.append(calendar.startOfDay(for: value!))
                groupedIndices.append([index])
            }
        }
        var result = zip(dates, groupedIndices).map {
            FolderDateGroup(date: $0.0, indices: $0.1, title: $0.0.map(formatter.string(from:)))
        }
        if !unknownIndices.isEmpty {
            result.append(FolderDateGroup(date: nil, indices: unknownIndices,
                                          title: L10n.t("timeline.unknownDate", "Unknown date")))
        }
        return result
    }

    /// 改列表里某个文件的信息，两份列表一起改
    private func update(_ url: URL, _ change: (inout ImageItem) -> Void) {
        updateItems(where: { $0.url == url }, applying: change)
    }

    private func updateItems(where matches: (ImageItem) -> Bool, applying change: (inout ImageItem) -> Void) {
        func apply(to list: inout [ImageItem]) {
            for index in list.indices where matches(list[index]) { change(&list[index]) }
        }
        apply(to: &baseItems)
        if var searchItems = photoSearchItems {
            apply(to: &searchItems)
            photoSearchItems = searchItems
        }
        if var all = unfiltered {
            apply(to: &all)
            unfiltered = all
        }
        invalidateCountCache()
    }

    private func invalidateCountCache() {
        countRevision &+= 1
        markedCountCache = nil
        matchingCountCache = nil
    }

    func setMarked(_ on: Bool, url: URL) { update(url) { $0.marked = on } }
    func setRating(_ rating: Int?, url: URL) { update(url) { $0.rating = rating } }
    func setTagColors(_ colors: TagColorSet, url: URL) { update(url) { $0.tagColors = colors } }

    /// Apply one completed metadata batch with one pass per projection. A
    /// single-file update remains available for interactive edits above.
    @discardableResult
    func applyRatingMetadata(_ values: [(url: URL, rating: Int?, label: TagColor?)]) -> Bool {
        guard !values.isEmpty else { return false }
        let updates = Dictionary(uniqueKeysWithValues: values.map { ($0.url, ($0.rating, $0.label)) })
        var tagChanged = false
        func apply(to list: inout [ImageItem]) {
            for index in list.indices {
                guard let (rating, label) = updates[list[index].url] else { continue }
                list[index].rating = rating
                if let label, !list[index].tagColors.contains(label) {
                    list[index].tagColors = list[index].tagColors.with(label, on: true)
                    tagChanged = true
                }
            }
        }
        apply(to: &baseItems)
        if var searchItems = photoSearchItems {
            apply(to: &searchItems)
            photoSearchItems = searchItems
        }
        if var all = unfiltered {
            apply(to: &all)
            unfiltered = all
        }
        invalidateCountCache()
        return tagChanged
    }
    /// 这些文件现在各有哪几种颜色标签（一次扫整个列表）
    func tagColors(for urls: [URL]) -> [URL: TagColorSet] {
        let want = Set(urls)
        var map: [URL: TagColorSet] = [:]
        for item in allItems where want.contains(item.url) { map[item.url] = item.tagColors }
        return map
    }

    /// 移动走的文件从列表里拿掉；当前这张被拿掉时停在原位置的下一张
    func remove(urls: Set<URL>) {
        membershipRevision &+= 1
        let cur = current?.url
        let oldIndex = index
        if Self.mergeRawJPEG {
            let survivor = cur.flatMap { urls.contains($0) ? pairPartner(of: $0) : $0 }
                .flatMap { urls.contains($0) ? nil : $0 }
            rebuildPairs(allItems.filter { !urls.contains($0.url) }, keeping: survivor)
            if survivor == nil { index = min(oldIndex, max(items.count - 1, 0)) }
            return
        }
        baseItems.removeAll { urls.contains($0.url) }
        resetSearchOffsets()
        photoSearchItems?.removeAll { urls.contains($0.url) }
        unfiltered?.removeAll { urls.contains($0.url) }
        hidden.subtract(urls)
        invalidateCountCache()
        if let cur, !urls.contains(cur) {
            index = items.firstIndex { $0.url == cur } ?? 0
        } else {
            index = min(oldIndex, max(items.count - 1, 0))
        }
        updateKnownPairs(allItems)
    }

    @discardableResult
    func setMarkedOnly(_ on: Bool) -> Bool { setFilter(on ? .marked : nil) }

    var photoSearchCandidates: [URL] {
        Array(baseItems.lazy.map(\.url).filter { !Video.isVideo($0) })
    }

    func setPhotoSearchMatches(_ urls: [URL]?, keeping preferredURL: URL? = nil) {
        let currentURL = preferredURL ?? current?.url
        frozenSearch = nil
        photoSearchMatches = urls.map(Set.init)
        projectPhotoSearchMatches()
        invalidateCountCache()
        index = currentURL.flatMap { index(of: $0) } ?? 0
    }

    private func resetSearchOffsets() {
        searchOffsets = nil
        searchOrder = []
        searchRequest = nil
    }

    /// A deferred edit can skip publications. Rebuild from the cumulative hits
    /// whenever the previous publication or the folder order no longer matches.
    func applySearchPublication(_ urls: [URL], delta: (id: UUID, previous: Int, added: [URL]), keeping focus: URL?) {
        if searchOffsets == nil {
            var offsets = [URL: Int]()
            offsets.reserveCapacity(baseItems.count)
            for (i, item) in baseItems.enumerated() where !Video.isVideo(item.url) { offsets[item.url] = i }
            searchOffsets = offsets
        }
        let extending = searchRequest == delta.id && photoSearchMatches?.count == delta.previous
        let incoming = extending ? delta.added : urls
        guard let offsets = searchOffsets else { return }
        var added = [Int]()
        added.reserveCapacity(incoming.count)
        for url in incoming {
            guard let position = offsets[url] else {
                // A changed RAW/JPEG representative needs the pair-aware projection.
                setPhotoSearchMatches(urls, keeping: focus)
                return
            }
            added.append(position)
        }
        if !extending { searchOrder = []; photoSearchMatches = [] }
        frozenSearch = nil
        searchRequest = delta.id
        photoSearchMatches?.formUnion(incoming)
        added.sort()
        var order = [Int]()
        order.reserveCapacity(searchOrder.count + added.count)
        var i = 0
        for position in added {
            while i < searchOrder.count && searchOrder[i] < position {
                order.append(searchOrder[i]); i += 1
            }
            order.append(position)
        }
        order.append(contentsOf: searchOrder[i...])
        searchOrder = order
        photoSearchItems = order.map { baseItems[$0] }
        invalidateCountCache()
        index = focus.flatMap { index(of: $0) } ?? 0
    }

    private func projectPhotoSearchMatches() {
        resetSearchOffsets()
        if let frozenSearch {
            let byURL = Dictionary(uniqueKeysWithValues: baseItems.map { ($0.url, $0) })
            photoSearchItems = frozenSearch.compactMap { original in
                guard let item = byURL[original.url], item.thumbnailStamp == original.thumbnailStamp else { return nil }
                return item
            }
            return
        }
        photoSearchItems = photoSearchMatches.map { matches in
            baseItems.filter { item in
                guard !Video.isVideo(item.url) else { return false }
                return matches.contains(item.url) || pairPartner(of: item.url).map(matches.contains) == true
            }
        }
    }

    /// 换筛选条件（nil 显示全部）。当前这张不符合就跳到它后面第一张符合的；一张都不符合返回 false、列表不变。
    /// 筛选中取消标记或改了星级的照片先留在列表里，下次切换时才拿掉，免得看着看着画面突然换了
    @discardableResult
    func setFilter(_ f: PhotoFilter?) -> Bool {
        let all = allItems
        if let f, visibleItems(all, matching: f).isEmpty { return false }
        let cur = current?.url
        filter = f
        rebuild(all, keeping: cur)
        invalidateCountCache()
        return true
    }

    /// 换一组藏起来的文件；keeping 指定的文件要是被藏了，就停在它后面第一张显示的
    func setHidden(_ h: Set<URL>, keeping: URL? = nil) {
        let all = allItems
        let cur = keeping ?? current?.url
        hidden = h
        rebuild(all, keeping: cur)
        invalidateCountCache()
    }

    func pairPartner(of url: URL) -> URL? {
        pairs[url].map { url == $0.jpeg ? $0.raw : $0.jpeg }
    }

    func ratingPartner(of url: URL) -> URL? {
        knownPairs[url].map { url == $0.jpeg ? $0.raw : $0.jpeg }
    }

    func allowsSidecar(for url: URL) -> Bool {
        let stem = Rating.sidecarStem(for: url)
        guard !ambiguousXMPStems.contains(stem) else { return false }
        if let sidecar = xmpFiles[stem] {
            let sidecarStem = RawFileSafety.exactStem(sidecar)
            if sidecarStem != RawFileSafety.exactStem(url), literalStems[stem]?.contains(sidecarStem) == true { return false }
        }
        let rawCount = rawCounts[stem, default: 0]
        return rawCount == 0 || (rawCount == 1 && (CleanupUnit.isRaw(url) || ratingPartner(of: url) != nil))
    }

    func index(of url: URL) -> Int? {
        let shown = hidden.contains(url) ? pairPartner(of: url) : url
        if let shown, let offsets = searchOffsets, let target = offsets[shown], searchRequest != nil {
            var low = 0, high = searchOrder.count
            while low < high {
                let mid = (low + high) / 2
                if searchOrder[mid] < target { low = mid + 1 } else { high = mid }
            }
            return low < searchOrder.count && searchOrder[low] == target ? low : nil
        }
        return items.firstIndex { $0.url == shown }
    }

    @discardableResult
    func switchPairMember() -> Bool {
        guard let shown = current?.url, let partner = pairPartner(of: shown),
              let baseIndex = baseItems.firstIndex(where: { $0.url == shown }),
              let item = allItems.first(where: { $0.url == partner }) else { return false }
        hidden.remove(partner)
        hidden.insert(shown)
        baseItems[baseIndex] = item
        if photoSearchMatches != nil {
            projectPhotoSearchMatches()
            index = index(of: partner) ?? min(index, max(items.count - 1, 0))
        }
        invalidateCountCache()
        return true
    }

    func refreshPairing() {
        rebuildPairs(allItems, keeping: current?.url)
    }

    private func rebuildPairs(_ all: [ImageItem], keeping current: URL?, preferring explicit: Set<URL> = []) {
        membershipRevision &+= 1
        let previous = pairs
        let previousHidden = hidden
        pairs = [:]
        hidden = []
        updateKnownPairs(all)
        if Self.mergeRawJPEG {
            pairs = knownPairs
            for (url, pair) in pairs where url == pair.jpeg {
                let jpeg = pair.jpeg, raw = pair.raw
                let wasShowingRaw = previous[jpeg]?.raw == raw && previousHidden.contains(jpeg)
                let explicitlyOpenedRaw = explicit.contains(raw) && !explicit.contains(jpeg)
                hidden.insert(current == raw || (current != jpeg && (wasShowingRaw || explicitlyOpenedRaw)) ? jpeg : raw)
            }
        }
        rebuild(all, keeping: current)
    }

    private func updateKnownPairs(_ all: [ImageItem]) {
        let candidates = all.map(\.url).filter {
            !$0.hasDirectoryPath && (CleanupUnit.isRaw($0) || RawFileSafety.jpegAliases.contains($0.pathExtension.lowercased()))
        }
        knownPairs = [:]
        rawCounts = [:]
        literalStems = [:]
        for item in all where !item.url.hasDirectoryPath {
            literalStems[RawFileSafety.stem(item.url), default: []].insert(RawFileSafety.exactStem(item.url))
        }
        for (stem, files) in Dictionary(grouping: candidates, by: RawFileSafety.stem) {
            rawCounts[stem] = files.filter(CleanupUnit.isRaw).count
            if let match = RawFileSafety.uniquePair(in: files) {
                let pair = Pair(jpeg: match.jpeg, raw: match.raw)
                knownPairs[match.jpeg] = pair
                knownPairs[match.raw] = pair
            }
        }
    }

    func withHiddenPartners(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return (urls + urls.compactMap(pairPartner)).filter { seen.insert($0).inserted }
    }

    /// Rebuild a private snapshot so a retry cannot change the viewer's selection or pairing.
    func cleanupSnapshot() -> () -> FolderModel? {
        let directory = folderURL, matches = photoSearchMatches, activeFilter = filter, order = finderSort
        let frozen = frozenSearch
        let versions = frozen == nil ? [:] : Dictionary(uniqueKeysWithValues: allItems.map { ($0.url, $0.thumbnailStamp) })
        let partners = frozen == nil ? [:] : knownPairs
        return {
            guard let directory else { return nil }
            let scan = Self.scan(folderURL: directory, knownItems: [])
            guard !scan.listingFailed else { return nil }
            let fresh = FolderModel()
            fresh.folderURL = directory
            fresh.recordSidecars(scan.sidecars ?? [])
            var items = scan.added
            switch activeFilter {
            case .minRating, .colorTag:
                fresh.updateKnownPairs(items)
                for i in items.indices {
                    let url = items[i].url
                    let info = Rating.readBoth(url, hasSidecar: fresh.allowsSidecar(for: url) && fresh.hasSidecar(for: url),
                                               sidecar: fresh.xmpFiles[Rating.sidecarStem(for: url)])
                    items[i].rating = info.rating
                    if let label = info.label { items[i].tagColors = items[i].tagColors.with(label, on: true) }
                }
            default: break
            }
            fresh.filter = activeFilter
            fresh.photoSearchMatches = matches
            fresh.finderSort = order
            fresh.rebuildPairs(items, keeping: nil)
            if let frozen {
                let byURL = Dictionary(uniqueKeysWithValues: items.map { ($0.url, $0) })
                fresh.frozenSearch = frozen.filter { item in
                    guard let stamp = item.thumbnailStamp, byURL[item.url]?.thumbnailStamp == stamp else { return false }
                    let old = partners[item.url], new = fresh.knownPairs[item.url]
                    guard old?.jpeg == new?.jpeg, old?.raw == new?.raw else { return false }
                    guard let new else { return true }
                    return [new.jpeg, new.raw].allSatisfy { url in
                        guard let stamp = byURL[url]?.thumbnailStamp else { return false }
                        return versions[url] == stamp
                    }
                }
            }
            fresh.resort(keeping: nil)
            return fresh
        }
    }

    func cleanupUnits() -> [CleanupUnit] {
        let byURL = Dictionary(uniqueKeysWithValues: allItems.filter { knownPairs[$0.url] != nil }.map { ($0.url, $0) })
        var seen = Set<URL>()
        return items.filter { !Video.isVideo($0.url) }.compactMap { shown in
            if let pair = knownPairs[shown.url], let jpeg = byURL[pair.jpeg], let raw = byURL[pair.raw] {
                guard seen.insert(pair.jpeg).inserted else { return nil }
                return CleanupUnit(primary: jpeg.url, companions: [raw.url],
                                   fileSize: jpeg.fileSize + raw.fileSize, modified: jpeg.modified)
            }
            return CleanupUnit(primary: shown.url, companions: [], fileSize: shown.fileSize, modified: shown.modified)
        }
    }

    private func visibleItems(_ all: [ImageItem], matching filter: PhotoFilter?) -> [ImageItem] {
        guard !pairs.isEmpty else {
            return all.filter { !hidden.contains($0.url) && (filter?.matches($0) ?? true) }
        }
        let byURL = Dictionary(uniqueKeysWithValues: all.filter { pairs[$0.url] != nil }.map { ($0.url, $0) })
        return all.compactMap { item in
            guard let pair = pairs[item.url] else { return (filter?.matches(item) ?? true) ? item : nil }
            guard item.url == pair.jpeg, let raw = byURL[pair.raw],
                  filter == nil || filter?.matches(item) == true || filter?.matches(raw) == true else { return nil }
            return hidden.contains(pair.jpeg) ? raw : item
        }
    }

    private func rebuild(_ all: [ImageItem], keeping cur: URL?) {
        invalidateCountCache()
        if filter == nil && hidden.isEmpty {
            baseItems = all
            unfiltered = nil
        } else {
            unfiltered = all
            baseItems = visibleItems(all, matching: filter)
            #if FLIPIC_PRO
            if case .content(let m) = filter { baseItems = m.ranked(baseItems) }
            #endif
        }
        projectPhotoSearchMatches()
        if let cur, let selected = index(of: cur) {
            index = selected
            return
        }
        guard let cur, let start = all.firstIndex(where: { $0.url == cur }) else {
            index = 0
            return
        }
        let order = Array(all[start...]) + Array(all[..<start])
        let shown = Set(items.map(\.url))
        let target = order.lazy.map(\.url).first { shown.contains($0) }
        index = target.flatMap { index(of: $0) } ?? 0
    }

    /// 按拍摄时间排序但还有文件没读 EXIF
    var needsCaptureDates: Bool {
        sortKey == .captureDate && items.contains { $0.captureDate == nil }
    }

    private static let resourceKeys: [URLResourceKey] = fastResourceKeys + [.tagNamesKey, .addedToDirectoryDateKey]
    /// exFAT / FAT / NTFS / 网络盘没有原生扩展属性与 addedDate，只取原生目录项里的修改时间/创建时间/大小，避免触发 AppleDouble (._*) 寻道
    private static let fastResourceKeys: [URLResourceKey] = FolderWatcher.Stamp.resourceKeys + [.creationDateKey]

    private static func enumerationKeys(for folderURL: URL) -> (keys: [URLResourceKey], skipTags: Bool) {
        if Volumes.skipsFinderTags(for: folderURL) { return (fastResourceKeys, true) }
        return (resourceKeys, false)
    }

    static func openEnumerationKeys(for folderURL: URL) -> [URLResourceKey] {
        enumerationKeys(for: folderURL).keys
    }

    /// 传文件夹则列出其中全部图片；传文件则打开其所在文件夹并定位到该文件
    @discardableResult
    func open(url: URL, preferring explicit: Set<URL> = [], listedEntries: [URL]? = nil) -> Bool {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        // 文件夹与目标文件统一用规整后的路径，否则 /private/tmp 与 /tmp 会被当成两个文件
        let std = url.standardizedFileURL
        let folderURL = isDir.boolValue ? std : std.deletingLastPathComponent()
        let target: URL? = isDir.boolValue ? nil : std
        let (keys, skipTags) = Self.enumerationKeys(for: folderURL)
        let allEntries: [URL]
        if let listedEntries {
            allEntries = listedEntries
            listingFailed = false
        } else {
            do {
                allEntries = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: keys,
                                                                         options: [.skipsHiddenFiles])
                listingFailed = false
            } catch {
                listingFailed = true
                VolumeRecovery.verifyFailure(error, folder: folderURL)
                // An individual file grant may not allow listing its parent.
                guard let target, FileManager.default.isReadableFile(atPath: target.path) else { return false }
                allEntries = []
            }
        }
        // 同一个文件夹重新列（批量改名后）时，跟随访达下手动点的倒序留着
        let previous = self.folderURL == folderURL ? finderSort : nil
        self.folderURL = folderURL
        // A reload of the same folder keeps its open window protected during renewal.
        let opened = photoSearchIndex?.openFolder(folderURL)
        closePhotoSearchIndexSource()
        photoSearchIndexSource = opened
        refreshFinderSort()
        if let previous, finderSort?.key == previous.key { finderSort = previous }

        // 列目录时一并取回时间、大小，并顺带收集现有 .xmp 旁车名（零额外磁盘探测）
        let keySet = Set(keys)
        var sidecars: [URL] = []
        var rawEntries: [URL] = []
        rawEntries.reserveCapacity(allEntries.count)
        for u in allEntries {
            let name = u.lastPathComponent
            if !u.hasDirectoryPath, u.pathExtension.lowercased() == "xmp" {
                sidecars.append(folderURL.appendingPathComponent(name, isDirectory: false))
            } else if Self.isListable(name) {
                rawEntries.append(u)
            }
        }
        recordSidecars(sidecars)
        var prefetched: [URL: URLResourceValues] = [:]
        prefetched.reserveCapacity(rawEntries.count)
        var urls: [URL] = []
        urls.reserveCapacity(rawEntries.count)
        for raw in rawEntries {
            let canonical = folderURL.appendingPathComponent(raw.lastPathComponent, isDirectory: raw.hasDirectoryPath)
            urls.append(canonical)
            if let v = try? raw.resourceValues(forKeys: keySet) { prefetched[canonical] = v }
        }
        if let target, !urls.contains(target) { urls.append(target) }
        urls = Video.dropLiveCompanions(urls)

        // 存储卡上的标记记在这台电脑里（CardMarks），列目录时一并并进来；原生支持标签的卷照常读访达标签
        let card = CardMarks.markedNames(inFolder: folderURL)
        frozenSearch = nil
        photoSearchMatches = nil
        photoSearchItems = nil
        baseItems = urls.map { Self.makeItem($0, prefetched: prefetched[$0], keySet: keySet, skipTags: skipTags, card: card) }
        unfiltered = nil
        filter = nil
        hidden = []
        pairs = [:]
        index = 0
        rebuildPairs(baseItems, keeping: target, preferring: explicit)
        resort(keeping: target)
        return !items.isEmpty
    }

    /// 回到开始页：清空列表
    /// 列表里显示的文件：图片，加上系统能播的视频（设置里可以关）
    static func isListable(_ name: String) -> Bool {
        ImageLoader.isSupportedExtension(name) || (Video.enabled && Video.isVideoName(name))
    }

    private static func makeItem(_ u: URL, prefetched: URLResourceValues? = nil, keySet: Set<URLResourceKey>? = nil,
                                 skipTags: Bool = false, card: Set<String>? = nil) -> ImageItem {
        let v = prefetched ?? (try? u.resourceValues(forKeys: keySet ?? Set(resourceKeys)))
        let tags = skipTags ? nil : v?.tagNames
        return ImageItem(url: u, pixelSize: nil, modified: v?.contentModificationDate,
                         created: v?.creationDate, fileSize: v?.fileSize ?? 0,
                         marked: Marks.isMarked(tagNames: tags) || (card?.contains(CardMarks.normalized(u.lastPathComponent)) ?? false),
                         tagColors: FinderTags.colors(fromTagNames: tags), added: v?.addedToDirectoryDate,
                         fileID: FolderWatcher.Stamp.fileID(in: v, at: u), changed: v?.attributeModificationDate)
    }

    struct DiskChanges {
        var added: [ImageItem] = []
        var missing = Set<URL>()
        var folded = Set<URL>()
        var sidecars: [URL]?
        var listingFailed = false
        var volume: VolumeInfo?
        var stamps: [URL: FolderWatcher.Stamp] = [:]
        var changed: [URL] = []
        var replacements: [URL: ImageItem] = [:]
        var replaced: Set<URL> { Set(replacements.keys) }
    }

    /// The worker only receives a value snapshot. Paging, selecting and rating can continue while it reads.
    static func scan(folderURL: URL, knownItems: [ImageItem], eventPaths: [String]? = nil) -> DiskChanges {
        var result = DiskChanges()
        result.volume = Volumes.cachedInfo(for: folderURL)
        if let eventPaths, let own = FolderWatcher.ownWriteStamps(eventPaths),
           Set(own.keys).isSubset(of: Set(knownItems.map(\.url))) {
            result.stamps = own
            return result
        }
        let (keys, skipTags) = enumerationKeys(for: folderURL)
        let keySet = Set(keys)
        let listed: [URL]?
        do {
            listed = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])
        } catch {
            result.listingFailed = true
            VolumeRecovery.verifyFailure(error, folder: folderURL)
            listed = nil
        }
        var prefetched: [URL: URLResourceValues] = [:]
        var mapped: [URL] = [], present = Set<URL>()
        var sidecars: [URL] = []
        let showVideos = Video.enabled
        for raw in listed ?? [] {
            let name = raw.lastPathComponent
            let url = folderURL.appendingPathComponent(name, isDirectory: raw.hasDirectoryPath)
            present.insert(url)
            if !raw.hasDirectoryPath, raw.pathExtension.lowercased() == "xmp" {
                sidecars.append(url)
            } else if ImageLoader.isSupportedExtension(name) || (showVideos && Video.isVideoName(name)) {
                mapped.append(url)
                prefetched[url] = try? raw.resourceValues(forKeys: keySet)
            }
        }
        let visible = Set(Video.dropLiveCompanions(mapped))
        lazy var card = CardMarks.markedNames(inFolder: folderURL)
        let known = Set(knownItems.map(\.url))
        if listed != nil {
            result.sidecars = sidecars
            let added = visible.subtracting(known)
            if !added.isEmpty {
                result.added = added.sorted { $0.path < $1.path }.map {
                    makeItem($0, prefetched: prefetched[$0], keySet: keySet, skipTags: skipTags, card: card)
                }
            }
        }
        for item in knownItems {
            let url = item.url
            if listed != nil, present.contains(url), !visible.contains(url), Video.isVideo(url) {
                result.folded.insert(url)
                continue
            }
            let stamp: FolderWatcher.Stamp?
            if let values = prefetched[url], let prefetchedStamp = FolderWatcher.Stamp(values: values, at: url) {
                stamp = prefetchedStamp
            } else {
                // A sandbox grant can cover the opened file without allowing its parent to be listed.
                stamp = FolderWatcher.stamp(of: url)
                if listed != nil, !present.contains(url), stamp == nil, RawFileSafety.pathStatus(url) == .vacant {
                    result.missing.insert(url)
                }
            }
            guard let stamp, stamp != item.thumbnailStamp else { continue }
            result.stamps[url] = stamp
            if !FolderWatcher.isOwnWrite(url, stamp) {
                result.changed.append(url)
                if item.fileID == nil || item.fileID != stamp.fileID {
                    result.replacements[url] = makeItem(url, prefetched: prefetched[url], keySet: keySet,
                                                        skipTags: skipTags, card: card)
                }
            }
        }
        return result
    }

    /// Explicit overwrite notifications can arrive while a watcher snapshot is being read.
    func noteOwnWrites(_ urls: [URL]) {
        var stamps: [URL: FolderWatcher.Stamp] = [:]
        for url in urls { stamps[url.standardizedFileURL] = FolderWatcher.stamp(of: url) }
        if !stamps.isEmpty { membershipRevision &+= 1 }
        applyStamps(stamps)
    }

    func applyStamps(_ stamps: [URL: FolderWatcher.Stamp], replacements: [URL: ImageItem] = [:]) {
        guard !stamps.isEmpty else { return }
        updateItems(where: { stamps[$0.url] != nil }) { item in
            if let replacement = replacements[item.url] { item = replacement; return }
            guard let stamp = stamps[item.url] else { return }
            item.modified = stamp.modified
            item.fileSize = stamp.size
            item.fileID = stamp.fileID
            item.changed = stamp.changed
        }
    }

    func applyMembership(_ changes: DiskChanges, removing removed: Set<URL>) {
        if let sidecars = changes.sidecars, sidecars != listedSidecars { recordSidecars(sidecars) }
        if !removed.isEmpty { remove(urls: removed) }
        if !changes.added.isEmpty {
            let cur = current?.url
            rebuildPairs(allItems + changes.added, keeping: cur)
            resort(keeping: cur ?? current?.url)
        }
    }

    #if DEBUG
    func takeModifiedOutside() -> DiskChanges {
        guard let folderURL else { return DiskChanges() }
        let result = Self.scan(folderURL: folderURL, knownItems: allItems)
        applyStamps(result.stamps, replacements: result.replacements)
        return result
    }

    @discardableResult
    func syncWithDisk(removing: Bool) -> DiskChanges {
        let result = takeModifiedOutside()
        applyMembership(result, removing: removing ? result.folded.union(result.missing) : result.folded)
        return result
    }
    #endif

    func closePhotoSearchIndexSource() {
        photoSearchIndexSource?.close()
        photoSearchIndexSource = nil
    }

    func clear() {
        membershipRevision &+= 1
        closePhotoSearchIndexSource()
        folderURL = nil
        baseItems = []
        resetSearchOffsets()
        frozenSearch = nil
        photoSearchMatches = nil
        photoSearchItems = nil
        unfiltered = nil
        filter = nil
        hidden = []
        pairs = [:]
        knownPairs = [:]
        rawCounts = [:]
        xmpStems = []
        xmpFiles = [:]
        ambiguousXMPStems = []
        listedSidecars = []
        literalStems = [:]
        index = 0
    }

    /// 按当前排序方式重排，keeping 指定的文件保持为当前项
    func resort(keeping url: URL?) {
        let key = sortKey
        let desc = key.largestFirst != sortReversed
        func byName(_ a: ImageItem, _ b: ImageItem) -> Bool {
            a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
        func ordered<T: Comparable>(_ x: T, _ y: T, _ a: ImageItem, _ b: ImageItem) -> Bool {
            x == y ? byName(a, b) : x < y
        }
        func less(_ a: ImageItem, _ b: ImageItem) -> Bool {
            switch key {
            case .name: return byName(a, b)
            case .captureDate:
                return ordered(a.captureDate ?? a.modified ?? .distantPast,
                               b.captureDate ?? b.modified ?? .distantPast, a, b)
            case .modified: return ordered(a.modified ?? .distantPast, b.modified ?? .distantPast, a, b)
            case .created: return ordered(a.created ?? .distantPast, b.created ?? .distantPast, a, b)
            case .size: return ordered(a.fileSize, b.fileSize, a, b)
            case .added: return ordered(a.added ?? a.created ?? .distantPast, b.added ?? b.created ?? .distantPast, a, b)
            }
        }
        if pairs.isEmpty {
            baseItems.sort { desc ? less($1, $0) : less($0, $1) }
        } else {
            let anchors = Dictionary(uniqueKeysWithValues: allItems.filter { pairs[$0.url]?.jpeg == $0.url }.map { ($0.url, $0) })
            func anchor(_ item: ImageItem) -> ImageItem {
                pairs[item.url].flatMap { anchors[$0.jpeg] } ?? item
            }
            baseItems.sort { desc ? less(anchor($1), anchor($0)) : less(anchor($0), anchor($1)) }
        }
        unfiltered?.sort { desc ? less($1, $0) : less($0, $1) }
        #if FLIPIC_PRO
        if case .content(let m) = filter { baseItems = m.ranked(baseItems) }
        #endif
        projectPhotoSearchMatches()
        index = url.flatMap { index(of: $0) } ?? 0
    }

    /// 后台读拍摄时间用：返回尚未读取的文件
    func urlsMissingCaptureDate() -> [URL] {
        allItems.filter { $0.captureDate == nil }.map(\.url)
    }

    func setCaptureDates(_ dates: [URL: Date]) {
        updateItems(where: { dates[$0.url] != nil }) {
            $0.captureDate = dates[$0.url]
        }
    }

    /// 只读文件头的 EXIF 拍摄时间，没有则用修改时间
    static func readCaptureDate(url: URL, fallback: Date?) -> Date {
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let raw = (exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String)
                ?? (exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String)
                ?? (tiff?[kCGImagePropertyTIFFDateTime as String] as? String)
            if let raw, let d = exifDateFormatter.date(from: raw) { return d }
        }
        return fallback ?? .distantPast
    }

    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    func go(_ delta: Int) {
        guard !items.isEmpty else { return }
        index = (index + delta + items.count) % items.count
    }

    func jump(to i: Int) {
        guard items.indices.contains(i) else { return }
        index = i
    }

    func url(atOffset offset: Int) -> URL? {
        guard !items.isEmpty else { return nil }
        let i = (index + offset + items.count) % items.count
        return items[i].url
    }

    func setCurrentPixelSize(_ size: CGSize) {
        guard items.indices.contains(index) else { return }
        if let currentURL = current?.url, photoSearchItems != nil {
            update(currentURL) { $0.pixelSize = size }
        } else {
            baseItems[index].pixelSize = size
        }
    }

    func applyRepairs(_ mapping: [URL: URL], stamps: [URL: FolderWatcher.Stamp]) {
        let focus = current.map { mapping[$0.url] ?? $0.url }
        photoSearchMatches = photoSearchMatches.map { Set($0.map { mapping[$0] ?? $0 }) }
        let destinations = Set(mapping.filter { $0.key != $0.value }.values)
        let updated = allItems.compactMap { item -> ImageItem? in
            if destinations.contains(item.url) { return nil }
            guard let url = mapping[item.url], let stamp = stamps[url] else { return item }
            return ImageItem(url: url, pixelSize: item.pixelSize, modified: stamp.modified, created: item.created,
                             fileSize: stamp.size, captureDate: item.captureDate, marked: item.marked, rating: item.rating,
                             tagColors: item.tagColors, added: item.added, fileID: stamp.fileID, changed: stamp.changed)
        }
        rebuildPairs(updated, keeping: focus)
        resort(keeping: focus)
    }

    /// 当前文件已重命名后更新列表中的路径（不重扫目录）
    func renameCurrent(to newName: String) {
        resetSearchOffsets()
        guard items.indices.contains(index) else { return }
        membershipRevision &+= 1
        let old = items[index].url
        update(old) { item in
            item = ImageItem(url: item.url.deletingLastPathComponent().appendingPathComponent(newName),
                             pixelSize: item.pixelSize, modified: item.modified, created: item.created,
                             fileSize: item.fileSize, captureDate: item.captureDate, marked: item.marked, rating: item.rating,
                             tagColors: item.tagColors, added: item.added, fileID: item.fileID, changed: item.changed)
        }
        if Self.mergeRawJPEG { refreshPairing() }
        else { updateKnownPairs(allItems) }
    }

    private var frozenSearch: [ImageItem]?

    func freezeSearch() {
        guard photoSearchMatches != nil, frozenSearch == nil else { return }
        frozenSearch = items
    }

    /// Keep retries on the original versions even if a viewer changes its filter or source.
    func cleanupSource() -> FolderModel {
        guard let frozenSearch else { return self }
        let snapshot = FolderModel()
        snapshot.folderURL = folderURL
        snapshot.filter = filter
        snapshot.finderSort = finderSort
        snapshot.baseItems = allItems
        snapshot.knownPairs = knownPairs
        snapshot.photoSearchMatches = photoSearchMatches
        snapshot.frozenSearch = frozenSearch
        snapshot.photoSearchItems = frozenSearch
        return snapshot
    }

    /// 当前项已移入废纸篓后从列表移除，返回是否还有剩余
    @discardableResult
    func removeCurrent() -> Bool {
        guard let url = current?.url else { return false }
        remove(urls: [url])
        return !items.isEmpty
    }
}
