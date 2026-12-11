import AppKit
import ImageIO
import UniformTypeIdentifiers

@main
@MainActor
struct PhotoSearchIntegrationTests {
    private static var checks = 0
    private static var failures = 0

    static func main() async {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.merging([
            "mergeRawJPEG": true,
            "sortKey": SortKey.name.rawValue,
            "sortFollowsFinder": false,
            "sortReversed": true,
            "showVideos": true,
            "toolbarMode": "edges",
            "showFileName": true,
            "infoPanelDocked": false,
            "showRecents": false,
            "openInPeek": false,
            "extDiskCacheEnabled": false,
        ]) { _, value in value }, forName: UserDefaults.argumentDomain)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("epicz-photo-search-\(UUID())", isDirectory: true).standardizedFileURL
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            try checkProjection(in: makeFolder("projection", under: root))
            try await checkFolderToolbar(in: makeFolder("toolbar", under: root))
            try await checkViewerLifecycle(in: root)
        } catch {
            check(false, "integration fixtures: \(error)")
        }
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        print("PHOTOSEARCH INTEGRATION summary checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    private static func checkProjection(in folder: URL) throws {
        let photo = try makePhoto("charlie.jpg", in: folder, type: .jpeg)
        let other = try makePhoto("alpha.png", in: folder)
        let rejected = try makePhoto("bravo.png", in: folder)
        let raw = folder.appendingPathComponent("charlie.arw", isDirectory: false)
        let video = folder.appendingPathComponent("standalone.mov", isDirectory: false)
        try Data([0]).write(to: raw)
        try Data([0]).write(to: video)

        let model = FolderModel()
        check(model.open(url: folder), "synthetic projection folder opens")
        model.setMarked(true, url: raw)
        model.setMarked(true, url: other)
        model.setMarked(true, url: video)
        let inventory = Set(model.allItems.map(\.url))
        check(model.setFilter(.marked), "existing mark filter applies")
        let baseline = model.items.map(\.url)
        check(baseline.contains(video), "marked video remains in the base list")
        check(model.photoSearchCandidates == [photo, other], "candidates preserve descending order and the visible RAW/JPEG representative")

        model.setPhotoSearchMatches([other, rejected, photo, raw, video], keeping: other)
        check(model.items.map(\.url) == [photo, other] && model.current?.url == other,
              "projection intersects base candidates and retains preferred selection")
        model.setPhotoSearchMatches([])
        check(model.items.isEmpty && model.current == nil && model.index == 0,
              "zero matches is a valid projection")
        check(model.filter == .marked && Set(model.allItems.map(\.url)) == inventory && model.pairPartner(of: photo) == raw,
              "empty projection preserves filter, inventory and RAW pairing")
        check(model.photoSearchCandidates == [photo, other], "a partial or empty result cannot replace the base search candidates")

        model.setPhotoSearchMatches(nil, keeping: other)
        check(model.items.map(\.url) == baseline && model.current?.url == other,
              "clearing restores complete base order, including videos")
        model.setPhotoSearchMatches([photo, other], keeping: other)
        model.remove(urls: [other])
        model.setPhotoSearchMatches(nil, keeping: other)
        check(model.items.map(\.url) == baseline.filter { $0 != other } && model.current?.url != other,
              "restoring a search never resurrects a removed file")
    }

    private static func children(_ root: NSView) -> [NSView] {
        root.subviews.flatMap { [$0] + children($0) }
    }

    private static func checkFolderToolbar(in directory: URL) async throws {
        let first = try makePhoto("a-long-filename-for-truncation-in-a-narrow-window.png", in: directory)
        let second = try makePhoto("b.png", in: directory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        defer { window.close() }
        let viewer = ViewerViewController()
        window.contentViewController = viewer
        if CommandLine.arguments.contains("-NSForceRightToLeftWritingDirection") {
            check(viewer.view.userInterfaceLayoutDirection == .rightToLeft, "the Arabic fixture exercises native right-to-left layout")
        }
        window.setContentSize(NSSize(width: 640, height: 420))
        viewer.open(url: first)
        await eventually("folder toolbar photo opens") { viewer.debugHasImage }
        viewer.setControlsVisible(true)
        try? await Task.sleep(for: .milliseconds(200))
        viewer.view.layoutSubtreeIfNeeded()
        let views = children(viewer.view)
        guard let corner = views.compactMap({ $0 as? ViewerCornerBar }).first else { check(false, "folder corner exists"); return }
        let buttons = children(corner).compactMap { $0 as? ToolbarButton }
        check(buttons.count == 6, "folder uses six title controls")
        let count = views.compactMap { $0 as? NSTextField }.first { $0.stringValue == L10n.f("photoLibrary.position", "%d / %d", 2, 2) }
        check(count != nil, "left title shows the current position in the filtered order")
        check(ShortcutAction.photoSearch.defaultCombo == KeyCombo(keyCode: 3, mods: .command, chars: "f") && ShortcutAction.searchContent.defaultCombo == nil,
              "Command-F opens the shared search command in both editions")
        let searchAction = #selector(ViewerViewController.showPhotoSearch(_:))
        let searchButton = buttons.first { $0.action == searchAction }
        check(searchButton?.target === viewer && searchButton?.toolTip == Shortcuts.tooltip(ShortcutAction.photoSearch.title, .photoSearch),
              "search button follows the folder keyboard action and its configured shortcut")
        let fixed = buttons.filter { $0 !== searchButton }
        func rect(_ view: NSView) -> NSRect { view.convert(view.bounds, to: viewer.view) }
        let fixedFrames = fixed.map(rect)
        let filename = views.first { $0.identifier?.rawValue == "folder.filenameHUD" }
        let metadata = [count as NSView?, filename].compactMap { $0 }
        let metadataFrames = metadata.map(rect)
        viewer.toggleInfoPanel(nil)
        viewer.view.layoutSubtreeIfNeeded()
        let canvas = rect(viewer.imageView)
        let restingSearch = searchButton.map(rect)
        if let searchButton {
            let center = searchButton.convert(NSPoint(x: searchButton.bounds.midX, y: searchButton.bounds.midY), to: nil)
            let hit = viewer.view.superview?.hitTest(center)
            check(hit === searchButton || hit?.isDescendant(of: searchButton) == true, "mouse hit testing reaches the folder search button")
        }
        searchButton?.performClick(nil)
        viewer.perform(.photoSearch)
        viewer.setControlsVisible(false)
        try? await Task.sleep(for: .milliseconds(450))
        viewer.view.layoutSubtreeIfNeeded()
        let fields = children(viewer.view).compactMap { $0 as? NSSearchField }.filter { !$0.isHiddenOrHasHiddenAncestor }
        guard fields.count == 1, let field = fields.first, let bar = children(viewer.view).compactMap({ $0 as? EpiczPhotoSearchBar }).first,
              let searchButton, let editor = field.currentEditor() as? NSTextView else {
            check(false, "keyboard and mouse focus one search field that survives the hover timeout")
            return
        }
        check(corner.alphaValue > 0.99 && !rect(corner).intersects(rect(bar)) && rect(bar).maxY < rect(corner).minY
              && abs(rect(bar).midX - viewer.view.bounds.midX) <= 1,
              "narrow search stays centered below the visible header")
        check(!searchButton.isHiddenOrHasHiddenAncestor && searchButton.state == .on && rect(searchButton) == restingSearch,
              "narrow search keeps the magnifier active and stationary")
        let info = views.compactMap { $0 as? InfoPanelView }.first
        let live = views.compactMap { $0 as? LiveBadge }.first
        check(info.map { !$0.isHidden && rect($0).maxY + 6 <= rect(bar).minY } == true,
              "floating folder Info stays below search")
        check(live.map { rect($0).maxY + 6 <= rect(bar).minY } == true,
              "the folder Live badge has clear space below search")
        check(fixed.map(rect) == fixedFrames && metadata.map(rect) == metadataFrames && rect(viewer.imageView) == canvas,
              "opening narrow search fixes the metadata, canvas and five trailing hit targets in place")
        if let count, let filename {
            let inOrder = viewer.view.userInterfaceLayoutDirection == .rightToLeft ? rect(filename).maxX <= rect(count).minX : rect(count).maxX <= rect(filename).minX
            check(!count.isHiddenOrHasHiddenAncestor && !filename.isHiddenOrHasHiddenAncestor && rect(filename).width > 16 &&
                  inOrder && !rect(count).intersects(rect(corner)) && !rect(filename).intersects(rect(corner)),
                  "filename and count stay together clear of expanded search at 640 points")
        }
        bar.restoreQuery("fixture", mode: .text)
        let selection = NSRange(location: 2, length: 3)
        editor.setSelectedRange(selection)
        let searchFrame = rect(bar)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            viewer.view.layoutSubtreeIfNeeded()
            check(rect(bar) == searchFrame && fixed.map(rect) == fixedFrames && metadata.map(rect) == metadataFrames,
                  "changing to \(appearance.rawValue) keeps the narrow header and search in place")
            check(window.firstResponder === editor && editor.string == "fixture" && editor.selectedRange() == selection,
                  "changing to \(appearance.rawValue) preserves the focused search query and selection")
        }
        func trailingOffset(_ frame: NSRect) -> CGFloat {
            viewer.view.userInterfaceLayoutDirection == .rightToLeft ? frame.minX : viewer.view.bounds.maxX - frame.maxX
        }
        let fixedOffsets = fixedFrames.map(trailingOffset)
        for (width, inline) in [(1400, true), (640, false)] {
            window.setContentSize(NSSize(width: width, height: 420))
            viewer.view.layoutSubtreeIfNeeded()
            check(rect(corner).contains(rect(bar)) == inline && searchButton.isHiddenOrHasHiddenAncestor == inline,
                  "resizing to \(width) moves the same field to the expected search row")
            check(window.firstResponder === editor && field.currentEditor() === editor && editor.string == "fixture"
                  && editor.selectedRange() == selection && children(bar).compactMap { $0 as? NSSegmentedControl }.first?.selectedSegment == 2,
                  "resizing to \(width) preserves the field editor, selection, query and scope")
            check(fixed.map(rect).map(trailingOffset) == fixedOffsets && metadata.map(rect).map(\.midY) == metadataFrames.map(\.midY),
                  "resizing to \(width) preserves toolbar anchors and metadata heights")
        }
        let exitButton = children(bar).first { $0.identifier?.rawValue == "photoSearch.exit" } as? NSButton
        check(exitButton?.isHiddenOrHasHiddenAncestor == false, "narrow folder toolbar exposes Exit Search")
        exitButton?.performClick(nil)
        check(bar.superview == nil && viewer.folder.current?.url == first && metadata.map(rect) == metadataFrames,
              "Exit Search collapses the field, preserves the photo and keeps the header in place")
        check(window.firstResponder === viewer.imageView, "Exit Search returns keyboard navigation to the folder canvas")
        viewer.filmstrip.collectionView.selectionIndexPaths = [IndexPath(item: 0, section: 0), IndexPath(item: 1, section: 0)]
        let ratingMenu = buttons.compactMap(\.menu).first { $0.items.contains(where: { $0.tag == 5 }) }
        let rate = ratingMenu?.items.first { $0.tag == 4 }
        check(rate != nil, "star offers ratings for the current photo")
        if let rate, let action = rate.action { _ = NSApp.sendAction(action, to: rate.target, from: rate) }
        check(viewer.folder.items.first { $0.url == first }?.rating == 4 && viewer.folder.items.first { $0.url == second }?.rating != 4,
              "star affects the current photo even during a filmstrip multiselection")
        check(viewer.filmstrip.collectionView.selectionIndexPaths.count == 2, "star preserves the filmstrip selection")
        check(ratingMenu?.items.contains(where: { $0.action == #selector(ViewerViewController.toggleMarkedOnly(_:)) }) == true &&
              ratingMenu?.items.contains(where: { $0.submenu?.items.contains(where: { $0.action == #selector(ViewerViewController.setRatingFilter(_:)) }) == true }) == true,
              "star offers picked and minimum-rating filters")
        let pick = ratingMenu?.items.first { $0.action == #selector(ViewerViewController.toggleMark(_:)) }
        if let pick, let action = pick.action { _ = NSApp.sendAction(action, to: pick.target, from: pick) }
        check(viewer.folder.items.filter(\.marked).map(\.url) == [first] && viewer.filmstrip.collectionView.selectionIndexPaths.count == 2,
              "star marks just the current synthetic photo and keeps the multiselection")
        viewer.show(photo: second)
        check(count?.stringValue == L10n.f("photoLibrary.position", "%d / %d", 1, 2), "position updates on navigation")
        viewer.toggleMarkedOnly(nil)
        check(viewer.folder.filter == .marked && viewer.folder.current?.url == first, "existing pick filter applies")
        viewer.showPhotoSearch(nil)
        let activeExit = children(viewer.view).first { $0.identifier?.rawValue == "photoSearch.exit" } as? NSButton
        activeExit?.performClick(nil)
        check(viewer.folder.filter == .marked && viewer.folder.count == 1 && viewer.folder.current?.url == first,
              "exiting search leaves the pick filter and current photo intact")
    }

    private static func checkViewerLifecycle(in root: URL) async throws {
        let firstFolder = try makeFolder("viewer-first", under: root)
        let secondFolder = try makeFolder("viewer-second", under: root)
        let thirdFolder = try makeFolder("viewer-third", under: root)
        let first = try makePhoto("a.png", in: firstFolder)
        let second = try makePhoto("b.png", in: firstFolder)
        let next = try makePhoto("next.png", in: secondFolder)
        let last = try makePhoto("last.png", in: thirdFolder)
        let probe = SearchProbe()
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
            await probe.analyze(url)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 750, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let viewer = ViewerViewController()
        window.contentViewController = viewer
        viewer.open(url: second)
        window.setContentSize(NSSize(width: 640, height: 420))
        await eventually("viewer displays the original photo") { viewer.debugHasImage }
        guard let controller = viewer.mountPhotoSearch(engine: engine) else {
            check(false, "viewer mounts a search controller for an open folder")
            return
        }
        let baseline = viewer.folder.items.map(\.url)
        controller.submit(query: "bird", mode: .text)
        await eventually("viewer submits both images") { await probe.hasStarted([first, second]) }
        viewer.view.layoutSubtreeIfNeeded()
        let active = children(controller.bar).compactMap { $0 as? NSControl }.filter { !$0.isHiddenOrHasHiddenAncestor }
        let field = active.first { $0 is NSSearchField }
        let stop = active.first { $0.identifier?.rawValue == "photoSearch.stop" }
        let exit = active.first { $0.identifier?.rawValue == "photoSearch.exit" }
        check((field?.bounds.width ?? 0) >= 96 && stop != nil && exit != nil
              && active.contains { $0 is NSPopUpButton || $0 is NSSegmentedControl },
              "running search fits the field, mode, Stop, and Exit at minimum width")
        await probe.release(first, text: "bird")
        await eventually("viewer applies the partial projection while another image is running") {
            viewer.folder.items.map(\.url) == [first] && viewer.folder.current?.url == first
        }
        let editorBeforeResize = (field as? NSSearchField)?.currentEditor()
        let statusBeforeResize = controller.status
        let mountedParent = controller.bar.superview
        for width in [1400, 640] {
            window.setContentSize(NSSize(width: width, height: 420))
            viewer.view.layoutSubtreeIfNeeded()
            check(controller.isMounted && controller.bar.superview === mountedParent && controller.status == statusBeforeResize
                  && viewer.folder.items.map(\.url) == [first] && (field as? NSSearchField)?.currentEditor() === editorBeforeResize,
                  "resizing to \(width) preserves the mounted search and its partial results")
        }
        controller.reset()
        check(viewer.folder.items.map(\.url) == baseline && viewer.folder.current?.url == second,
              "viewer reset restores original order and selected URL")
        await probe.release(second, text: "bird")

        controller.submit(query: "zebrafish", mode: .text)
        await probe.release(second, text: "unrelated")
        await eventually("viewer displays a zero-match projection") {
            controller.status == .finished(matches: 0) && viewer.folder.items.isEmpty
        }
        check(viewer.folder.folderURL == firstFolder && !viewer.isEmpty && !viewer.emptyState.isHidden && !viewer.debugHasImage,
              "zero-match state keeps the folder open and replaces the previous image with the empty view")
        let filterItem = NSMenuItem(title: "", action: #selector(ViewerViewController.toggleMarkedOnly(_:)), keyEquivalent: "")
        check(viewer.validateMenuItem(filterItem), "folder filter remains available when search finds no photo")
        let editor = window.firstResponder as? NSTextView
        check(!controller.bar.isHiddenOrHasHiddenAncestor && editor?.delegate is NSSearchField,
              "zero matches leave the search field visible and focused")

        viewer.open(url: next)
        guard let nextController = viewer.mountPhotoSearch(engine: engine) else {
            check(false, "viewer can mount search after changing folders")
            await probe.drain()
            return
        }
        nextController.submit(query: "bird", mode: .text)
        await eventually("new folder replaces the candidate scope") { await probe.hasStarted([next]) }
        let added = try makePhoto("new.png", in: secondFolder)
        viewer.folderDidChange(removing: true)
        check(nextController.status == .idle && Set(viewer.folder.photoSearchCandidates) == [next, added],
              "same-folder rescan invalidates the old query and updates candidates")
        await probe.release(next, text: "bird")

        let startsBeforeSwitch = await probe.numberOfStarts(next)
        nextController.submit(query: "bird", mode: .text)
        await eventually("resubmission analyzes the updated scope") {
            let nextStarts = await probe.numberOfStarts(next)
            let addedStarts = await probe.numberOfStarts(added)
            return nextStarts > startsBeforeSwitch && addedStarts > 0
        }
        viewer.open(url: last)
        check(viewer.folder.items.map(\.url) == [last] && controller.status == .idle,
              "a folder switch resets the search projection")
        await probe.release(next, text: "bird")
        await probe.release(added, text: "bird")

        guard let lastController = viewer.mountPhotoSearch(engine: engine) else {
            check(false, "viewer remounts search for the third folder")
            await probe.drain()
            return
        }
        lastController.submit(query: "bird", mode: .text)
        await eventually("late old-folder analysis leaves the new folder unchanged") {
            let started = await probe.hasStarted([last])
            return started && viewer.folder.items.map(\.url) == [last]
        }
        viewer.showStartPage()
        check(viewer.folder.folderURL == nil && !lastController.isMounted && lastController.status == .idle,
              "returning to the start page closes search and drops the folder")
        await probe.release(last, text: "bird")

        viewer.open(url: next)
        guard let closingController = viewer.mountPhotoSearch(engine: engine) else {
            check(false, "viewer mounts search before window close")
            await probe.drain()
            return
        }
        let priorNextStarts = await probe.numberOfStarts(next)
        closingController.submit(query: "bird", mode: .text)
        await eventually("window close race starts a new analysis") { await probe.numberOfStarts(next) > priorNextStarts }
        window.close()
        check(!closingController.isMounted && closingController.status == .idle,
              "closing the window invalidates and unmounts search")
        await probe.release(next, text: "bird")
        await probe.drain()
    }

    private static func makeFolder(_ name: String, under root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private static func makePhoto(_ name: String, in folder: URL, type: UTType = .png) throws -> URL {
        let url = folder.appendingPathComponent(name, isDirectory: false)
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    private static func eventually(_ message: String, _ condition: () async -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        repeat {
            if await condition() {
                check(true, message)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        } while clock.now < deadline
        check(false, message)
    }

    private static func check(_ passed: Bool, _ message: String) {
        checks += 1
        if !passed { failures += 1 }
        print("PHOTOSEARCH INTEGRATION \(passed ? "ok" : "FAIL") \(message)")
    }
}

private actor SearchProbe {
    private var starts: [URL: Int] = [:]
    private var blocked: [URL: CheckedContinuation<String, Never>] = [:]
    private var released: [URL: String] = [:]
    private var drained = false

    func hasStarted(_ urls: Set<URL>) -> Bool { urls.allSatisfy { numberOfStarts($0) > 0 } }
    func numberOfStarts(_ url: URL) -> Int { starts[url, default: 0] }

    func analyze(_ url: URL) async -> EpiczPhotoSearch.Analysis {
        starts[url, default: 0] += 1
        let text = await withCheckedContinuation { continuation in
            if let text = released.removeValue(forKey: url) {
                continuation.resume(returning: text)
            } else if drained {
                continuation.resume(returning: "")
            } else {
                blocked[url] = continuation
            }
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
        drained = true
        for continuation in blocked.values { continuation.resume(returning: "") }
        blocked.removeAll()
    }
}
