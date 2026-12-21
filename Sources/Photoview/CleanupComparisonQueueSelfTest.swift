#if DEBUG
import AppKit
import CleanupCore

@MainActor
enum CleanupComparisonQueueSelfTest {
    static func run() async -> Int32 {
        let buffer = CleanupPreviewBuffer()
        let keys = (0..<4).map { CleanupKey(id: "queue-\($0)", version: "v1") }
        var continuations = [CleanupKey: CheckedContinuation<CGImage?, Never>]()
        let loader: CleanupPreviewBuffer.Loader = { key, _ in
            await withCheckedContinuation { continuation in
                continuations[key] = continuation
            }
        }
        func yield() async {
            for _ in 0..<8 { await Task.yield() }
        }
        func finish(_ key: CleanupKey) {
            continuations.removeValue(forKey: key)?.resume(returning: nil)
        }

        buffer.prepare(Array(keys.prefix(3)), visible: [], load: loader)
        await yield()
        let initial = buffer.debugStats
        buffer.prepare([keys[3]], visible: [], load: loader)
        await yield()
        let replaced = buffer.debugStats
        finish(keys[0])
        finish(keys[1])
        await yield()
        let final = buffer.debugStats
        finish(keys[2])
        finish(keys[3])

        let passed = initial.started == 2 && initial.maxRunning == 2 &&
            replaced.droppedBeforeStart >= 1 && final.started == 3 && final.maxRunning == 2
        NSLog("LIBRARYCOMPAREQUEUE summary initialStarted=%d finalStarted=%d droppedBeforeStart=%d maxRunning=%d failures=%d",
              initial.started, final.started, replaced.droppedBeforeStart, final.maxRunning, passed ? 0 : 1)
        return passed ? 0 : 1
    }
}
#endif
