import Foundation

package enum LibraryBatchHandoff {
    /// Each provider stage owns its containing directory. An accepted URL may be reported twice.
    package static func discardStagedFile(_ file: URL, keeping accepted: URL? = nil) {
        guard file != accepted else { return }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    /// Recheck saved results in order after preparation and before handing them to another service.
    package static func revalidate<Item>(files: [(Item, URL)], names: [(Item, String)],
                                         isCancelled: () -> Bool, validate: (Item) throws -> Void)
        -> (files: [(Item, URL)], names: [(Item, String)], removed: Int) {
        func isCurrent(_ item: Item) -> Bool {
            !isCancelled() && (try? validate(item)) != nil
        }

        let validFiles = files.filter { item, url in
            if isCurrent(item) { return true }
            try? FileManager.default.removeItem(at: url)
            return false
        }
        let validNames = names.filter { isCurrent($0.0) }
        let removed = files.count + names.count - validFiles.count - validNames.count
        return (validFiles, validNames, removed)
    }
}
