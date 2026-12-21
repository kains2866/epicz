#if DEBUG
import AppKit

@MainActor
enum LibraryScopeBenchmarkSelfTest {
    static func run() -> Int32 {
        let folderCount = 200
        let albumCount = 2_000
        let albums = (0..<albumCount).map { index in
            let folder = index % folderCount
            return LibraryAlbum(id: "album-\(index)", title: "Folder \(folder) / Album \(index)",
                                parentIDs: ["folder-\(folder)"])
        }
        let start = ContinuousClock.now
        var cached: [String]?
        var misses = 0
        for _ in 0..<50 {
            let signature = albums.map { album in
                [album.id, album.title, album.displayTitle, album.parentIDs.joined(separator: "/"),
                 String(album.membership.rawValue)].joined(separator: "\u{1f}")
            }
            if let cached, cached == signature { continue }
            misses += 1
            cached = signature
        }
        let elapsed = start.duration(to: .now)
        let milliseconds = Double(elapsed.components.attoseconds) / 1_000_000_000_000_000
            + Double(elapsed.components.seconds) * 1_000
        let passed = cached?.count == albumCount && misses == 1
        NSLog("LIBRARYSCOPEBENCH folders=%d albums=%d passes=50 cacheMisses=%d elapsedMs=%.2f failures=%d",
              folderCount, albumCount, misses, milliseconds, passed ? 0 : 1)
        return passed ? 0 : 1
    }
}
#endif
