#if DEBUG
import AppKit

@MainActor
enum ThumbnailGallerySelfTest {
    static func run(in fixtures: URL) async -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ ok: Bool, _ message: String) {
            checks += 1
            if !ok { failures += 1; NSLog("GALLERY FAIL %@", message) }
        }
        check(NSApp.mainMenu != nil, "real main menu installed")
        for name in ["pair.dng", "LIVE_0001.jpg", "LIVE_0001.mov", "independent-video.mp4"] {
            check(FileManager.default.isReadableFile(atPath: fixtures.appendingPathComponent(name).path), name)
        }
        for width: CGFloat in [0, .nan, .infinity, .greatestFiniteMagnitude, .leastNonzeroMagnitude] {
            check(GalleryMetrics(width: width, preferred: 180, count: 12) == nil, "invalid width")
        }
        for width: CGFloat in [60, 240, 721, 1260] {
            guard let grid = GalleryMetrics(width: width, preferred: 180, count: 29) else {
                check(false, "grid for valid viewport"); continue
            }
            check(grid.frame(28).maxY <= grid.height && grid.frame(grid.columns - 1).maxX <= width, "grid bounds")
            check(grid.frame(grid.columns).minX == grid.frame(0).minX, "row alignment")
        }
        var selection = GallerySelection(current: 1, selected: [])
        selection.pick(3, modifiers: .shift)
        check(selection.selected == IndexSet(integersIn: 1...3), "range selection")
        selection.pick(2, modifiers: .command)
        check(selection.committed(to: 3) == [1, 3] && selection.committed(to: 2) == [2], "open inside/outside group")
        let queue = OperationQueue()
        let files = (0...4).map { ImageItem(url: fixtures.appendingPathComponent(String($0))) }
        selection.selectAll(count: 4)
        let next = selection.reconciled(from: .folder(Array(files.prefix(4)), queue),
                                        to: .folder([files[4], files[3], files[1]], queue))
        check(next?.focus == 1 && next?.selected == [1, 2], "select all excludes inserts after reorder")
        NSLog("GALLERY summary checks=%d failures=%d skipped=0", checks, failures)
        return failures == 0 ? 0 : 1
    }
}
#endif
