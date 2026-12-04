import AppKit

// Host the controller in a window without constructing a folder viewer.
private extension EpiczPhotoSearchController {
    func mount(in host: NSView, focus: Bool = true) {
        let width = min(520, max(32, host.bounds.width - 16))
        _ = bar.fitLibraryToolbar(width: width)
        mount(focus: focus) { content in
            if content.superview !== host {
                host.addSubview(content)
                NSLayoutConstraint.activate([
                    content.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    content.topAnchor.constraint(equalTo: host.topAnchor),
                    content.widthAnchor.constraint(equalToConstant: width),
                ])
            }
        }
    }
}

@main
@MainActor
struct PhotoSearchControllerTests {
    private static var checks = 0
    private static var failures = 0

    static func main() async {
        _ = NSApplication.shared
        await incrementalResults()
        await replacementAndCancellation()
        await lifecycleAndLayout()
        print("PHOTOSEARCH CONTROLLER summary checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    private static func incrementalResults() async {
        let gate = AnalyzerGate()
        let recorder = Recorder(gate: gate)
        let controller = recorder.controller
        let first = photo("first")
        let second = photo("second")
        let excluded = photo("excluded")
        let host = NSView()
        controller.mount(in: host, focus: false)
        controller.setCandidates([first, second], folderID: first.deletingLastPathComponent(), generation: 1)
        controller.submit(query: "photo", mode: .text)
        await eventually("only eligible candidates start") {
            let firstStarted = await gate.hasStarted(first)
            let secondStarted = await gate.hasStarted(second)
            return firstStarted && secondStarted
        }
        check(await !gate.hasStarted(excluded), "excluded photo is not analyzed")
        await gate.release(second, text: "Photo")
        await eventually("publishes a partial result while the first candidate is blocked") {
            recorder.results == [[second]]
        }
        check(controller.status == .searching(processed: 1, total: 2, matches: 1), "partial status uses engine progress")
        await gate.release(first, text: "Photo")
        await eventually("completion puts results in host order") {
            controller.status == .finished(matches: 2) && recorder.results == [[second], [first, second]]
        }
        controller.reset()
        check(controller.status == .idle && recorder.clears == 1, "reset restores the host once")

        controller.setCandidates([], folderID: first.deletingLastPathComponent(), generation: 2)
        controller.submit(query: "photo", mode: .all)
        await eventually("empty scope publishes an empty projection and a no-results event") {
            controller.status == .finished(matches: 0) && recorder.results.last == [] && recorder.empty == 1
        }
        recorder.didPublish = { results in
            if results.isEmpty { controller.reset() }
        }
        controller.submit(query: "another", mode: .all)
        await eventually("an empty-result callback can reset its own request") { controller.status == .idle }
        check(recorder.empty == 1, "reset from onResults suppresses the superseded onNoResults callback")
        recorder.didPublish = nil
        await gate.drain()
    }

    private static func replacementAndCancellation() async {
        let gate = AnalyzerGate()
        let recorder = Recorder(gate: gate)
        let controller = recorder.controller
        let first = photo("old-first")
        let second = photo("new-first")
        let delayed = photo("new-delayed")
        let host = NSView()
        controller.mount(in: host, focus: false)
        controller.setCandidates([first], folderID: first.deletingLastPathComponent(), generation: 1)
        controller.submit(query: "old", mode: .text)
        await eventually("old analyzer entered") { await gate.hasStarted(first) }

        controller.setCandidates([second, delayed], folderID: first.deletingLastPathComponent(), generation: 2)
        check(controller.status == .idle && recorder.clears == 1, "same-folder generation change invalidates the request")
        controller.submit(query: "new", mode: .text)
        await eventually("replacement starts while old analyzer is blocked") {
            let secondStarted = await gate.hasStarted(second)
            let delayedStarted = await gate.hasStarted(delayed)
            return secondStarted || delayedStarted
        }
        await gate.release(first, text: "old")
        await eventually("release from an old analyzer lets current work advance without publishing old data") {
            let secondStarted = await gate.hasStarted(second)
            let delayedStarted = await gate.hasStarted(delayed)
            return secondStarted && delayedStarted && recorder.results.isEmpty
        }
        await gate.release(second, text: "new")
        await eventually("replacement publishes its own partial result") { recorder.results == [[second]] }
        check(controller.handleEscape(), "Escape is handled during search")
        check(controller.status == .cancelled && recorder.clears == 1, "cancel retains the partial projection")
        await eventually("cancel reaches the blocked analyzer") { await gate.wasCancelled(delayed) }
        await gate.release(delayed, text: "new")
        check(controller.handleEscape(), "Escape is handled after cancellation")
        check(controller.status == .idle && recorder.clears == 2, "reset restores a canceled search")
        controller.setCandidates([], folderID: photo("other-folder"), generation: 1)
        controller.submit(query: "current", mode: .all)
        await eventually("superseded and canceled analyzers cannot change the next completion") {
            recorder.empty == 1 && recorder.results == [[second], []] && controller.status == .finished(matches: 0)
        }
        await gate.drain()
    }

    private static func lifecycleAndLayout() async {
        let gate = AnalyzerGate()
        let recorder = Recorder(gate: gate)
        let controller = recorder.controller
        let first = photo("window")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 240),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSView()
        window.contentView = host
        for (width, appearance) in [(900.0, NSAppearance.Name.darkAqua), (320.0, .aqua)] {
            window.setContentSize(NSSize(width: width, height: 240))
            host.appearance = NSAppearance(named: appearance)
            controller.mount(in: host, focus: false)
            host.layoutSubtreeIfNeeded()
            let overlay = host.subviews.first
            check(host.subviews.count == 1 && controller.isMounted, "mount is idempotent at width \(width)")
            check(controller.bar.superview === overlay, "the host places the controller's search surface")
        }
        expectMarkedTextIsHandledByEditor(controller, host: host)
        controller.submit(query: "photo", mode: .text)
        check(controller.status == .failed() && recorder.errors == [.noFolder], "missing folder reports a request error")
        controller.setCandidates([first], folderID: first.deletingLastPathComponent(), generation: 1)
        recorder.clears = 0
        controller.submit(query: "photo", mode: .text)
        await eventually("window analyzer entered") { await gate.hasStarted(first) }
        host.layoutSubtreeIfNeeded()
        let searchingHeight = host.subviews.first?.frame.height ?? 0
        let replacementHost = NSView()
        window.contentView = replacementHost
        check(controller.status == .idle && recorder.clears == 1, "leaving a window resets the search")
        await eventually("window change cancels analysis") { await gate.wasCancelled(first) }
        await gate.release(first, text: "photo")

        controller.mount(in: replacementHost, focus: false)
        replacementHost.layoutSubtreeIfNeeded()
        check(abs((replacementHost.subviews.first?.frame.height ?? 0) - searchingHeight) <= 2,
              "running and idle states fit the same toolbar row")
        window.close()
        check(!controller.isMounted && replacementHost.subviews.isEmpty, "window close unmounts the bar")

        controller.mount(in: host, focus: false)
        controller.setCandidates([], folderID: first.deletingLastPathComponent(), generation: 2)
        controller.submit(query: "photo", mode: .all)
        await eventually("new mount can complete search") { controller.status == .finished(matches: 0) }
        controller.close()
        check(!controller.isMounted && host.subviews.isEmpty && recorder.clears == 2,
              "explicit close restores the projection and removes the bar")
        await gate.drain()
    }

    private static func expectMarkedTextIsHandledByEditor(_ controller: EpiczPhotoSearchController, host: NSView) {
        controller.mount(in: host)
        guard let bar = host.subviews.first?.subviews.first as? EpiczPhotoSearchBar,
              let editor = host.window?.firstResponder as? NSTextView,
              let field = editor.delegate as? NSSearchField else {
            check(false, "mount focuses the search field editor")
            return
        }
        editor.setMarkedText("搜", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        let wasMarked = editor.hasMarkedText()
        let handledReturn = bar.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        let handledViewerEscape = controller.handleEscape()
        check(wasMarked && handledReturn && !handledViewerEscape && controller.status == .idle,
              "marked text suppresses search and lets the editor own Escape")
        controller.reset()
    }

    private static func photo(_ name: String) -> URL {
        URL(fileURLWithPath: "/epicz-search-controller-fixtures/\(name).jpg")
    }

    private static func eventually(_ message: String, _ condition: () async -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        repeat {
            if await condition() {
                check(true, message)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        } while clock.now < deadline
        check(false, message)
    }

    private static func check(_ passed: Bool, _ message: String) {
        checks += 1
        if !passed { failures += 1 }
        print("PHOTOSEARCH CONTROLLER \(passed ? "ok" : "FAIL") \(message)")
    }

    @MainActor
    private final class Recorder {
        var results: [[URL]] = []
        var clears = 0
        var empty = 0
        var errors: [EpiczPhotoSearchController.SearchError] = []
        var didPublish: (([URL]) -> Void)?
        private let gate: AnalyzerGate
        lazy var controller = EpiczPhotoSearchController(
            engine: EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { [gate] url, _ in
                await gate.analyze(url)
            },
            onResults: { [weak self] urls in
                self?.results.append(urls)
                self?.didPublish?(urls)
            },
            onClear: { [weak self] in self?.clears += 1 },
            onNoResults: { [weak self] in self?.empty += 1 },
            onError: { [weak self] error in self?.errors.append(error) }
        )

        init(gate: AnalyzerGate) { self.gate = gate }
    }
}

private actor AnalyzerGate {
    private var started = Set<URL>()
    private var canceled = Set<URL>()
    private var blocked: [URL: CheckedContinuation<String, Never>] = [:]
    private var released: [URL: String] = [:]
    private var isDrained = false

    func hasStarted(_ url: URL) -> Bool { started.contains(url) }
    func wasCancelled(_ url: URL) -> Bool { canceled.contains(url) }

    func analyze(_ url: URL) async -> EpiczPhotoSearch.Analysis {
        started.insert(url)
        let text = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let text = released.removeValue(forKey: url) {
                    continuation.resume(returning: text)
                } else if isDrained {
                    continuation.resume(returning: "")
                } else {
                    blocked[url] = continuation
                }
            }
        } onCancel: {
            Task { await self.recordCancellation(url) }
        }
        return .init(text: text)
    }

    func release(_ url: URL, text: String) {
        if let continuation = blocked.removeValue(forKey: url) {
            continuation.resume(returning: text)
        } else {
            released[url] = text
        }
    }

    func drain() {
        isDrained = true
        for continuation in blocked.values { continuation.resume(returning: "") }
        blocked.removeAll()
    }

    private func recordCancellation(_ url: URL) { canceled.insert(url) }
}
