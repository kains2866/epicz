#if DEBUG || PAGING_TRACE
import QuartzCore

/// One bounded, anonymous event buffer per viewer. Queue workers capture the
/// request scope before leaving the main thread, never the viewer itself.
final class PagingTrace: @unchecked Sendable {
    enum Event: String {
        case input, nonManual, selected, validationStart, validationEnd, recheckStart, recheckEnd, sourceCallback
        case queueEnter, queueStart, request, callback, firstPixel, draft, final
        case notice, noticeHidden, cancel, discard, cloud, failure
    }
    struct Scope: Sendable {
        let trace: PagingTrace
        let navigationID: Int
        let generation: Int?
        func mark(_ event: Event, at: TimeInterval = CACurrentMediaTime()) {
            trace.record(window: trace.window, navigationID: navigationID, generation: generation,
                         event: event, at: at)
        }
    }
    @TaskLocal static var requestScope: Scope?
    @MainActor private static var nextWindow = 0
    @MainActor static func make() -> PagingTrace? {
        guard ProcessInfo.processInfo.environment["EPICZ_PAGING_TRACE"] == "1" else { return nil }
        nextWindow += 1
        return PagingTrace(window: nextWindow)
    }
    private let window: Int
    private let lock = NSLock()
    private struct Entry {
        let window: Int, id: Int, generation: Int?, event: Event, time: TimeInterval
    }
    private var buffer: [Entry] = []
    private var dropped = 0
    private init(window: Int) { self.window = window }

    func record(window: Int, navigationID: Int, generation: Int?, event: Event, at: TimeInterval) {
        lock.withLock {
            guard buffer.count < 8192 else { dropped += 1; return }
            buffer.append(Entry(window: window, id: navigationID, generation: generation, event: event, time: at))
        }
    }
    var eventsByNavigation: [[Event]] {
        let grouped = lock.withLock { Dictionary(grouping: buffer, by: \.id) }
        return grouped.keys.sorted().map { grouped[$0, default: []].map(\.event) }
    }
    func flush() {
        let (entries, omitted) = lock.withLock { (buffer, dropped) }
        let lines = entries.map { e in
            "PagingTrace w=\(e.window) nav=\(e.id) gen=\(e.generation ?? -1) event=\(e.event.rawValue) t=\(e.time)"
        }
        // Keep each batch together when the regression runner combines stdout and NSLog.
        let batch = (lines + ["PagingTrace dropped=\(omitted)", ""]).joined(separator: "\n")
        FileHandle.standardOutput.write(Data(batch.utf8))
    }
}
#endif
