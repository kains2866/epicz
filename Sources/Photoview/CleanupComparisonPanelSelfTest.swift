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
        // flight briefly, but identity checks must reject its late result.
        var passed = starts == 12 && maxInFlight <= 4 && inFlight == 0
        guard let context = CGContext(data: nil, width: 320, height: 480, bitsPerComponent: 8, bytesPerRow: 320,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return 1 }
        for x in 0..<320 {
            context.setFillColor(gray: CGFloat(x % 128) / 128, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: 480))
        }
        guard let portrait = context.makeImage(), let other = portrait.cropping(to: CGRect(x: 0, y: 0, width: 320, height: 180)),
              let shared = view.subviews.compactMap({ $0 as? EpiczBeforeAfterView }).first else { return 1 }
        view.show(items(3, prefix: "framing"), selected: []) { id, _ in id == "framing-2" ? other : portrait }
        for _ in 0..<100 where shared.isHidden { try? await Task.sleep(for: .milliseconds(10)) }
        view.layoutSubtreeIfNeeded()
        passed = passed && !shared.isHidden && shared.viewState.fit
        shared.beforeView.zoom(toFitMultiple: 2)
        view.moveCandidate(by: 1)
        passed = passed && shared.isHidden && shared.afterView.currentImage == nil
        view.moveCandidate(by: -1)
        await yield()
        view.moveCandidate(by: 1)
        await yield()
        view.layoutSubtreeIfNeeded()
        let panes = view.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        passed = passed && shared.isHidden && panes.count == 2 && panes.last?.imageView.currentImage === other &&
            panes.allSatisfy { !$0.isHidden && !$0.imageView.viewState.fit }
        view.clear()
        NSLog("LIBRARYCOMPAREPANEL summary grids=2,4,9 starts=%d maxInFlight=%d inFlight=%d failures=%d",
              starts, maxInFlight, inFlight, passed ? 0 : 1)
        return passed ? 0 : 1
    }
}
#endif
