import Foundation

#if SWIFT_PACKAGE
import PhotoSearchIndexCore

typealias PhotoSearchIndex = PhotoSearchIndexCore.PhotoSearchIndex
typealias PhotoSearchIndexRetention = PhotoSearchIndexCore.PhotoSearchIndexRetention
#endif

extension PhotoSearchIndex {
    static let shared = PhotoSearchIndex(
        root: QuietTest.on ? nil : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.kains2866.epicz", isDirectory: true)
            .appendingPathComponent("PhotoSearchIndex", isDirectory: true),
        persistRetention: !QuietTest.on,
        requireProcessLock: true
    )
}
