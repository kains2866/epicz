import AppKit
import Foundation

import LibraryPicksCore

typealias LibraryFilter = LibraryPicksCore.LibraryFilter
typealias LibraryPicksState = LibraryPicksCore.LibraryPicksState
typealias LibraryPicksStore = LibraryPicksCore.LibraryPicksStore
typealias LibraryRatingResolver = LibraryPicksCore.LibraryRatingResolver

extension LibraryPicksStore {
    convenience init(libraryIdentifier: String, defaults: UserDefaults = .standard) {
        self.init(libraryIdentifier: libraryIdentifier, defaults: defaults, decodeColor: TagColor.fromXMP)
    }
}

enum LibraryPickMenu {
    static let ratingIdentifier = NSUserInterfaceItemIdentifier("menu.rating")
    static var ratingTitle: String { L10n.t("menu.rating", "评分") }
    static var folderOnly: String { L10n.t("lib.culling.folderOnly", "仅适用于文件夹中的照片") }

    static func describe(_ item: NSMenuItem, title: String, reason: String?) {
        // AppKit exposes the native title to accessibility clients even for a disabled item.
        item.title = reason.map { L10n.f("lib.culling.commandWithReason", "%1$@（%2$@）", title, $0) } ?? title
        item.toolTip = reason
        item.setAccessibilityHelp(reason)
    }
}

/// Tags for the filter menu items (menu tag transport only; not persisted).
enum LibraryPickFilterTag {
    static let all = 0
    static let picked = 1
    static func rating(_ stars: Int) -> Int { 100 + min(max(stars, 1), 5) }
    static func color(_ index: Int) -> Int { 200 + index }
    static func ratingValue(_ tag: Int) -> Int? { (100..<106).contains(tag) ? tag - 100 : nil }
    static func colorIndex(_ tag: Int) -> Int? {
        TagColor.allCases.first { color($0.index) == tag }?.index
    }
}

/// A snapshot narrowed to the assets the active filter keeps. Positions stay
/// stable while the filter is applied; the base snapshot remains untouched.
struct LibraryFilteredAssets: LibraryAssets {
    private let base: LibraryAssets
    private let positionsByID: [String: Int]
    private let baseIndices: [Int]
    private let captureDates: [Date?]
    private let modificationDates: [Date?]
    let count: Int
    let photoCount: Int

    init?(base: LibraryAssets, filter: LibraryFilter, state: LibraryPicksState) {
        guard filter.isActive else { return nil }
        var kept: [String] = []
        var indices: [Int] = []
        var captures: [Date?] = []
        var modifications: [Date?] = []
        var photos = 0
        for index in 0..<base.count {
            let item = base.item(at: index)
            if filter.matches(id: item.id, state: state, nativeRating: item.nativeRating) {
                kept.append(item.id)
                indices.append(index)
                captures.append(item.captureDate)
                modifications.append(item.modificationDate)
                if !item.isVideo { photos += 1 }
            }
        }
        self.base = base
        positionsByID = Dictionary(kept.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        self.baseIndices = indices
        self.captureDates = captures
        self.modificationDates = modifications
        self.count = kept.count
        self.photoCount = photos
    }

    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        return base.item(at: baseIndices[index])
    }

    func index(of id: String) -> Int? { positionsByID[id] }

    func dateValues(for sort: LibrarySortOrder) -> [Date?] {
        switch sort.key {
        case .captureDate: return captureDates
        case .modificationDate: return modificationDates
        default: return []
        }
    }
}
