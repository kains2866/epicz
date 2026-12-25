import Foundation

/// One indexed library photo: recognition categories, recognized text and the
/// read-only resource filename. `nil` results from the analyzer mean the item
/// could not be inspected locally (for example it only lives in iCloud).
struct LibrarySearchAnalysis: Sendable {
    let categories: [String]?
    let text: String?
    let filename: String?
    let isTextLimited: Bool

    init(categories: [String]? = nil, text: String? = nil, filename: String? = nil, isTextLimited: Bool = false) {
        self.categories = categories
        self.text = text
        self.filename = filename
        self.isTextLimited = isTextLimited
    }
}

/// Analyzes one asset inside the explicit indexed subset. Implementations must
/// stay local: requesting renditions with network access disabled keeps scans
/// from downloading cloud-only photos.
typealias LibrarySearchAnalyzer = @Sendable (LibraryImageItem, EpiczPhotoSearch.Mode) async -> LibrarySearchAnalysis?

struct LibrarySearchMetadata: Sendable {
    let filename: String?
}

typealias LibrarySearchMetadataReader = @MainActor @Sendable (LibraryImageItem) async -> LibrarySearchMetadata?

enum LibrarySearchEvent: Sendable {
    case failed
    /// Reported once per inspected item. `skipped` counts items that could not
    /// be read locally and are therefore outside the indexed scope.
    case progress(item: LibraryImageItem, isMatch: Bool, processed: Int, total: Int, skipped: Int)
    case finished
}

/// Bounded cache of per-asset analyses. Entries are keyed by asset ID and
/// invalidated by the version stamp (pixel size plus modification date), so an
/// edited or re-imported asset cannot serve stale recognition results. Memory
/// is capped by entry count and by the byte cost of stored strings.
actor LibrarySearchCache {
    private struct Entry {
        let stamp: LibraryImageItem
        let analysis: LibrarySearchAnalysis
        let cost: Int
    }

    private var entries: [String: Entry] = [:]
    private let countLimit: Int
    private let costLimit: Int
    private var totalCost = 0

    init(countLimit: Int = 4096, costLimit: Int = 32 * 1024 * 1024) {
        self.countLimit = max(1, countLimit)
        self.costLimit = max(1, costLimit)
    }

    func analysis(for item: LibraryImageItem) -> LibrarySearchAnalysis? {
        guard let entry = entries[item.id] else { return nil }
        guard entry.stamp == item else {
            entries.removeValue(forKey: item.id)
            totalCost -= entry.cost
            return nil
        }
        return entry.analysis
    }

    func remember(_ analysis: LibrarySearchAnalysis, for item: LibraryImageItem) {
        drop(item.id)
        let cost = Self.cost(of: analysis, id: item.id)
        guard cost <= costLimit else { return }
        while entries.count >= countLimit, let first = entries.keys.first {
            drop(first)
        }
        while totalCost + cost > costLimit, let first = entries.keys.first {
            drop(first)
        }
        entries[item.id] = Entry(stamp: item, analysis: analysis, cost: cost)
        totalCost += cost
    }

    private func drop(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        totalCost -= entry.cost
    }

    private static func cost(of analysis: LibrarySearchAnalysis, id: String) -> Int {
        let categories = analysis.categories?.reduce(0) { $0 + 2 * $1.utf8.count + 32 } ?? 0
        let text = analysis.text.map { 2 * $0.utf8.count + 16 } ?? 0
        let name = analysis.filename.map { 2 * $0.utf8.count + 16 } ?? 0
        return categories + text + name + 2 * id.utf8.count + 128
    }
}

/// Searches the explicit indexed subset (the current album or filtered view)
/// with locally available renditions only. Results stream in progressively;
/// every request is tagged with its ID so stale events from a superseded or
/// cancelled search cannot reach the caller. Concurrent recognition work is
/// capped regardless of how many searches overlap.
@MainActor
final class LibrarySearchEngine {
    private var cache = LibrarySearchCache()
    private let permits: PhotoSearchPermits
    private let workerCount: Int
    private let analyzer: LibrarySearchAnalyzer
    private let indexSource: @MainActor () -> PhotoSearchIndex.OpenSource?
    private let readIndexMetadata: LibrarySearchMetadataReader
    private var previousIndexSource: PhotoSearchIndex.Source?
    private var active: Task<Void, Never>?

    init(maxConcurrentImages: Int = 2,
         indexSource: @escaping @MainActor () -> PhotoSearchIndex.OpenSource? = { nil },
         readIndexMetadata: @escaping LibrarySearchMetadataReader = { _ in nil },
         analyzer: @escaping LibrarySearchAnalyzer = { _, _ in nil }) {
        workerCount = max(1, maxConcurrentImages)
        permits = PhotoSearchPermits(limit: max(1, maxConcurrentImages))
        self.indexSource = indexSource
        self.readIndexMetadata = readIndexMetadata
        self.analyzer = analyzer
    }

    convenience init(source: SystemLibraryProviding, analyzer: @escaping LibrarySearchAnalyzer) {
        let photoKit = source as? SystemPhotoLibrarySource
        self.init(indexSource: { [weak photoKit] in photoKit?.searchIndexSourceForScan() },
                  readIndexMetadata: { [weak photoKit] item in await photoKit?.searchIndexMetadata(for: item) },
                  analyzer: analyzer)
    }

    deinit { active?.cancel() }

    /// `items` is the indexed subset chosen by the caller (current scope). It
    /// is enumerated eagerly so a later snapshot change cannot widen the scan.
    @discardableResult
    func search(
        query: String, mode: EpiczPhotoSearch.Mode, items: [LibraryImageItem],
        requestID: UUID = UUID(), onUpdate: @escaping @MainActor (UUID, LibrarySearchEvent) -> Void
    ) -> UUID {
        active?.cancel()
        let source = indexSource()
        if source?.source != previousIndexSource {
            cache = LibrarySearchCache()
            previousIndexSource = source?.source
        }
        let scanRequest = source?.beginScan()
        active = Task(priority: .utility) { [cache, permits, workerCount, analyzer, readIndexMetadata] in
            guard !Task.isCancelled else { return }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let labels = mode.includesContent
                ? SearchLabels.shared
                : [:]
            let matcher = LibrarySearchMatcher(raw: trimmed, mode: mode, labels: labels, analyzer: analyzer)
            guard !Task.isCancelled else { return }
            guard !matcher.isEmpty else { onUpdate(requestID, .failed); return }
            let scan = await scanRequest?.prepared()
            guard !Task.isCancelled else { return }

            var skipped = 0
            var processed = 0
            if !matcher.isEmpty {
                await withTaskGroup(of: LibrarySearchOutcome?.self) { group in
                    func submit(_ item: LibraryImageItem) {
                        _ = group.addTaskUnlessCancelled {
                            await LibrarySearchWorker.match(
                                item, matcher: matcher, cache: cache, permits: permits,
                                index: scan, readIndexMetadata: readIndexMetadata
                            )
                        }
                    }

                    for item in items.prefix(workerCount) { submit(item) }
                    var remaining = items.dropFirst(workerCount).makeIterator()
                    while let outcome = await group.next() {
                        guard !Task.isCancelled else { break }
                        if let outcome {
                            processed += 1
                            if outcome.skipped { skipped += 1 }
                            onUpdate(requestID, .progress(
                                item: outcome.item, isMatch: outcome.isMatch,
                                processed: processed, total: items.count, skipped: skipped
                            ))
                        }
                        if let next = remaining.next() { submit(next) }
                    }
                }
            }

            if !Task.isCancelled { onUpdate(requestID, .finished) }
        }
        return requestID
    }

    func cancel() { active?.cancel(); active = nil }

    func invalidateIndex() {
        cancel()
        cache = LibrarySearchCache()
    }
}

/// Label aliases are process-wide; loading them once keeps repeated searches
/// from re-reading the resource bundle.
enum SearchLabels {
    static let shared: [String: PhotoSearchAliases] = PhotoSearchLabels.load(
        Bundle.main.url(forResource: "ContentLabels", withExtension: "json")
    )
}

private struct LibrarySearchOutcome: Sendable {
    let item: LibraryImageItem
    let isMatch: Bool
    let skipped: Bool
}

private enum LibrarySearchWorker {
    static func match(
        _ item: LibraryImageItem, matcher: LibrarySearchMatcher,
        cache: LibrarySearchCache, permits: PhotoSearchPermits,
        index: PhotoSearchIndex.Scan?, readIndexMetadata: LibrarySearchMetadataReader
    ) async -> LibrarySearchOutcome? {
        guard !Task.isCancelled else { return nil }
        var analysis = await cache.analysis(for: item) ?? LibrarySearchAnalysis()
        let version = index.flatMap { _ in indexVersion(for: item) }
        if (matcher.mode.includesContent && analysis.categories == nil) || (matcher.mode.includesText && analysis.text == nil),
           let index, let version, let stored = await index.analysis(asset: item.id, version: version) {
            guard !Task.isCancelled else { return nil }
            guard let metadata = await readIndexMetadata(item) else {
                return deliver(.init(), item: item, matcher: matcher)
            }
            guard !Task.isCancelled else { return nil }
            analysis = .init(categories: analysis.categories ?? stored.categories, text: analysis.text ?? stored.text,
                             filename: metadata.filename)
            await cache.remember(analysis, for: item)
        }

        let needsContent = matcher.mode.includesContent && analysis.categories == nil
        let needsText = matcher.mode.includesText && analysis.text == nil
        guard needsContent || needsText else { return deliver(analysis, item: item, matcher: matcher) }

        let mode: EpiczPhotoSearch.Mode = needsContent && needsText ? .all : (needsContent ? .content : .text)
        guard await permits.acquire() else { return nil }
        let fresh = Task.isCancelled ? nil : await matcher.analyzer(item, mode)
        await permits.release()
        guard !Task.isCancelled else { return nil }
        if let fresh {
            let text = fresh.text.map(PhotoSearchQuery.normalizedText)
            analysis = LibrarySearchAnalysis(categories: fresh.categories ?? analysis.categories,
                                              text: text ?? analysis.text,
                                              filename: fresh.filename ?? analysis.filename)
            if analysis.categories != nil || analysis.text != nil {
                await cache.remember(analysis, for: item)
            }
            if let index, let version {
                await index.remember(.init(categories: fresh.categories, text: text, isTextLimited: fresh.isTextLimited),
                                     asset: item.id, version: version)
            }
        }
        return deliver(analysis, item: item, matcher: matcher)
    }

    private static func indexVersion(for item: LibraryImageItem) -> String? {
        // A missing modification date cannot reliably identify edited content.
        guard let modified = item.modificationDate else { return nil }
        let media = item.videoDuration.map { "video:\($0.bitPattern)" } ?? (item.isLivePhoto ? "live" : "photo")
        return "\(modified.timeIntervalSinceReferenceDate.bitPattern):\(item.pixelSize.width):\(item.pixelSize.height):\(media):\(item.hasAdjustments)"
    }

    private static func deliver(
        _ analysis: LibrarySearchAnalysis, item: LibraryImageItem, matcher: LibrarySearchMatcher
    ) -> LibrarySearchOutcome {
        let incomplete = (matcher.mode.includesContent && analysis.categories == nil)
            || (matcher.mode.includesText && analysis.text == nil)
        return LibrarySearchOutcome(item: item, isMatch: matcher.matches(analysis), skipped: incomplete)
    }
}

/// Matches a query against categories, recognized text and the resource
/// filename. Reuses the folder-search normalization (case/width folding,
/// traditional-to-simplified folding, label aliases) so both surfaces behave
/// identically for the same query.
struct LibrarySearchMatcher: Sendable {
    let mode: EpiczPhotoSearch.Mode
    let isEmpty: Bool
    private let query: PhotoSearchQuery
    private let nameTerm: String
    private let hasHanCharacters: Bool

    let analyzer: LibrarySearchAnalyzer

    init(
        raw: String, mode: EpiczPhotoSearch.Mode,
        labels: [String: PhotoSearchAliases],
        analyzer: @escaping LibrarySearchAnalyzer = { _, _ in nil }
    ) {
        self.mode = mode
        self.analyzer = analyzer
        query = PhotoSearchQuery(raw: raw, mode: mode, labels: labels)
        isEmpty = query.isEmpty
        nameTerm = mode.includesText ? PhotoSearchQuery.normalizedText(raw) : ""
        hasHanCharacters = raw.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    func matches(_ analysis: LibrarySearchAnalysis) -> Bool {
        if matchesFilename(analysis.filename) { return true }
        return query.matches(EpiczPhotoSearch.Analysis(categories: analysis.categories, text: analysis.text))
    }

    /// Resource filenames are read-only in the library; two assets may share
    /// one filename, so matching is by asset identity downstream, never by name.
    private func matchesFilename(_ filename: String?) -> Bool {
        guard !nameTerm.isEmpty, let filename else { return false }
        let normalized = PhotoSearchQuery.contentTerm(filename)
        let term = PhotoSearchQuery.contentTerm(nameTerm)
        guard !term.isEmpty else { return false }
        if hasHanCharacters { return normalized.contains(term) }
        return " \(normalized) ".contains(" \(term) ")
    }
}

/// A read-only projection limited to matched asset IDs, kept in the order the
/// caller supplies (snapshot order). The base snapshot is untouched, so
/// clearing the search can restore the previous scope, selection and zoom
/// without reloading renditions.
struct LibrarySearchFilter: LibraryAssets {
    private let items: [LibraryImageItem]
    private let positions: [String: Int]
    let photoCount: Int

    init(_ items: [LibraryImageItem]) {
        self.items = items
        positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        photoCount = items.reduce(0) { $0 + ($1.isVideo ? 0 : 1) }
    }

    var count: Int { items.count }

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<items.count).contains(index))
        return items[index]
    }

    func index(of id: String) -> Int? { positions[id] }
}
