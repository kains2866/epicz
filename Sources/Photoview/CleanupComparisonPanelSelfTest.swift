#if DEBUG
import AppKit
import CleanupCore

@MainActor
enum CleanupComparisonPanelSelfTest {
    static func run() async -> Int32 {
        let view = CleanupComparisonView(frame: CGRect(x: 0, y: 0, width: 900, height: 640))
        var continuations = [UUID: CheckedContinuation<CGImage?, Never>]()
        var starts = 0
        var inFlight = 0
        var maxInFlight = 0
        let loader: @MainActor (String, Int) async -> CGImage? = { _ , pixels in
            guard pixels >= 2_048 else { return nil }
            let token = UUID()
            starts += 1
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            let result = await withCheckedContinuation { continuation in
                continuations[token] = continuation
            }
            inFlight -= 1
            return result
        }
        func yield() async {
            for _ in 0..<10 { await Task.yield() }
        }
        func items(_ count: Int, prefix: String) -> [CleanupComparisonItem] {
            (0..<count).map { index in
                CleanupComparisonItem(id: "\(prefix)-\(index)", title: "Photo \(index)", detail: "detail", crop: nil)
            }
        }
        func finishAll() {
            let pending = continuations
            continuations.removeAll()
            pending.values.forEach { $0.resume(returning: nil) }
        }
        func drain() async {
            for _ in 0..<4 {
                finishAll()
                await yield()
            }
        }

        for (count, prefix) in [(2, "two"), (4, "four"), (9, "nine")] {
            view.show(items(count, prefix: prefix), selected: [], image: loader)
            await yield()
            view.show(items(count, prefix: "replacement-\(prefix)"), selected: [], image: loader)
            await yield()
            await drain()
        }
        await drain()
        // Each grid generation owns exactly two panel tasks. A deliberately
        // cancellation-ignoring decoder may keep the previous generation in
        // flight briefly, but it must never receive a second replacement for
        // the same generation and all stale work must eventually drain.
        let passed = starts == 12 && maxInFlight <= 4 && inFlight == 0
        NSLog("LIBRARYCOMPAREPANEL summary grids=2,4,9 starts=%d maxInFlight=%d inFlight=%d failures=%d",
              starts, maxInFlight, inFlight, passed ? 0 : 1)
        return passed ? 0 : 1
    }
}
#endif
