struct LibraryPickFilterSelection {
    enum TagSource {
        case menu, legacyRating, legacyColor, legacyMarkedOnly
    }

    private(set) var filter = LibraryFilter()

    static func tag(_ tag: Int, from source: TagSource) -> Int? {
        switch source {
        case .menu:
            return tag
        case .legacyRating:
            if tag == 0 { return LibraryPickFilterTag.all }
            return (1...5).contains(tag) ? LibraryPickFilterTag.rating(tag) : nil
        case .legacyColor:
            if tag == 0 { return LibraryPickFilterTag.all }
            return TagColor(rawValue: tag).map { LibraryPickFilterTag.color($0.index) }
        case .legacyMarkedOnly:
            return LibraryPickFilterTag.picked
        }
    }

    func matches(tag: Int) -> Bool {
        Self.filter(forTag: tag) == filter
    }

    /// Selecting the active criterion again clears it. Returns `false` for a tag that names no criterion;
    /// "all photos" is accepted even when nothing is filtered, because the command still refreshes the view.
    @discardableResult
    mutating func select(tag: Int) -> Bool {
        guard let requested = Self.filter(forTag: tag) else { return false }
        filter = requested == filter ? LibraryFilter() : requested
        return true
    }

    private static func filter(forTag tag: Int) -> LibraryFilter? {
        if tag == LibraryPickFilterTag.all { return LibraryFilter() }
        if tag == LibraryPickFilterTag.picked { return LibraryFilter(picksOnly: true) }
        if let stars = LibraryPickFilterTag.ratingValue(tag) { return LibraryFilter(minRating: stars) }
        if let index = LibraryPickFilterTag.colorIndex(tag), let color = TagColor(rawValue: index) {
            return LibraryFilter(color: color)
        }
        return nil
    }
}
