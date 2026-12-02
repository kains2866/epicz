import AppKit
import ImageIO
import UniformTypeIdentifiers

@main
@MainActor
struct PhotoSearchRegressions {
    private static var checks = 0
    private static var failures = 0

    static func main() async throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.merging([
            "mergeRawJPEG": true, "showRecents": false, "openInPeek": false, "extDiskCacheEnabled": false,
            "sortFollowsFinder": false, "sortKey": SortKey.name.rawValue, "sortReversed": false,
        ]) { _, value in value }, forName: UserDefaults.argumentDomain)
        try await runFixtures()
        print("PHOTOSEARCH REGRESSION summary checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    private static func runFixtures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("search-regressions-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkRotation(in: makeFolder("rotation", under: root))
        try await checkOverwrite(in: makeFolder("overwrite", under: root))
        try await checkPair(in: makeFolder("pair", under: root))
    }

    private static func checkRotation(in folder: URL) async throws {
        let first = try makePhoto("a.jpg", under: folder)
        let match = try makePhoto("b.jpg", under: folder)
        let gate = AnalysisGate()
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
            if url == first { await gate.wait() }
            return .init(text: url == match ? "bird" : "")
        }
        let (window, viewer) = makeViewer(opening: first)
        defer { window.close() }
        await eventually("rotation fixture displays a real image") { viewer.debugHasImage }
        viewer.imageView.rotate(clockwise: 1)
        check(viewer.imageView.hasPendingRotation, "rotation fixture has an unsaved edit")
        let search = try mount(viewer, engine)
        search.submit(query: "bird", mode: .text)
        await eventually("partial search match arrives during edit") {
            search.status == .searching(processed: 1, total: 2, matches: 1)
        }
        check(viewer.folder.current?.url == first && viewer.imageView.hasPendingRotation,
              "partial match preserves the edited photo and unsaved rotation")
        await gate.release()
        await eventually("search finishes during edit") { search.status == .finished(matches: 1) }
        check(viewer.folder.current?.url == first && viewer.imageView.hasPendingRotation && window.attachedSheet == nil,
              "finished search preserves the edited photo without opening a sheet")
        viewer.imageView.resetRotation()
        await eventually("reverting applies the latest deferred search projection") {
            viewer.folder.items.map(\.url) == [match] && viewer.folder.current?.url == match && viewer.debugHasImage
        }

        viewer.imageView.rotate(clockwise: 1)
        search.reset()
        check(search.status == .idle && viewer.folder.items.map(\.url) == [first, match]
                && viewer.folder.current?.url == match && viewer.imageView.hasPendingRotation,
              "clearing restores base results while preserving the currently edited photo")
        search.submit(query: "no match", mode: .text)
        await eventually("zero-result search finishes during the edit") { search.status == .finished(matches: 0) }
        check(viewer.folder.current?.url == match && viewer.imageView.hasPendingRotation,
              "zero-result completion preserves the edited photo")
        search.reset()
        viewer.imageView.resetRotation()
        try await Task.sleep(for: .milliseconds(75))
        check(search.status == .idle && viewer.folder.items.map(\.url) == [first, match],
              "clearing a deferred empty projection prevents it from applying later")
    }

    private static func checkOverwrite(in folder: URL) async throws {
        let first = try makePhoto("a.jpg", under: folder)
        let second = try makePhoto("b.jpg", under: folder)
        let original = try Data(contentsOf: first)
        let engine = EpiczPhotoSearch(labelsURL: nil) { url, _ in
            .init(text: url == first && (try? Data(contentsOf: url)) == original ? "bird" : "")
        }
        let (window, viewer) = makeViewer(opening: first)
        defer { window.close() }
        await eventually("overwrite fixture displays a real image") { viewer.debugHasImage }
        let search = try mount(viewer, engine)
        search.submit(query: "bird", mode: .text)
        await eventually("before saving, the original bytes produce a hit") {
            search.status == .finished(matches: 1) && viewer.folder.items.map(\.url) == [first]
        }
        let gate = AnalysisGate()
        let (otherWindow, otherViewer) = makeViewer(opening: first)
        defer { otherWindow.close() }
        let otherSearch = try mount(otherViewer, EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
            if url == second { await gate.wait() }
            return .init(text: "bird")
        })
        otherSearch.submit(query: "bird", mode: .text)
        await eventually("a second window has a partial hit and an analysis in flight") {
            otherSearch.status == .searching(processed: 1, total: 2, matches: 1)
                && otherViewer.folder.items.map(\.url) == [first]
        }
        viewer.imageView.rotate(clockwise: 1)
        var saved = false
        viewer.performRotationSave(url: first, turns: 1, degrees: 0, crop: nil, overwrite: true, then: { saved = true })
        await eventually("the actual overwrite completes and changes the fixture bytes") {
            saved && (try? Data(contentsOf: first)) != original
        }
        check(search.status == .idle && viewer.folder.items.map(\.url) == [first, second],
              "overwrite success immediately invalidates the old search projection")
        check(otherSearch.status == .idle && otherViewer.folder.items.map(\.url) == [first, second],
              "overwrite invalidates the matching scope in another window")
        await gate.release()
        search.submit(query: "bird", mode: .text)
        await eventually("resubmitting analyzes the replacement content") {
            search.status == .finished(matches: 0) && viewer.folder.items.isEmpty
        }
        try await Task.sleep(for: .milliseconds(75))
        check(otherSearch.status == .idle && otherViewer.folder.items.map(\.url) == [first, second],
              "a late pre-overwrite request never reinstates its projection")
    }

    private static func checkPair(in folder: URL) async throws {
        let unrelated = try makePhoto("a.jpg", under: folder)
        let jpeg = try makePhoto("b.jpg", under: folder)
        let raw = folder.appendingPathComponent("b.arw")
        try Data([0]).write(to: raw)
        let otherMatch = try makePhoto("c.jpg", under: folder)
        let gate = AnalysisGate()
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 3) { url, _ in
            if url == otherMatch { await gate.wait() }
            return .init(text: url == jpeg || url == otherMatch ? "bird" : (url == raw ? "raw" : ""))
        }
        let (window, viewer) = makeViewer(opening: jpeg)
        defer { window.close() }
        await eventually("RAW/JPEG fixture displays its JPEG") { viewer.debugHasImage }
        let search = try mount(viewer, engine)
        search.submit(query: "bird", mode: .text)
        await eventually("the JPEG pair is an incremental hit") {
            viewer.folder.items.map(\.url) == [jpeg]
        }
        viewer.switchRawJPEGMember(nil)
        check(viewer.folder.items.map(\.url) == [raw] && viewer.folder.current?.url == raw,
              "V shows the RAW member and keeps unrelated photos excluded")
        await gate.release()
        await eventually("late progress keeps the RAW representative and existing result order") {
            search.status == .finished(matches: 2) && viewer.folder.items.map(\.url) == [raw, otherMatch]
                && viewer.folder.current?.url == raw
        }
        viewer.switchRawJPEGMember(nil)
        check(search.status == .finished(matches: 2) && viewer.folder.items.map(\.url) == [jpeg, otherMatch],
              "V toggles back to JPEG without clearing the completed query")
        viewer.switchRawJPEGMember(nil)
        search.reset()
        check(viewer.folder.items.map(\.url) == [unrelated, raw, otherMatch] && viewer.folder.current?.url == raw,
              "clearing restores base order while retaining the switched representative")
        search.submit(query: "raw", mode: .text)
        await eventually("a new query analyzes the newly selected RAW representative") {
            search.status == .finished(matches: 1) && viewer.folder.items.map(\.url) == [raw]
        }
    }

    private static func makeViewer(opening photo: URL) -> (NSWindow, ViewerViewController) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let viewer = ViewerViewController()
        window.contentViewController = viewer
        viewer.open(url: photo)
        return (window, viewer)
    }

    private static func mount(_ viewer: ViewerViewController, _ engine: EpiczPhotoSearch) throws -> EpiczPhotoSearchController {
        guard let search = viewer.mountPhotoSearch(engine: engine) else { throw CocoaError(.featureUnsupported) }
        return search
    }

    private static func makeFolder(_ name: String, under parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private static func makePhoto(_ name: String, under folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        guard let context = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    private static func eventually(_ message: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        check(condition(), message)
    }

    private static func check(_ passed: Bool, _ message: String) {
        checks += 1
        if !passed { failures += 1 }
        print("PHOTOSEARCH REGRESSION \(passed ? "ok" : "FAIL") \(message)")
    }
}

private actor AnalysisGate {
    private var open = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        if open { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        open = true
        waiting?.resume()
        waiting = nil
    }
}
