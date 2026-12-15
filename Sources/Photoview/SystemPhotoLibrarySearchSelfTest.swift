#if DEBUG
import AppKit
import CryptoKit
import Photos

/// The host runs this on the main thread. No Photos framework or real assets
/// are involved; analyzers and similarity are stubs.
@MainActor
enum SystemPhotoLibrarySearchSelfTest {
    static func run() async -> Int32 {
        var failures: Int32 = 0
        var checks = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result {
                failures += 1
                NSLog("LIBSEARCH FAIL %@", description)
            }
        }

        testToolbarLayout(check)
        if ProcessInfo.processInfo.environment["FLIPIC_LIBRARY_SEARCH_LAYOUT_ONLY"] != "1" {
            await testEngine(check)
            await testCache(check)
            await testFilter(check)
            await testCleanup(check)
            await testController(check)
            await testDockedSearchViewport(check)
            await testPickFilteredSearch(check)
            await testReviewCommand(check)
            await testSearchBatches(check)
        }

        NSLog("LIBSEARCH summary checks=%d failures=%d language=%@", checks, failures, AppLanguage.identifier ?? "default")
        return failures
    }

    // MARK: - Viewer integration

    private final class SearchToolbarTestWindow: NSWindow {
        private(set) var keyLoopUpdates = 0

        override func recalculateKeyViewLoop() {
            super.recalculateKeyViewLoop()
            keyLoopUpdates += 1
        }
    }

    private static func testToolbarLayout(_ check: (Bool, String) -> Void) {
        let defaults = UserDefaults.standard
        let savedToolbar = ["toolbarMode", "toolbarHidden"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedToolbar { defaults.set(value, forKey: key) } }
        ViewerViewController.toolbarMode = .edges
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let source = SearchFakeLibrary()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: SystemPhotoLibraryToolsSelfTest.Details(), preferences: preferences)
        let window = SearchToolbarTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 600),
                                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentViewController = viewer
        window.setContentSize(NSSize(width: 1500, height: 600))
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        if CommandLine.arguments.contains("-NSForceRightToLeftWritingDirection") {
            check(root.userInterfaceLayoutDirection == .rightToLeft, "the Arabic fixture exercises AppKit right-to-left layout")
        }
        source.loads.last?.finish([], SearchFakeAssets(count: 8))
        source.requests.last { $0.size == PHImageManagerMaximumSize }?.finish(.image(dummyPixel!, final: true))
        viewer.zoomIn(nil)
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        let nativeControls = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(window.standardWindowButton)
        let discovery = descendants(viewer.tools.corner).compactMap { $0 as? ToolbarButton }.filter {
            ["guide.context", "menu.workbench"].contains($0.identifier?.rawValue ?? "")
        }
        #if !FLIPIC_PRO
        check(discovery.count == 2 && discovery.allSatisfy { $0.image != nil && $0.target === NSApp.delegate },
              "help and workbench have visible icons and route to the application")
        #endif
        let titleControls = [viewer.albums, viewer.tools.sort, viewer.tools.pickFilter, viewer.tools.search,
                             viewer.tools.info, viewer.tools.pin, viewer.tools.share] + discovery
        check([viewer.tools.search, viewer.tools.pickFilter].allSatisfy { $0.isDescendant(of: viewer.tools.corner) },
              "search and rating share the corner material with the browsing tools")
        let trailingControls = [viewer.tools.pickFilter, viewer.tools.sort, viewer.tools.info, viewer.tools.pin, viewer.tools.share] + discovery
        let restingFrames = trailingControls.map(rect)
        func trailingOffset(_ frame: NSRect) -> CGFloat {
            root.userInterfaceLayoutDirection == .rightToLeft ? frame.minX - rect(root).minX : rect(root).maxX - frame.maxX
        }
        let restingOffsets = restingFrames.map(trailingOffset)
        for control in nativeControls + titleControls {
            let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            let hit = root.superview?.hitTest(point)
            check(hit === control || hit?.isDescendant(of: control) == true,
                  "window frame delivers clicks to \(control.identifier?.rawValue ?? String(describing: control))")
        }
        for control in [viewer.tools.search] + trailingControls {
            let inset = control.bounds.insetBy(dx: 2, dy: 2)
            let points = [NSPoint(x: inset.minX, y: inset.minY), NSPoint(x: inset.maxX, y: inset.maxY)]
            check(points.allSatisfy { point in
                let hit = root.superview?.hitTest(control.convert(point, to: nil))
                return hit === control || hit?.isDescendant(of: control) == true
            }, "the outer corners of each 32 × 28 toolbar hit target receive clicks")
        }
        if let zoom = nativeControls.last {
            let lights = zoom.convert(zoom.bounds, to: nil)
            let album = viewer.titleBar.convert(viewer.albums.alignmentRect(forFrame: viewer.albums.frame), to: nil)
            let gap = root.userInterfaceLayoutDirection == .rightToLeft ? lights.minX - album.maxX : album.minX - lights.maxX
            check(abs(gap - 12) <= 2 && abs(lights.midY - album.midY) <= 2,
                  "the album is aligned beside the actual traffic lights in this writing direction (gap=\(gap), album=\(album), lights=\(lights))")
            let dragPoint = NSPoint(x: root.bounds.midX, y: lights.midY)
            viewer.canvas.fit()
            let origin = window.frame.origin
            if let hit = root.superview?.hitTest(dragPoint), hit === viewer.canvas {
                SystemPhotoLibraryPreviewSelfTest.drag(hit, from: dragPoint, in: window)
            }
            check(window.frame.minX == origin.x + 12 && viewer.canvas.viewState.fit,
                  "a drag through unused title space moves the fitted window while keeping the image fitted")
            window.setFrameOrigin(origin)
            viewer.zoomIn(nil)
        }
        check(rect(viewer.canvas).maxY == rect(root).maxY, "the photo extends to the window top with visible tools")
        let icon = viewer.tools.info.convert(viewer.tools.info.bounds, to: root)
        let count = viewer.position.convert(viewer.position.bounds, to: root)
        viewer.filenameHUD.setDisplayedName(String(repeating: "Long photo filename ", count: 6) + ".jpg")
        root.layoutSubtreeIfNeeded()
        let filename = viewer.filenameHUD.convert(viewer.filenameHUD.bounds, to: root)
        let metadata = [viewer.albums, viewer.positionHUD, viewer.filenameHUD] as [NSView]
        func leadingAnchor(_ frame: NSRect) -> NSPoint {
            let x = root.userInterfaceLayoutDirection == .rightToLeft ? rect(root).maxX - frame.maxX : frame.minX - rect(root).minX
            return NSPoint(x: x, y: rect(root).maxY - frame.midY)
        }
        let restingMetadata = metadata.map { leadingAnchor(rect($0)) }
        let restingMagnifier = trailingOffset(rect(viewer.tools.search))
        let restingMagnifierY = rect(root).maxY - rect(viewer.tools.search).midY
        check(abs((root.bounds.maxY - icon.midY) - 23) < 0.1 && abs(count.midY - filename.midY) <= 0.5,
              "the counter shares the filename centerline and Info keeps its toolbar position")
        viewer.toggleInfoPanel(nil)
        viewer.showLibraryPhotoSearch(nil)

        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        guard let bar = descendants(root).compactMap({ $0 as? EpiczPhotoSearchBar }).first,
              let field = descendants(bar).compactMap({ $0 as? NSSearchField }).first,
              let segmented = descendants(bar).compactMap({ $0 as? NSSegmentedControl }).first
        else { check(false, "missing native search controls"); return }
        if PhotoSearchVision.usesLimitedOCR {
            let warning = L10n.t("photoSearch.limitedOCR", "")
            check(!warning.isEmpty && field.toolTip == warning && field.accessibilityHelp() == warning,
                  "the search field explains the Rosetta text recognition limit")
            bar.restoreQuery("", mode: .content)
            check(field.toolTip == nil && field.accessibilityHelp() == nil && segmented.toolTip == nil,
                  "Content search hides help unrelated to its recognition mode")
            bar.restoreQuery("", mode: .text)
            check(field.toolTip == warning && segmented.toolTip == warning && segmented.accessibilityHelp() == warning,
                  "Text search explains the Rosetta recognition limit in the field and scope controls")
            bar.restoreQuery("", mode: .all)
        }
        root.layoutSubtreeIfNeeded()
        let wideToolbar = rect(viewer.tools.corner)
        let wideSearch = rect(bar)
        check(wideToolbar.insetBy(dx: -0.5, dy: -0.5).contains(wideSearch) && viewer.tools.search.isHiddenOrHasHiddenAncestor,
              "at wide widths the field replaces the magnifier inside the toolbar backing (\(wideSearch) in \(wideToolbar))")
        check(restingFrames == trailingControls.map(rect), "opening search fixes all trailing hit targets in place")
        func rect(_ view: NSView) -> NSRect {
            // AppKit includes shadow and focus-ring outsets in the frames of legacy bezels.
            if view is NSControl, let parent = view.superview {
                return parent.convert(view.alignmentRect(forFrame: view.frame), to: nil)
            }
            return view.convert(view.bounds, to: nil)
        }
        func checkRow(_ action: String, context: String) -> NSRect {
            let controls = descendants(bar).filter { !$0.isHiddenOrHasHiddenAncestor }
            let mode = controls.filter { $0 is NSSegmentedControl || $0 is NSPopUpButton }
            let status = controls.compactMap { $0 as? NSTextField }.first { $0 !== field && $0.toolTip != nil }
            let button = controls.first { $0.identifier?.rawValue == action }
            let exit = controls.first { $0.identifier?.rawValue == "photoSearch.exit" }
            guard mode.count == 1, let status, let button, let exit else {
                check(false, "\(context) has one mode control, a status and both actions")
                return .zero
            }
            for item in [field, mode[0], button, exit] as [NSView] {
                let frame = rect(item)
                let hit = root.superview?.hitTest(NSPoint(x: frame.midX, y: frame.midY))
                check(hit === item || hit?.isDescendant(of: item) == true, "\(context) delivers clicks to each search control")
            }
            let exitBounds = exit.convert(exit.bounds, to: bar)
            check(bar.bounds.contains(exitBounds), "\(context) contains the full Exit bezel (exit=\(exitBounds), bar=\(bar.bounds))")
            let statusFrame = rect(status)
            check(root.superview?.hitTest(NSPoint(x: statusFrame.midX, y: statusFrame.midY)) === viewer.canvas,
                  "\(context) delivers canvas gestures through the search status")
            let row = ([field, mode[0], status, button, exit] as [NSView]).map(rect)
            let hudCenter = rect(bar).midY
            check(row.allSatisfy { abs($0.midY - hudCenter) <= 0.5 },
                  "\(context) centers search controls vertically inside the shared HUD (row=\(row), center=\(hudCenter))")
            let ordered = zip(row, row.dropFirst()).allSatisfy { leading, trailing in
                root.userInterfaceLayoutDirection == .rightToLeft ? trailing.maxX <= leading.minX : leading.maxX <= trailing.minX
            }
            check(rect(root).insetBy(dx: 8, dy: 0).contains(rect(bar))
                  && row.allSatisfy { abs($0.midY - row[0].midY) < 2 && rect(bar).contains($0) }
                  && ordered
                  && field.frame.width >= 96 && button.frame.width >= button.intrinsicContentSize.width - 1
                  && exit.frame.width >= exit.intrinsicContentSize.width - 1
                  && status.frame.width >= status.intrinsicContentSize.width - 1,
                  "\(context) lays out interactive controls and status in one row (row=\(row), bar=\(rect(bar)), widths=\([button.intrinsicContentSize.width, exit.intrinsicContentSize.width, status.intrinsicContentSize.width]))")
            check(status.toolTip == status.accessibilityLabel() && status.toolTip?.contains(bar.statusSuffix) == true,
                  "\(context) exposes full status and batch range in the tooltip and accessibility label")
            return rect(button)
        }
        let query = "IMG_0003"
        bar.restoreQuery(query, mode: .text)
        guard let editor = field.currentEditor() as? NSTextView else {
            check(false, "opening the toolbar focuses its search field")
            return
        }
        let arguments = CommandLine.arguments
        let screenshotDirectory: URL?
        if ProcessInfo.processInfo.environment["FLIPIC_LIBRARY_SEARCH_SCREENSHOTS"] == "1",
           let index = arguments.firstIndex(of: "--epicz-library-search-test"), arguments.indices.contains(index + 1) {
            screenshotDirectory = RawPairSelfTest.isolatedFixtures(at: arguments[index + 1])
        } else {
            screenshotDirectory = nil
        }
        let selection = NSRange(location: 3, length: 2)
        editor.setSelectedRange(selection)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            var placements: [Bool] = []
            for width in [1500, 1400, 1200, 1000, 800, 640, 800, 1000, 1200, 1500] {
                let previousKeyLoopUpdates = window.keyLoopUpdates
                let hadModeMenu = segmented.isHidden
                let context = "\(AppLanguage.identifier ?? "default") \(appearance.rawValue) at \(width)"
                window.setContentSize(NSSize(width: width, height: width == 640 ? 420 : 600))
                bar.showNextBatch(false)
                bar.statusSuffix = " · " + L10n.f("photoSearch.batchRange", "第 %1$@–%2$@ 张，共 %3$@ 张 · 已索引 %4$@",
                                                     "1", "2,000", "20,000", "1,234")
                bar.updateStatus(.searching(processed: 1_234, total: 2_000, matches: 999))
                root.layoutSubtreeIfNeeded()
                check(rect(viewer.canvas).maxY == rect(root).maxY, "\(context) keeps search floating over the full-height photo")
                if let panel = descendants(root).compactMap({ $0 as? InfoPanelView }).first {
                    check(!panel.isHidden && rect(panel).maxY <= min(rect(viewer.tools).minY, rect(bar).minY) - 6,
                          "\(context) leaves room for search and tools above Info")
                } else { check(false, "missing Info panel") }
                let stop = checkRow("photoSearch.stop", context: context)
                let isInline = rect(viewer.tools.corner).contains(rect(bar))
                if hadModeMenu != segmented.isHidden {
                    check(window.keyLoopUpdates > previousKeyLoopUpdates,
                          "\(context) recalculates keyboard navigation after changing the search layout")
                }
                placements.append(isInline)
                check(metadata.allSatisfy { !rect(viewer.tools.corner).intersects(rect($0)) && !rect(bar).intersects(rect($0)) },
                      "\(context) keeps search clear of album, filename and count")
                let currentMetadata = metadata.map { leadingAnchor(rect($0)) }
                check(zip(currentMetadata, restingMetadata).allSatisfy { abs($0.x - $1.x) <= 1 && abs($0.y - $1.y) <= 1 },
                      "\(context) preserves the leading anchors and row centerlines (\(currentMetadata), expected \(restingMetadata))")
                if !isInline {
                    let magnifier = viewer.tools.search
                    let frame = rect(magnifier)
                    let hit = root.superview?.hitTest(NSPoint(x: frame.midX, y: frame.midY))
                    check(abs(rect(bar).midX - rect(root).midX) <= 1 && rect(bar).maxY < rect(viewer.tools.corner).minY,
                          "\(context) centers the floating search below the header")
                    check(!magnifier.isHiddenOrHasHiddenAncestor && magnifier.state == .on && hit === magnifier
                          && rect(root).maxY - frame.midY == restingMagnifierY && trailingOffset(frame) == restingMagnifier,
                          "\(context) keeps an active, clickable magnifier at its resting anchor")
                }
                let hitFrames = trailingControls.map(rect)
                let edgeOffsets = hitFrames.map(trailingOffset)
                check(edgeOffsets == restingOffsets,
                      "\(context) preserves all physical button anchors while indexing (\(edgeOffsets), expected \(restingOffsets))")
                if width == 640 {
                    check(rect(bar).maxY <= rect(root).maxY && rect(viewer.canvas).contains(rect(bar)),
                          "\(context) keeps compact search over the full-height photo")
                    if let popup = descendants(bar).compactMap({ $0 as? NSPopUpButton }).first,
                       !popup.isHiddenOrHasHiddenAncestor {
                        let modes = Array(popup.itemArray.dropFirst())
                        check(modes.count == 3 && modes.last?.state == .on
                              && popup.accessibilityValue() as? String == segmented.label(forSegment: 2),
                              "the compact mode menu preserves and announces the selected mode")
                        var submittedMode: EpiczPhotoSearch.Mode?
                        let submit = bar.onSubmit
                        bar.onSubmit = { _, mode in submittedMode = mode }
                        popup.menu?.performActionForItem(at: 2)
                        bar.onSubmit = submit
                        check(submittedMode == .content && segmented.selectedSegment == 1
                              && modes.first(where: { $0.tag == 1 })?.state == .on,
                              "changing the native menu resubmits the query and updates the segment and checkmark")
                        bar.restoreQuery(query, mode: .text)
                        editor.setSelectedRange(selection)
                    }
                }
                if let screenshotDirectory, width == 1400 && appearance == .darkAqua {
                    captureToolbar(root, in: screenshotDirectory, name: "photos-search-wide-dark", check: check)
                }
                bar.updateStatus(.finished(matches: 999))
                bar.showNextBatch(true)
                root.layoutSubtreeIfNeeded()
                let next = checkRow("photoSearch.nextBatch", context: context)
                check(abs(stop.midX - next.midX) < 1 && abs(stop.midY - next.midY) < 1,
                      "\(context) uses the same location for Stop and Next Batch (stop=\(stop), next=\(next))")
                check(field.currentEditor() === editor && window.firstResponder === editor && editor.string == query
                      && editor.selectedRange() == selection && segmented.selectedSegment == 2,
                      "\(context) preserves the active field editor, selection, query and mode")
                if let screenshotDirectory, width == 640 {
                    let theme = appearance == .aqua ? "light" : "dark"
                    captureToolbar(root, in: screenshotDirectory, name: "photos-search-minimum-\(theme)", check: check)
                }
            }
            check(placements.first == true && placements[5] == false && placements.last == true
                  && zip(placements, placements.dropFirst()).filter { $0 != $1 }.count == 2,
                  "\(appearance.rawValue) crosses the inline threshold once in each direction (\(placements))")
        }
        if let next = descendants(bar).compactMap({ $0 as? NSButton })
            .first(where: { $0.identifier?.rawValue == "photoSearch.nextBatch" }) {
            check(window.makeFirstResponder(next) && window.firstResponder === next,
                  "Next Batch can receive keyboard focus")
            bar.statusSuffix += " · 2,001"
            check(window.firstResponder === next, "refreshing coverage preserves focus on Next Batch")
            bar.showNextBatch(false)
            check(field.currentEditor() != nil && window.firstResponder === field.currentEditor(),
                  "removing Next Batch returns focus to the search field")
        } else { check(false, "missing Next Batch for keyboard focus check") }
        let positionText = viewer.position.stringValue
        viewer.position.stringValue = ""
        root.layoutSubtreeIfNeeded()
        let canvasBeforeCountChange = rect(viewer.canvas)
        let searchBeforeCountChange = rect(bar)
        viewer.position.stringValue = positionText
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        check(!positionText.isEmpty && rect(bar) == searchBeforeCountChange && rect(viewer.canvas) == canvasBeforeCountChange,
              "the position label can return from zero results without moving the search row or canvas")
        window.setContentSize(NSSize(width: 1500, height: 600))
        root.layoutSubtreeIfNeeded()
        preferences.set(false, forKey: "showFileName")
        SettingsWindowController.notify(.fileName)
        root.layoutSubtreeIfNeeded()
        check(viewer.filenameHUD.isHidden && rect(viewer.filenameHUD).width == 0, "a hidden filename HUD consumes zero title width")
        window.setContentSize(NSSize(width: 850, height: 600))
        root.layoutSubtreeIfNeeded()
        check(!rect(viewer.position).intersects(rect(bar)), "count stays clear of search when filename is hidden")
        preferences.set(true, forKey: "showFileName")
        SettingsWindowController.notify(.fileName)
        root.layoutSubtreeIfNeeded()
        check(!viewer.filenameHUD.isHidden && rect(viewer.filenameHUD).width > 16
              && !rect(viewer.filenameHUD).intersects(rect(bar)), "restoring the filename keeps the search clear")
        window.setContentSize(NSSize(width: 1500, height: 600))
        root.layoutSubtreeIfNeeded()
        viewer.showLibraryPhotoSearch(nil)
        let mountedEditor = field.currentEditor()
        viewer.toggleToolbar(nil)
        check(ViewerViewController.toolbarMode == .never && !bar.isHiddenOrHasHiddenAncestor &&
              mountedEditor != nil && field.currentEditor() === mountedEditor && window.firstResponder === mountedEditor &&
              !viewer.filenameHUD.isHiddenOrHasHiddenAncestor && !viewer.albums.isHiddenOrHasHiddenAncestor &&
              trailingControls.allSatisfy(\.isHiddenOrHasHiddenAncestor) && metadata.allSatisfy { !rect(bar).intersects(rect($0)) },
              "turning off the shared toolbar preserves the mounted search field, focus and title metadata")
        viewer.toggleToolbar(nil)
        check(ViewerViewController.toolbarMode == .edges && field.currentEditor() === mountedEditor &&
              window.firstResponder === mountedEditor && trailingControls.allSatisfy { !$0.isHiddenOrHasHiddenAncestor },
              "restoring the shared toolbar keeps focus and restores the browsing controls")
        let originalViewport = viewer.canvas.viewState
        if viewer.beginPeek() {
            check(rect(viewer.canvas) == rect(root), "peek fills the entire window")
            check(bar.isHiddenOrHasHiddenAncestor && viewer.searchIsMounted, "preview hides the mounted search group")
            viewer.endPeek()
            let restored = viewer.canvas.viewState
            check(!bar.isHiddenOrHasHiddenAncestor && viewer.searchIsMounted && restored.fit == originalViewport.fit
                  && abs(restored.zoom - originalViewport.zoom) < 0.01,
                  "leaving preview restores the search group and canvas zoom")
        } else { check(false, "could not enter preview with the search toolbar mounted") }
        viewer.searchController.close()
        root.layoutSubtreeIfNeeded()
        check(!viewer.searchIsMounted && bar.superview == nil && rect(viewer.canvas).maxY == rect(root).maxY,
              "closing search leaves the canvas at the window top")
        viewer.toggleInfoPanel(nil)
        // Sample the trailing-anchored reveal and collapse in a visible native window.
        window.setContentSize(NSSize(width: 1500, height: 600))
        window.orderBack(nil)
        root.layoutSubtreeIfNeeded()
        let fixed = trailingControls.map(rect)
        let restingWidth = rect(viewer.tools.corner).width
        var widths: [CGFloat] = []
        var collisions = false
        var moved = false
        var fieldInsets: [CGFloat] = []
        var fieldFollowsEdge = true
        var editorKeptFocus = true
        var buttonsKeptHits = true
        func sampleTransition() {
            let end = Date(timeIntervalSinceNow: EpiczPhotoSearchBar.transitionDuration + 0.15)
            repeat {
                root.layoutSubtreeIfNeeded()
                let surface = rect(viewer.tools.corner)
                widths.append(surface.width)
                if viewer.searchIsMounted {
                    let rtl = root.userInterfaceLayoutDirection == .rightToLeft
                    let fieldRect = rect(field)
                    fieldInsets.append(rtl ? surface.maxX - fieldRect.maxX : fieldRect.minX - surface.minX)
                    let x = rtl ? surface.maxX - 20 : surface.minX + 20
                    let point = field.convert(NSPoint(x: x, y: surface.midY), from: nil)
                    fieldFollowsEdge = fieldFollowsEdge && field.visibleRect.contains(point)
                    editorKeptFocus = editorKeptFocus && field.currentEditor() != nil && field.currentEditor() === window.firstResponder
                }
                collisions = collisions || [viewer.filenameHUD, viewer.position, viewer.albums].contains { surface.intersects(rect($0)) }
                moved = moved || fixed != trailingControls.map(rect)
                buttonsKeptHits = buttonsKeptHits && trailingControls.allSatisfy { button in
                    let frame = rect(button)
                    let hit = root.superview?.hitTest(NSPoint(x: frame.midX, y: frame.midY))
                    return hit === button || hit?.isDescendant(of: button) == true
                }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.008))
            } while Date() < end
        }
        let search = viewer.tools.search
        check(search.sendAction(search.action, to: search.target), "the magnifier opens the animated search row")
        sampleTransition()
        check(fieldFollowsEdge && editorKeptFocus && fieldInsets.allSatisfy { abs($0 - (fieldInsets.last ?? 0)) <= 1 },
              "the focused field follows the moving leading edge throughout opening (insets=\(fieldInsets), visible=\(fieldFollowsEdge), focus=\(editorKeptFocus))")
        segmented.selectedSegment = 1
        _ = segmented.sendAction(segmented.action, to: segmented.target)
        let activeScope: NSView? = segmented.isHidden ? descendants(bar).first { $0 is NSPopUpButton && !$0.isHidden } : segmented
        let transition = activeScope?.layer?.animation(forKey: kCATransition)
        check(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? transition == nil : transition?.duration == EpiczPhotoSearchBar.transitionDuration,
              "switching search scope uses the toolbar transition and honors Reduce Motion")
        let expandedWidth = rect(viewer.tools.corner).width
        let openingWidths = widths
        widths.removeAll()
        viewer.searchController.close()
        sampleTransition()
        check(!moved && !collisions && buttonsKeptHits && expandedWidth > restingWidth && widths.last == restingWidth,
              "both transitions keep metadata clear and all targets fixed and clickable (moved=\(moved), collisions=\(collisions), hits=\(buttonsKeptHits))")
        for samples in [openingWidths, widths] {
            let intermediate = samples.contains { restingWidth < $0 && $0 < expandedWidth }
            check(intermediate != NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  "the live transition animates between bounded widths and honors Reduce Motion (\(samples))")
        }
        window.setContentSize(NSSize(width: 640, height: 420))
        root.layoutSubtreeIfNeeded()
        let narrowMetadata = metadata.map(rect)
        let narrowCanvas = rect(viewer.canvas)
        viewer.showLibraryPhotoSearch(nil)
        root.layoutSubtreeIfNeeded()
        let clip = bar.superview?.superview
        let opening = clip?.layer?.animation(forKey: "floatingSearch")
        check(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? opening == nil : opening?.duration == EpiczPhotoSearchBar.transitionDuration,
              "floating search enters with a 0.30-second motion unless Reduce Motion is enabled")
        viewer.searchController.close()
        root.layoutSubtreeIfNeeded()
        let closing = clip?.superview?.subviews.contains { $0 !== clip && $0.layer?.animation(forKey: "floatingSearch") != nil } == true
        check(closing != NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && narrowMetadata == metadata.map(rect)
              && narrowCanvas == rect(viewer.canvas), "floating search exits without moving the title or canvas and honors Reduce Motion")
        check((viewer.overlaysBelowToolbar.constant > 0) == closing, "Photos overlays clear the floating search until it has exited")
        let exitDeadline = Date(timeIntervalSinceNow: EpiczPhotoSearchBar.transitionDuration + 0.25)
        while viewer.overlaysBelowToolbar.constant != 0 && Date() < exitDeadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.008))
        }
        check(viewer.overlaysBelowToolbar.constant == 0, "Photos overlays recover their resting position after collapse")
        viewer.toggleToolbar(nil)
        viewer.showLibraryPhotoSearch(nil)
        root.layoutSubtreeIfNeeded()
        check(field.currentEditor() === window.firstResponder && !bar.isHiddenOrHasHiddenAncestor
              && trailingControls.allSatisfy(\.isHiddenOrHasHiddenAncestor),
              "the search command focuses its field with the browsing toolbar hidden")
        check(nativeControls.allSatisfy { !rect(bar).intersects(rect($0)) },
              "minimum-width search clears the window buttons when the browsing toolbar is hidden")
        viewer.searchController.close()
        viewer.toggleToolbar(nil)
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        check(trailingControls.allSatisfy { !$0.isHiddenOrHasHiddenAncestor },
              "showing the toolbar again restores the five browsing controls")
        if let screenshotDirectory, let frameView = window.contentView?.superview {
            for (width, appearance) in [(960, NSAppearance.Name.darkAqua), (640, .aqua)] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(NSSize(width: width, height: 420))
                frameView.layoutSubtreeIfNeeded()
                captureToolbar(frameView, in: screenshotDirectory, name: "photos-title-\(width)", check: check)
            }
        }
    }

    private static func captureToolbar(_ view: NSView, in directory: URL, name: String,
                                       check: (Bool, String) -> Void) {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            check(false, "could not allocate the AppKit toolbar screenshot")
            return
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        do {
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                check(false, "could not encode the AppKit toolbar screenshot")
                return
            }
            try png.write(to: directory.appendingPathComponent(name).appendingPathExtension("png"), options: .atomic)
        } catch {
            check(false, "could not write the AppKit toolbar screenshot")
        }
    }

    @MainActor
    private static func testController(_ check: (Bool, String) -> Void) async {
        let source = SearchFakeLibrary()
        source.identity = { item in
            ["3", "5"].contains(item.id) ? LibraryResourceIdentity([fingerprint(1, "matching fixture")]) : nil
        }
        // Isolate the recent-album state so controller fixtures never inherit
        // or publish the album selection of another window or suite run.
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews { if let match = find(type, in: child) { return match } }
            return nil
        }
        guard let strip = find(FilmstripView.self, in: root) else {
            check(false, "missing filmstrip")
            return
        }
        // These blank test renditions have no text. Return a successful recognition so the
        // cache, refresh and cancellation checks are independent of installed Vision models.
        viewer.recognizeSearchImage = { _, _ in .init(text: "") }
        func finishRenditions() {
            for request in source.requests where !source.settled.contains(request.token) {
                source.settled.insert(request.token)
                if let pixel = Self.dummyPixel { request.finish(.image(pixel, final: true)) }
            }
        }
        await eventually { source.loads.last != nil }
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 8))
        check(strip.collectionView.numberOfItems(inSection: 0) == 8, "search fixture loads the scope")
        check(source.requests.allSatisfy { $0.size.width != 1024 && !$0.network },
              "opening the library triggers no search-sized or network scans")
        viewer.select(1)
        viewer.select(7, modifiers: .command)
        finishRenditions()
        root.layoutSubtreeIfNeeded()
        check(!viewer.canvas.bounds.isEmpty, "the original photo has a laid-out viewport before setting zoom")
        viewer.zoomActual(nil)
        let canvasStateBefore = viewer.canvas.viewState
        let canvasFrameBefore = viewer.canvas.frame
        let displayedBefore = viewer.displayedAsset?.id
        let selectedBefore = viewer.orderedSelectionIDs
        check(displayedBefore == "7" && selectedBefore == ["1", "7"], "the original album starts with a multiselection")

        let searchAction = #selector(SystemPhotoLibraryViewController.showLibraryPhotoSearch(_:))
        let searchMenu = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
        if let command = searchMenu?.first(where: { $0.action == searchAction }) {
            do {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    check(NSApp.target(forAction: searchAction, to: command.target, from: command) as? NSViewController === viewer,
                          "library search routes to the active gallery window")
                    check(NSApp.sendAction(searchAction, to: command.target, from: command), "the search menu invokes library search")
                }
            } catch { check(false, "could not activate the search fixture") }
        } else { check(false, "library search has a dedicated menu command") }
        check(viewer.searchIsMounted, "the viewer mounts the library search bar")
        root.layoutSubtreeIfNeeded()
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { source.requests.contains { $0.size.width == 1024 } }
        let pendingReads = source.requests.filter { $0.size.width == 1024 }
        window.makeFirstResponder(viewer.canvas)
        canvasEscape(viewer)
        check(viewer.searchIsMounted && viewer.searchController.status == .stopped(matches: 0)
              && viewer.debugVisibleIDs.count == 8 && viewer.orderedSelectionIDs == selectedBefore,
              "Escape stops an in-flight search before its first match without replacing the album")
        await eventually { pendingReads.allSatisfy { source.cancelled.contains($0.token) } }
        check(!pendingReads.isEmpty && pendingReads.allSatisfy { source.cancelled.contains($0.token) },
              "Escape cancels pending local analysis requests")
        finishRenditions()
        check(viewer.searchController.status == .stopped(matches: 0), "a stopped search ignores late renditions")
        canvasEscape(viewer)
        check(viewer.searchIsMounted && viewer.searchController.status == .idle,
              "the next canvas Escape clears stopped search and leaves the bar mounted")

        // Two assets share one filename; both must surface as distinct IDs.
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline {
            finishRenditions()
            if strip.collectionView.numberOfItems(inSection: 0) == 2 { break }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check(strip.collectionView.numberOfItems(inSection: 0) == 2,
              "matching assets replace the filmstrip content (status=\(viewer.searchController.status))")
        check(source.requests.filter { $0.size.width == 1024 }.allSatisfy { !$0.network },
              "the search reads local renditions only and never downloads")
        let searchRequests = source.requests.filter { $0.size.width == 1024 }
        check(!searchRequests.isEmpty && searchRequests.allSatisfy { Int($0.asset) != nil && !$0.network },
              "the search inspected only the current scope with local renditions")

        strip.collectionView.onClick?(1, [])
        check(viewer.displayedAsset?.id == "5" && viewer.orderedSelectionIDs == ["5"],
              "filtered row 2 selects asset 5 instead of album row 2")
        await eventually {
            finishRenditions()
            return viewer.searchController.status == .finished(matches: 2)
        }
        let readsBeforeActivation = source.requests.filter { $0.size.width == 1024 }.count
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 8))
        check(viewer.debugVisibleIDs == ["3", "5"] && viewer.displayedAsset?.id == "5"
              && viewer.searchController.status == .finished(matches: 2), "activation keeps the search results and current photo")
        viewer.searchController.submit(query: "IMG_0003.JPG", mode: .text)
        await eventually {
            finishRenditions()
            return viewer.searchController.status == .finished(matches: 2)
        }
        check(viewer.searchController.status == .finished(matches: 2)
              && source.requests.filter { $0.size.width == 1024 }.count == readsBeforeActivation,
              "a new query after activation reuses asset analyses")
        strip.collectionView.onClick?(1, [])

        // A preview can be local while Photos requires a download for the full rendition.
        let hit = source.requests.last { $0.asset == "5" && $0.size == PHImageManagerMaximumSize }
        if let hit {
            source.settled.insert(hit.token)
            hit.finish(.cloud)
        }
        check(hit != nil && !source.requests.contains(where: \.network), "selecting a filtered result never starts a download")

        // A review started on a search filter inspects only the filtered scope.
        viewer.showPhotoReview(nil)
        let reviewDeadline = Date().addingTimeInterval(40)
        while Date() < reviewDeadline, viewer.reviewView?.debugIsScanning == true {
            finishRenditions()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let reviewRequests = source.requests.filter { $0.size.width == CleanupScanner.analysisMaxPixel }
        check(viewer.reviewView != nil && Set(reviewRequests.map(\.asset)) == ["3", "5"]
              && reviewRequests.allSatisfy { !$0.network },
              "the review scans the current search results with local renditions only")
        check(viewer.reviewView?.debugScopeText.contains(L10n.t("photoLibrary.review.searchScope", "搜索结果")) == true,
              "the review names the filtered scope")
        check(viewer.reviewView?.debugProgressText.contains("2") == true, "the review reports its indexed count")
        if let review = viewer.reviewView {
            let members = review.debugResults
            check(members.numberOfItems == 3, "both members of an exact group with the same filename are listed")
            members.selectItem(at: 1)
            _ = members.sendAction(members.action, to: members.target)
            check(viewer.displayedAsset?.id == "3", "the first exact group member selects its own asset")
            members.selectItem(at: 2)
            _ = members.sendAction(members.action, to: members.target)
            check(viewer.displayedAsset?.id == "5", "the second exact group member selects its own asset")
        }


        viewer.searchController.reset()
        check(viewer.reviewView == nil, "clearing the search closes the stale review")
        check(strip.collectionView.numberOfItems(inSection: 0) == 8, "clearing the search restores the full scope")
        check(viewer.displayedAsset?.id == displayedBefore, "clearing the search restores the displayed photo")
        finishRenditions()
        check(viewer.orderedSelectionIDs == selectedBefore, "clearing search restores the original picked IDs")
        let canvasStateAfter = viewer.canvas.viewState
        check(canvasStateAfter.fit == canvasStateBefore.fit && abs(canvasStateAfter.zoom - canvasStateBefore.zoom) < 1e-9
              && abs(canvasStateAfter.center.x - canvasStateBefore.center.x) < 1e-9
              && abs(canvasStateAfter.center.y - canvasStateBefore.center.y) < 1e-9,
              "clearing the search preserves the canvas zoom and center (\(canvasStateBefore) in \(canvasFrameBefore), restored \(canvasStateAfter) in \(viewer.canvas.frame))")

        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { viewer.searchController.status == .finished(matches: 2) }
        let searchBar = find(EpiczPhotoSearchBar.self, in: root)
        let mountedParent = searchBar?.superview
        for width in [640, 1500] {
            window.setContentSize(NSSize(width: width, height: 600))
            root.layoutSubtreeIfNeeded()
            check(searchBar != nil && searchBar?.superview === mountedParent && viewer.searchController.status == .finished(matches: 2)
                  && viewer.debugVisibleIDs == ["3", "5"], "resizing to \(width) preserves the mounted Photos search and its results")
        }
        viewer.select(1)
        viewer.showLibraryPhotoSearch(nil)
        if let bar = searchBar, let field = find(NSSearchField.self, in: bar),
           let editor = field.currentEditor() as? NSTextView {
            let escape = #selector(NSResponder.cancelOperation(_:))
            editor.setMarkedText("未", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            check(editor.hasMarkedText() && bar.control(field, textView: editor, doCommandBy: escape)
                  && window.firstResponder === editor && viewer.debugVisibleIDs == ["3", "5"],
                  "Escape belongs to the input method while the search field has marked text")
            editor.unmarkText()
            let handled = bar.control(field, textView: editor, doCommandBy: escape)
            check(handled && window.firstResponder === editor && editor.string.isEmpty
                  && viewer.searchIsMounted && viewer.searchController.status == .idle
                  && viewer.displayedAsset?.id == displayedBefore && viewer.orderedSelectionIDs == selectedBefore,
                  "Escape clears finished results and restores the original photo and selection with the field focused")
            check(bar.control(field, textView: editor, doCommandBy: escape)
                  && window.firstResponder === viewer.canvas && !viewer.searchIsMounted,
                  "Escape closes idle search and returns focus to the canvas")
        } else { check(false, "could not focus the search field") }

        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { viewer.searchController.status == .finished(matches: 2) }
        viewer.select(1)

        func actionButton(_ id: String, in view: NSView) -> NSButton? {
            if view.identifier?.rawValue == id { return view as? NSButton }
            return view.subviews.lazy.compactMap { actionButton(id, in: $0) }.first
        }
        let exit = actionButton("photoSearch.exit", in: root)
        let originalAppearance = window.appearance
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 640, height: 420))
            root.layoutSubtreeIfNeeded()
            if let bar = find(EpiczPhotoSearchBar.self, in: root), let exit {
                check(bar.bounds.contains(exit.convert(exit.bounds, to: bar)) && !exit.isHiddenOrHasHiddenAncestor,
                      "the exit control stays within the search row at minimum width in \(appearance.rawValue)")
            } else { check(false, "the narrow gallery has no exit control") }
        }
        window.appearance = originalAppearance
        exit?.performClick(nil)
        check(exit != nil && !viewer.searchIsMounted && window.firstResponder === viewer.canvas
              && viewer.debugVisibleIDs.count == 8 && viewer.displayedAsset?.id == displayedBefore
              && viewer.orderedSelectionIDs == selectedBefore,
              "Exit Search restores the original photo and selection and returns focus to the canvas")
        viewer.showLibraryPhotoSearch(nil)
        check(find(NSSearchField.self, in: root)?.stringValue.isEmpty == true, "a new search starts with an empty field")
        if let bar = find(EpiczPhotoSearchBar.self, in: root), let field = find(NSSearchField.self, in: bar),
           let editor = field.currentEditor() as? NSTextView,
           let mode = find(NSSegmentedControl.self, in: bar) {
            mode.selectedSegment = 2
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            editor.string = "IMG_0003"
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            _ = bar.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
            source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 8))
            await eventually { viewer.searchController.status == .finished(matches: 2) }
            check(viewer.debugVisibleIDs == ["3", "5"] && editor.string == "IMG_0003" && mode.selectedSegment == 2,
                  "a query submitted during refresh runs after validating the scope")
            editor.string = ""
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            check(viewer.searchController.status == .idle && viewer.debugVisibleIDs.count == 8,
                  "deleting the last character clears the search filter")
        } else { check(false, "could not exercise a query submitted while validating the scope") }

        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        canvasEscape(viewer)
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 8))
        check(viewer.searchIsMounted && viewer.searchController.status == .idle && viewer.debugVisibleIDs.count == 8,
              "Escape clears a deferred submission before scope validation finishes")
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { viewer.searchController.status == .finished(matches: 2) }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 5))
        await eventually { viewer.searchController.status == .finished(matches: 1) }
        check(viewer.debugVisibleIDs == ["3"] && viewer.displayedAsset?.id == "3",
              "revalidation removes a match that is no longer accessible")

        let analysisStart = source.requests.count
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 6, editedID: "0"))
        await eventually { viewer.debugVisibleIDs == ["3", "5"] }
        let reanalysis = source.requests.dropFirst(analysisStart).filter { $0.size.width == 1024 }
        check(reanalysis.map(\.asset) == ["0"], "a refreshed batch analyzes only the changed version")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        viewer.searchController.submit(query: "different query", mode: .content)
        canvasEscape(viewer)
        check(viewer.searchController.status == .stopped(matches: 2) && viewer.debugVisibleIDs == ["3", "5"],
              "Escape during an in-flight scope refresh stops search and keeps the matches already found")
        check(find(NSSearchField.self, in: root)?.stringValue == "IMG_0003"
              && find(NSSegmentedControl.self, in: root)?.selectedSegment == 2,
              "stopping restores the query and mode that produced the partial results")
        finishRenditions()
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 5, editedID: "0"))
        check(viewer.searchController.status == .stopped(matches: 1) && viewer.debugVisibleIDs == ["3"],
              "refreshing a stopped search removes inaccessible matches without starting another scan")

        viewer.searchController.reset()
        viewer.select(1)
        viewer.select(4, modifiers: .command)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually {
            finishRenditions()
            return viewer.searchController.status == .finished(matches: 1)
        }
        check(viewer.debugVisibleIDs == ["3"], "the refresh fixture starts from the search result")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        actionButton("photoSearch.exit", in: root)?.performClick(nil)
        source.loads.last?.finish([LibraryAlbum(id: "a", title: "Trip")], SearchFakeAssets(count: 4, editedID: "0"))
        check(!viewer.searchIsMounted && viewer.debugVisibleIDs == ["0", "1", "2", "3"]
              && viewer.displayedAsset?.id == "1" && viewer.orderedSelectionIDs == ["1"],
              "exiting during refresh restores the surviving original selection instead of the still-accessible result")
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually {
            finishRenditions()
            return viewer.searchController.status == .finished(matches: 1)
        }
        check(viewer.debugVisibleIDs == ["3"], "permission loss fixture starts with a projected result")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        actionButton("photoSearch.exit", in: root)?.performClick(nil)
        source.permission = .denied
        source.loads.last?.finish([], SearchFakeAssets(count: 4))
        check(!viewer.searchIsMounted && viewer.debugVisibleIDs.isEmpty && viewer.orderedSelectionIDs.isEmpty,
              "permission loss before a deferred restore clears the scope and selection")
    }

    private static func testPickFilteredSearch(_ check: (Bool, String) -> Void) async {
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let source = SearchFakeLibrary()
        source.analysisResult = .cloud // Match local filenames without invoking Vision.
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: SystemPhotoLibraryToolsSelfTest.Details(), preferences: preferences)
        viewer.picksStore = LibraryPicksStore(libraryIdentifier: suite, defaults: preferences)
        viewer.picksStore.setPicked(true, ids: ["1", "3", "7"])
        viewer.picksStore.setLocalRating(4, ids: ["1", "5", "7"])
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        _ = viewer.view
        await eventually { !source.loads.isEmpty }
        source.loads.last?.finish([], SearchFakeAssets(count: 8))
        let filter = NSMenuItem()
        filter.tag = LibraryPickFilterTag.rating(4)
        viewer.setPickFilter(filter)
        filter.tag = LibraryPickFilterTag.picked
        viewer.setPickFilter(filter)
        viewer.select(0)
        viewer.select(2, modifiers: .command)
        source.requests.last { $0.asset == "7" && $0.size == PHImageManagerMaximumSize }?.finish(.image(dummyPixel!, final: true))
        viewer.canvas.zoomIn()
        let selection = viewer.orderedSelectionIDs
        let viewport = viewer.canvas.viewState
        check(viewer.debugVisibleIDs == ["1", "3", "7"] && selection == ["1", "7"] && !viewport.fit,
              "the pick filter fixture starts with a zoomed canvas and a multiselection")

        let analysisStart = source.requests.count
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { viewer.debugVisibleIDs == ["3"] }
        let analyzed = source.requests.dropFirst(analysisStart).filter { $0.size.width == 1024 }
        check(viewer.debugVisibleIDs == ["3"] && Set(analyzed.map(\.asset)) == ["1", "3", "7"],
              "search indexes the active pick filter even when the previous filter had the same count")
        viewer.searchController.reset()
        source.requests.last { $0.asset == "7" && $0.size == PHImageManagerMaximumSize }?.finish(.image(dummyPixel!, final: true))
        check(viewer.debugVisibleIDs == ["1", "3", "7"] && viewer.orderedSelectionIDs == selection && viewer.displayedAsset?.id == "7",
              "clearing search restores the pick filter and its original multiselection")
        check(viewer.canvas.viewState == viewport, "clearing the pick-filtered search restores canvas zoom")
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                window.makeFirstResponder(viewer.canvas)
                viewer.toggleCompare(nil)
                check(viewer.comparison != nil, "the filtered multiselection starts a comparison")
            }
        } catch { check(false, "could not activate the filtered comparison fixture") }
        viewer.searchController.submit(query: "IMG_0003", mode: .text)
        await eventually { viewer.debugVisibleIDs == ["3"] }
        check(viewer.comparison == nil, "search drops a comparison whose participants are outside the results")

    }

    @MainActor
    private static func eventually(_ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func testDockedSearchViewport(_ check: (Bool, String) -> Void) async {
        let defaults = UserDefaults.standard
        let savedSettings = ["infoPanelDocked", "toolbarMode", "toolbarHidden"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedSettings { defaults.set(value, forKey: key) } }
        ViewerViewController.infoPanelDocked = true
        ViewerViewController.toolbarMode = .edges
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let source = SearchFakeLibrary()
        source.analysisResult = .cloud
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: SystemPhotoLibraryToolsSelfTest.Details(), preferences: preferences)
        let size = NSSize(width: 660, height: 600)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        let canvas = viewer.canvas
        let pixelSize = CGSize(width: 1600, height: 900)
        let pixels = CGContext(data: nil, width: Int(pixelSize.width), height: Int(pixelSize.height), bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        func originalRequest() -> SearchFakeLibrary.Request? {
            source.requests.last { $0.asset == "0" && $0.size == PHImageManagerMaximumSize }
        }
        func findInfo(in view: NSView) -> InfoPanelView? {
            (view as? InfoPanelView) ?? view.subviews.lazy.compactMap { findInfo(in: $0) }.first
        }
        await eventually { !source.loads.isEmpty }
        source.loads.last?.finish([], FakeAssets(count: 4, size: pixelSize))
        guard let firstRequest = originalRequest(), let pixels else { check(false, "missing viewport fixture"); return }
        firstRequest.finish(.image(pixels, final: true))
        viewer.toggleInfoPanel(nil)
        guard let panel = findInfo(in: root) else { check(false, "missing viewport Info panel"); return }

        let cases = [
            (name: "without a close animation", visible: false, deliverAfterDocking: true, resize: false),
            (name: "after the close animation and a resize", visible: true, deliverAfterDocking: true, resize: true),
            (name: "before the close animation finishes", visible: true, deliverAfterDocking: false, resize: false),
        ]
        for scenario in cases {
            if scenario.visible { window.orderBack(nil) } else { window.orderOut(nil) }
            window.setContentSize(size)
            root.layoutSubtreeIfNeeded()
            check(panel.docked && !panel.isHidden && canvas.bounds.width < size.width, "Info starts docked \(scenario.name)")
            canvas.fit()
            canvas.actualSize()
            canvas.debugPan(dx: 125, dy: -90)
            let scale = canvas.displayedScale
            let center = canvas.viewState.center
            check(!canvas.isFit && abs(center.x - 0.5) > 0.05 && abs(center.y - 0.5) > 0.05,
                  "the viewport fixture starts at an off-center zoom \(scenario.name)")
            func checkViewport(_ step: String) {
                let current = canvas.viewState.center
                check(canvas.currentImage === pixels && !canvas.isFit && abs(canvas.displayedScale - scale) < 1e-9
                      && abs(current.x - center.x) < 1e-9 && abs(current.y - center.y) < 1e-9,
                      "\(step) preserves pixel scale and center \(scenario.name) (\(scale) → \(canvas.displayedScale), \(center) → \(current))")
            }

            viewer.showLibraryPhotoSearch(nil)
            root.layoutSubtreeIfNeeded()
            check(!panel.docked && viewer.tools.corner.isFloatingSearchVisible && canvas.bounds.width == size.width,
                  "floating search undocks Info \(scenario.name)")
            viewer.searchController.submit(query: "IMG_0003", mode: .text)
            await eventually { viewer.displayedAsset?.id == "3" }
            check(viewer.displayedAsset?.id == "3" && canvas.currentImage == nil, "search replaces the original photo \(scenario.name)")
            if scenario.resize {
                window.setContentSize(NSSize(width: 720, height: 650))
                root.layoutSubtreeIfNeeded()
                check(!panel.docked && canvas.bounds.width == 720, "resizing leaves the open search and Info floating")
            }
            let previous = originalRequest()?.token
            viewer.searchController.close()
            if scenario.deliverAfterDocking {
                await eventually { root.layoutSubtreeIfNeeded(); return panel.docked }
                check(panel.docked, "Info re-docks before the first restored frame \(scenario.name)")
            } else {
                let animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                check(panel.docked != animates, "Info waits for floating search to finish closing when motion is enabled")
            }
            guard let restored = originalRequest(), restored.token != previous, viewer.displayedAsset?.id == "0" else {
                check(false, "search exit requests the original photo \(scenario.name)"); return
            }
            restored.finish(.image(pixels, final: false))
            checkViewport("the first restored frame")
            await eventually { root.layoutSubtreeIfNeeded(); return panel.docked }
            check(panel.docked, "Info is docked when search has closed \(scenario.name)")
            restored.finish(.image(pixels, final: true))
            checkViewport("the final restored frame")
        }
    }

    static let dummyPixel: CGImage? = CGContext(
        data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )?.makeImage()

    private static func testReviewCommand(_ check: (Bool, String) -> Void) async {
        let source = SearchFakeLibrary()
        // Isolate the recent-album state so controller fixtures never inherit
        // or publish the album selection of another window or suite run.
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = viewer
        defer { viewer.stop(); window.close() }
        let root = viewer.view
        func find(_ id: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == id { return view }
            return view.subviews.lazy.compactMap { find(id, in: $0) }.first
        }
        func settleReviewRenditions() {
            for request in source.requests
            where !source.settled.contains(request.token) && request.size.width == CleanupScanner.analysisMaxPixel {
                source.settled.insert(request.token)
                if let pixel = dummyPixel { request.finish(.image(pixel, final: true)) }
            }
        }
        await eventually { source.loads.last != nil }
        source.loads.last?.finish([LibraryAlbum(id: "review-fixture", title: "Review Fixture")], FakeAssets(count: 10_000))
        let albumMenu = viewer.albums
        albumMenu.selectItem(at: 1)
        _ = albumMenu.sendAction(albumMenu.action, to: albumMenu.target)
        source.loads.last?.finish([LibraryAlbum(id: "review-fixture", title: "Review Fixture")], FakeAssets(count: 3, offset: 13))
        let action = NSSelectorFromString("showPhotoReview:")
        let command = NSApp.mainMenu?.items.compactMap(\.submenu)
            .flatMap(\.items).first { $0.action == action }
        guard let command else {
            check(false, "Tools menu exposes Review Photo Quality")
            return
        }
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                guard let menu = NSApp.mainMenu, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "K", charactersIgnoringModifiers: "K", isARepeat: false, keyCode: 40)
                else { check(false, "missing cleanup shortcut fixture"); return }
                check(menu.performKeyEquivalent(with: event) && viewer.reviewView?.debugIsScanning == true,
                      "Command-Shift-K starts cleanup in the active Photos album")
                check(menu.performKeyEquivalent(with: event) && viewer.reviewView == nil,
                      "Command-Shift-K closes Photos cleanup")
            }
        } catch { check(false, "could not activate the cleanup shortcut fixture") }
        let before = source.requests.count
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                check(NSApp.target(forAction: action, to: command.target, from: command) as? NSViewController === viewer,
                      "review command targets the active library")
                check(NSApp.sendAction(action, to: command.target, from: command), "Tools menu invokes review")
            }
        } catch {
            check(false, "could not activate the review fixture")
            return
        }
        check(viewer.reviewView?.debugIsScanning == true, "review starts scanning the current album")
        check(viewer.reviewView?.debugScopeText.contains("Review Fixture") == true
              && viewer.reviewView?.debugScopeText.contains("3") == true, "review names the album scope and its size")
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline, viewer.reviewView?.debugIsScanning == true {
            settleReviewRenditions()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard let categories = find("photoLibrary.review.category", in: root) as? NSPopUpButton,
              let results = find("photoLibrary.review.results", in: root) as? NSPopUpButton else {
            check(false, "review exposes category and result pickers")
            return
        }
        check(categories.numberOfItems == 4, "all four review categories are available")
        if let review = viewer.reviewView {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                root.layoutSubtreeIfNeeded()
                let frame = review.convert(review.bounds, to: root)
                check(!frame.isEmpty && root.bounds.contains(frame), "the review fits a 640-point window in \(appearance.rawValue)")
            }
        }

        // Identical fixture pixels make every pair similar, so Similar opens first.
        check(categories.selectedItem?.tag == CleanupCategory.similar.rawValue,
              "the review opens on the first category that has candidates")
        categories.selectItem(withTag: CleanupCategory.blurry.rawValue)
        _ = categories.sendAction(categories.action, to: categories.target)
        check(results.itemTitles.dropFirst() == ["IMG_0013.JPG", "IMG_0014.JPG", "IMG_0015.JPG"],
              "the blur category lists candidates by filename in scope order (titles=\(results.itemTitles))")
        results.selectItem(at: 2)
        _ = results.sendAction(results.action, to: results.target)
        check(viewer.displayedAsset?.id == "14" && viewer.orderedSelectionIDs == ["14"],
              "selecting the second blur candidate displays that asset in the gallery")
        categories.selectItem(withTag: CleanupCategory.duplicate.rawValue)
        _ = categories.sendAction(categories.action, to: categories.target)
        check(results.numberOfItems == 0, "assets without a verified resource-group twin are not listed as duplicates")
        let scanRequests = source.requests.dropFirst(before).filter { $0.size.width == CleanupScanner.analysisMaxPixel }
        check(scanRequests.count == 3 && Set(scanRequests.map(\.asset)) == ["13", "14", "15"]
              && source.requests.dropFirst(before).allSatisfy { !$0.network },
              "review reads only the current album and only requests local pixels")

        let candidate = source.requests.last { $0.asset == "14" && $0.size == PHImageManagerMaximumSize }
        candidate?.finish(.failure)
        canvasEscape(viewer)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([LibraryAlbum(id: "review-fixture", title: "Review Fixture")], FakeAssets(count: 3, offset: 13))
        func retryButton(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, !button.isHiddenOrHasHiddenAncestor,
               button.title == L10n.t("photoLibrary.retry", "重试") { return button }
            return view.subviews.lazy.compactMap(retryButton).first
        }
        let retry = retryButton(root)
        let beforeRetry = source.requests.last { $0.asset == "14" && $0.size == PHImageManagerMaximumSize }
        if let retry { _ = retry.sendAction(retry.action, to: retry.target) }
        let retried = source.requests.last { $0.asset == "14" && $0.size == PHImageManagerMaximumSize }
        retried?.finish(.cloud)
        check(retry != nil && retried?.token != beforeRetry?.token && !source.requests.contains(where: \.network),
              "a failed review result stays local after closing the panel and refreshing")

        // Cancelling stops the scan and no late result can populate the pickers.
        let reviewCommand = command
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                check(NSApp.sendAction(action, to: reviewCommand.target, from: reviewCommand), "Tools menu restarts review")
            }
        } catch { check(false, "could not reactivate the review fixture") }
        guard let review = viewer.reviewView, let cancel = find("photoLibrary.review.cancel", in: root) as? NSButton else {
            check(false, "review shows a cancel control during the scan")
            return
        }
        check(!cancel.isHidden && review.debugIsScanning, "review shows a cancel control during the scan")
        await eventually { source.requests.contains { $0.size.width == CleanupScanner.analysisMaxPixel && !source.settled.contains($0.token) } }
        let lateRequests = source.requests.filter { !source.settled.contains($0.token) }
        _ = cancel.sendAction(cancel.action, to: cancel.target)
        check(viewer.reviewView === review && !review.debugIsScanning && review.debugCategory.isHidden,
              "cancelling keeps the review bar without results (hidden=\(review.debugCategory.isHidden), progress=\(review.debugProgressText))")
        let pending = lateRequests.filter { $0.size.width == CleanupScanner.analysisMaxPixel }
        await eventually { pending.allSatisfy { source.cancelled.contains($0.token) } }
        check(!pending.isEmpty && pending.allSatisfy { source.cancelled.contains($0.token) },
              "cancel reaches the outstanding local rendition request")
        check(review.debugProgressText == L10n.t("photoLibrary.review.cancelled", "复查已取消"),
              "the cancelled review says so")
        for request in lateRequests where request.size.width == CleanupScanner.analysisMaxPixel {
            source.settled.insert(request.token)
            if let pixel = dummyPixel { request.finish(.image(pixel, final: true)) }
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(viewer.reviewView === review && review.debugCategory.isHidden && review.debugResults.numberOfItems == 0,
              "late renditions cannot populate a cancelled review")
        canvasEscape(viewer)
        check(viewer.reviewView == nil, "Escape closes the review bar")

        // A scope larger than the review window says so instead of hiding the rest.
        let large = SystemPhotoLibraryReviewView(scopeTitle: "All Photos", total: 5000)
        large.finish(LibraryCleanupScan.Results(), limitedTo: LibraryCleanupScan.windowLimit)
        let limitText = L10n.f("photoLibrary.review.limit", "仅检查了前 %d 张", LibraryCleanupScan.windowLimit)
        check(large.debugNoteText == CleanupCategory.duplicate.emptyText + " · " + limitText,
              "a scope beyond the review window reports how many photos were checked (note=\(large.debugNoteText))")
        let small = SystemPhotoLibraryReviewView(scopeTitle: "Trip", total: 12)
        small.finish(LibraryCleanupScan.Results(), limitedTo: LibraryCleanupScan.windowLimit)
        check(small.debugNoteText == CleanupCategory.duplicate.emptyText,
              "a scope inside the window shows the category's empty text instead")
    }

    private static func testSearchBatches(_ check: (Bool, String) -> Void) async {
        let source = SearchFakeLibrary()
        source.analysisResult = .failure
        // Isolate the recent-album state: the batch search targets the whole
        // library scope with no album selected.
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        defer { viewer.stop() }
        let root = viewer.view
        let assets = FakeAssets(count: 2_001, offset: 10_000)
        source.loads.last?.finish([], assets)
        viewer.showLibraryPhotoSearch(nil)
        func find<T: NSView>(_ type: T.Type, _ view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { find(type, $0) }.first
        }
        guard let bar = find(EpiczPhotoSearchBar.self, root), let field = find(NSSearchField.self, bar) else {
            check(false, "missing library search field"); return
        }
        func edit(_ query: String) {
            bar.restoreQuery(query, mode: .text)
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        edit("IMG_0012000")
        viewer.searchController.submit(query: "IMG_0012000", mode: .text)
        await eventually {
            if case .finished = viewer.searchController.status { return true }
            return false
        }
        func nextButton(_ view: NSView) -> NSButton? {
            if view.identifier?.rawValue == "photoSearch.nextBatch" { return view as? NSButton }
            return view.subviews.lazy.compactMap(nextButton).first
        }
        let next = nextButton(root)
        check(next?.isHiddenOrHasHiddenAncestor == false && viewer.displayedAsset == nil,
              "a completed first batch with no matches offers to search the rest of the album")
        guard let next else { return }
        edit("different query")
        check(next.isHiddenOrHasHiddenAncestor, "editing the query withdraws the previous batch action")
        edit("  IMG_0012000  ")
        check(!next.isHiddenOrHasHiddenAncestor, "restoring the original query makes the next batch available again")
        _ = next.sendAction(next.action, to: next.target)
        await eventually { viewer.displayedAsset?.id == "12000" }
        check(viewer.displayedAsset?.id == "12000" && viewer.orderedSelectionIDs == ["12000"],
              "the next search batch finds a match outside the first 2,000 photos")
        check(next.isHidden && source.requests.filter { $0.size.width == 1024 }.count == 2001,
              "the final batch finishes without revisiting the first batch")
    }

    private static func canvasEscape(_ viewer: SystemPhotoLibraryViewController) {
        func find(_ view: NSView) -> ZoomableImageView? {
            (view as? ZoomableImageView) ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        find(viewer.view)?.onEscape?()
    }

    // MARK: - Engine

    private static func item(_ id: String, modification: Date? = nil,
                             size: CGSize = CGSize(width: 100, height: 100)) -> LibraryImageItem {
        LibraryImageItem(id: id, pixelSize: size, modificationDate: modification)
    }

    private static func testEngine(_ check: (Bool, String) -> Void) async {
        let items = (1...6).map { item("\($0)") }
        let analyzer: LibrarySearchAnalyzer = { analyzed, _ in
            analyzed.id == "3" ? nil : LibrarySearchAnalysis(text: "member card \(analyzed.id)")
        }
        let results = await searchWith(analyzer: analyzer, items: items, query: "member card 5")
        check(results.matches == ["5"], "text query matches the recognized text of one asset")
        check(results.skipped == 1, "unavailable renditions are reported as skipped, never matched")

        let mixed: LibrarySearchAnalyzer = { _, mode in
            mode == .text ? .init(text: "圖書館\nInvoice") : .init(categories: ["airplane"])
        }
        let mixedEngine = LibrarySearchEngine(analyzer: mixed)
        let indexed = [item("mode-switch")]
        let text = await searchWith(engine: mixedEngine, analyzer: mixed, items: indexed, query: "图书馆 invoice")
        let content = await searchWith(engine: mixedEngine, analyzer: mixed, items: indexed, query: "airplane", mode: .content)
        check(text.matches == ["mode-switch"], "library OCR shares folder normalization")
        check(content.matches == ["mode-switch"], "text indexing does not suppress classification")

        let duplicates = [item("a"), item("b")]
        let bothNames: LibrarySearchAnalyzer = { analyzed, _ in
            LibrarySearchAnalysis(text: nil, filename: "IMG_0001.JPG")
        }
        let named = await searchWith(analyzer: bothNames, items: duplicates, query: "img_0001")
        check(named.matches == ["a", "b"], "duplicate filenames match each asset identity separately")
        let partial = await searchWith(analyzer: bothNames, items: duplicates, query: "IMG_0002")
        check(partial.matches.isEmpty, "unrelated filenames never match")
    }

    @MainActor
    private static func searchWith(
        engine: LibrarySearchEngine? = nil, analyzer: @escaping LibrarySearchAnalyzer,
        items: [LibraryImageItem], query: String, mode: EpiczPhotoSearch.Mode = .text
    ) async -> (matches: [String], skipped: Int) {
        let engine = engine ?? LibrarySearchEngine(maxConcurrentImages: 2, analyzer: analyzer)
        return await withCheckedContinuation { continuation in
            var matches: Set<String> = []
            var skipped = 0
            engine.search(query: query, mode: mode, items: items) { _, event in
                switch event {
                case let .progress(analyzed, isMatch, _, _, skippedCount):
                    if isMatch { matches.insert(analyzed.id) }
                    skipped = skippedCount
                case .finished:
                    let ordered = items.filter { matches.contains($0.id) }.map(\.id)
                    continuation.resume(returning: (ordered, skipped))
                }
            }
        }
    }

    private static func testCache(_ check: (Bool, String) -> Void) async {
        let counter = AnalyzerCount()
        let items = (1...4).map { item("\($0)") }
        let analyzer: LibrarySearchAnalyzer = { analyzed, _ in
            await counter.record()
            return LibrarySearchAnalysis(text: "card \(analyzed.id)")
        }
        let engine = LibrarySearchEngine(maxConcurrentImages: 2, analyzer: analyzer)
        _ = await searchWith(engine: engine, analyzer: analyzer, items: items, query: "card")
        let first = await counter.count
        _ = await searchWith(engine: engine, analyzer: analyzer, items: items, query: "card")
        let second = await counter.count
        check(second == first, "the second search reuses cached recognition")

        let edited = (1...4).map { item("\($0)", modification: Date(timeIntervalSince1970: 100)) }
        _ = await searchWith(engine: engine, analyzer: analyzer, items: edited, query: "card")
        let third = await counter.count
        check(third == second + items.count, "a changed version stamp invalidates obsolete index entries")

        // Bounded memory: a large payload evicts older entries.
        let bigCounter = AnalyzerCount()
        let longText = String(repeating: "z", count: 512 * 1024)
        let manyItems = (1...64).map { item("big-\($0)") }
        let bigAnalyzer: LibrarySearchAnalyzer = { analyzed, _ in
            await bigCounter.record()
            return LibrarySearchAnalysis(text: longText)
        }
        let bigEngine = LibrarySearchEngine(maxConcurrentImages: 2, analyzer: bigAnalyzer)
        _ = await searchWith(engine: bigEngine, analyzer: bigAnalyzer, items: manyItems, query: "z")
        let bigFirst = await bigCounter.count
        _ = await searchWith(engine: bigEngine, analyzer: bigAnalyzer, items: manyItems, query: "z")
        let bigSecond = await bigCounter.count
        check(bigSecond > bigFirst, "the byte budget evicts older entries instead of growing unbounded")
    }

    private static func testFilter(_ check: (Bool, String) -> Void) async {
        let items = (0..<6).map { item("\($0)") }
        let filter = LibrarySearchFilter([items[4], items[2], items[0]])
        check(filter.count == 3, "the filter keeps only matched assets")
        check(filter.item(at: 0).id == "4" && filter.item(at: 1).id == "2" && filter.item(at: 2).id == "0",
              "the filter preserves the supplied snapshot order")
        check(filter.index(of: "2") == 1 && filter.index(of: "1") == nil, "the filter maps positions by asset ID")
    }

    // MARK: - Cleanup review

    nonisolated private static func fingerprint(_ type: Int, _ bytes: String) -> LibraryResourceFingerprint {
        LibraryResourceFingerprint(type: type, format: "jpeg", digest: SHA256.hash(data: Data(bytes.utf8)))
    }

    nonisolated private static func reviewMetrics(_ sharpness: Float, print: Data, faces: Int = 0, closed: Int = 0) -> CleanupMetrics {
        CleanupMetrics(fileSize: 0, modified: 0, captureDate: 0, sharpness: sharpness, faceSharpness: nil,
                       faceCount: faces, closedFaces: closed > 0 ? [.zero] : [], eyeOpenness: [], eyeDarkness: [],
                       faces: nil, featurePrint: print, printRevision: 1, version: CleanupScanner.metricsVersion)
    }

    @MainActor
    private static func runReview(
        _ items: [LibraryImageItem], limit: Int = LibraryCleanupScan.windowLimit,
        sample: @escaping LibraryQualitySampler, identity: @escaping LibraryIdentityResolver,
        distance: @escaping LibraryPrintDistance = { _, _ in nil }
    ) async -> (LibraryCleanupScan.Results, [LibraryCleanupScan.Progress]) {
        let scan = LibraryCleanupScan()
        var progress: [LibraryCleanupScan.Progress] = []
        let results: LibraryCleanupScan.Results = await withCheckedContinuation { continuation in
            scan.run(items: items, limit: limit, sample: sample, identity: identity, distance: distance) { event in
                switch event {
                case let .progress(value): progress.append(value)
                case let .finished(results): continuation.resume(returning: results)
                }
            }
        }
        return (results, progress)
    }

    private static func testBursts(_ check: (Bool, String) -> Void) async {
        func frame(_ id: String, _ seconds: Double) -> LibraryImageItem {
            LibraryImageItem(id: id, pixelSize: CGSize(width: 100, height: 100), modificationDate: nil,
                             captureDate: Date(timeIntervalSince1970: seconds))
        }
        let frames = [frame("sharp", 60), frame("other", 92), frame("closed", 0), frame("soft", 30),
                      frame("late", 91), frame("tie", 92), frame("copy", 10), frame("missing", 93), frame("after", 94)]
        let (report, _) = await runReview(frames, sample: { item in
            let scene: UInt8 = ["other", "tie", "after"].contains(item.id) ? 2 : 1
            var metrics = reviewMetrics(500, print: Data([scene]), faces: 1, closed: item.id == "closed" ? 1 : 0)
            metrics.faceSharpness = item.id == "soft" ? 1 : (item.id == "closed" ? 100 : 20)
            if item.id == "missing" { metrics.featurePrint = nil }
            return LibraryQualitySample(metrics: metrics, filename: "frame.jpg")
        }, identity: { item in
            ["sharp", "copy"].contains(item.id) ? LibraryResourceIdentity([fingerprint(1, "copy")]) : nil
        }, distance: { $0 == $1 ? CleanupResult.similarDistance : 100 })
        check(report.groups[.similar]?.map { $0.map(\.id) } == [["closed", "soft", "sharp"], ["other", "tie"]],
              "bursts chain adjacent captures at both thresholds, excluding copies and splitting on time, scene or missing print")
        check(report.burstKeepers == [0: "sharp", 1: "other"],
              "open eyes outrank closed eyes, then face sharpness decides, with stable scope-order ties")
        check(report.groups[.closedEyes]?.first?.first?.id == "closed" && report.groups[.blurry]?.first?.first?.id == "soft",
              "burst members remain available in independent eye and face-blur checks")

        let view = SystemPhotoLibraryReviewView(scopeTitle: "Test", total: frames.count)
        var selected: String?
        view.onSelect = { selected = $0.id }
        view.finish(report, limitedTo: frames.count)
        view.debugCategory.selectItem(withTag: CleanupCategory.similar.rawValue)
        _ = view.debugCategory.sendAction(view.debugCategory.action, to: view.debugCategory.target)
        let menu = view.debugResults
        let titles = menu.itemArray.dropFirst().map(\.title)
        check(titles.count == 6 && titles[0].contains(CleanupCategory.closedEyes.title)
              && titles[1].contains(CleanupCategory.blurry.title) && titles[2].contains(L10n.t("cleanup.keep", "推荐保留"))
              && menu.itemArray[4].isSeparatorItem && selected == nil,
              "review labels quality and keeper choices and separates bursts without selecting an asset")
        menu.selectItem(at: 3)
        _ = menu.sendAction(menu.action, to: menu.target)
        check(selected == "sharp", "the suggested frame resolves by asset ID despite identical filenames")

        for category in CleanupCategory.allCases {
            selected = nil
            var single = LibraryCleanupScan.Results()
            single.groups[category] = [[item("only")]]
            view.finish(single, limitedTo: frames.count)
            check(menu.numberOfItems == 2 && menu.indexOfSelectedItem == 0 && menu.selectedItem?.isEnabled == false
                  && menu.lastItem?.isEnabled == true && selected == nil, "\(category) starts on a non-result prompt")
            menu.selectItem(at: 1)
            _ = menu.sendAction(menu.action, to: menu.target)
            check(selected == "only", "\(category) can open its only candidate")
            single.groups[category] = [[]]
            view.finish(single, limitedTo: frames.count)
            check(menu.isHidden && menu.numberOfItems == 0 && !view.debugNoteText.isEmpty, "\(category) clears empty results")
        }

        let (fallback, _) = await runReview([frame("first", 0), item("unknown"), frame("last", 500)],
            sample: { _ in LibraryQualitySample(metrics: reviewMetrics(100, print: Data([1]))) },
            identity: { _ in nil }, distance: { _, _ in 0 })
        check(fallback.groups[.similar]?.map { $0.map(\.id) } == [["first", "unknown"], ["unknown", "last"]]
              && fallback.burstKeepers.isEmpty, "missing capture dates retain neighbor pairs without inventing a burst")
    }

    private static func testCleanup(_ check: (Bool, String) -> Void) async {
        let button = ToolbarButton(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        button.setButtonType(.toggle)
        check(button.acceptsFirstResponder, "toolbar buttons accept keyboard focus")
        for (code, text) in [(49, " "), (36, "\r")] {
            let before = button.state
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                            isARepeat: false, keyCode: UInt16(code)) { button.keyDown(with: event) }
            check(button.state != before, "key \(code) activates the toolbar button")
        }
        let tile = CleanupItem()
        _ = tile.view
        tile.url = URL(fileURLWithPath: "/example.jpg")
        tile.categoryTitle = CleanupCategory.blurry.title
        tile.isKeeper = true
        tile.badge = "RAW"
        tile.onToggle = { [weak tile] in tile?.isChecked.toggle() }
        let label = tile.view.accessibilityLabel() ?? ""
        check(label.contains("example.jpg") && label.contains("RAW") && label.contains(CleanupCategory.blurry.title)
              && label.contains(L10n.t("cleanup.keep", "推荐保留")), "cleanup announces file, pair, category and keeper")
        check(tile.view.accessibilityPerformPress() && (tile.view.accessibilityValue() as? NSNumber)?.boolValue == true,
              "an accessibility press toggles the cleanup checkbox value")
        tile.prepareForReuse()
        check(!(tile.view.accessibilityLabel() ?? "").contains("example.jpg") && !tile.isChecked, "reuse clears cleanup state")
        await testBursts(check)
        let items = [item("dup-a"), item("dup-b"), item("dup-raw"),
                     item("sim-a", size: CGSize(width: 110, height: 100)), item("sim-b", size: CGSize(width: 120, height: 100)),
                     item("blur-1", size: CGSize(width: 130, height: 100)), item("eye-1", size: CGSize(width: 140, height: 100)),
                     item("cloud-1")]
        let photo = 1, rawAlternate = 2, pairedVideo = 3
        let baseGroup = [fingerprint(photo, "frame"), fingerprint(rawAlternate, "raw"), fingerprint(pairedVideo, "video")]
        check(LibraryResourceIdentity(baseGroup) == LibraryResourceIdentity(baseGroup.reversed()),
              "resource-group identity is order independent")
        check(LibraryResourceIdentity(baseGroup + [baseGroup[1]]) != LibraryResourceIdentity(baseGroup),
              "resource-group identity counts repeated resource types")
        check(LibraryResourceIdentity(baseGroup) != LibraryResourceIdentity(Array(baseGroup.dropLast()) + [fingerprint(pairedVideo, "other clip")]),
              "equal still pixels with differing paired-video bytes are distinct")
        check(LibraryResourceIdentity(baseGroup) != LibraryResourceIdentity([baseGroup[0], baseGroup[2], fingerprint(rawAlternate, "other RAW")]),
              "equal still pixels with differing RAW bytes are distinct")
        let chunks = [Data("one".utf8), Data("two".utf8)]
        let digest = await LibraryResourceDigest().read { receive, finish in
            chunks.forEach(receive)
            finish(nil)
            return {}
        }
        check(digest == SHA256.hash(data: Data("onetwo".utf8)), "resource digest covers all chunks in order")
        let failed = await LibraryResourceDigest().read { receive, finish in
            receive(chunks[0])
            finish(CocoaError(.fileReadUnknown))
            return {}
        }
        check(failed == nil, "a failed resource stream never returns a partial digest")
        let stream = AsyncStream<Int>.makeStream()
        let pending = Task {
            await LibraryResourceDigest().read { receive, _ in
                receive(chunks[0])
                stream.continuation.yield(1)
                return { stream.continuation.yield(2); stream.continuation.finish() }
            }
        }
        var events = stream.stream.makeAsyncIterator()
        let started = await events.next()
        pending.cancel()
        let wasCancelled = await events.next()
        let cancelledDigest = await pending.value
        check(started == 1 && wasCancelled == 2 && cancelledDigest == nil,
              "cancel closes the resource request and settles an incomplete stream")

        let identityCalls = CallRecorder()
        let sample: LibraryQualitySampler = { analyzed in
            // Group identity is independent of local rendition availability.
            switch analyzed.id {
            case "cloud-1", "dup-b": return nil
            case "blur-1": return LibraryQualitySample(metrics: reviewMetrics(1, print: Data([2])))
            case "eye-1": return LibraryQualitySample(
                metrics: reviewMetrics(1, print: Data([3]), faces: 1, closed: 1))
            default:
                let prints = ["dup-a": Data([1]), "dup-b": Data([1]), "dup-raw": Data([1]),
                              "sim-a": Data([9, 9]), "sim-b": Data([9, 1])]
                return LibraryQualitySample(metrics: reviewMetrics(100, print: prints[analyzed.id]!))
            }
        }
        let identity: LibraryIdentityResolver = { analyzed in
            await identityCalls.record(analyzed.id)
            switch analyzed.id {
            case "dup-a", "dup-b":
                return LibraryResourceIdentity([fingerprint(photo, "same-photo"), fingerprint(pairedVideo, "same-video")])
            case "dup-raw":
                // Same frame, but this asset also carries a RAW alternate: not an exact copy.
                return LibraryResourceIdentity([fingerprint(photo, "same-photo"), fingerprint(rawAlternate, "raw-alt")])
            default:
                return nil
            }
        }
        // dup-a and dup-b share a feature print; they are exact, so not "similar".
        let (results, progress) = await runReview(items, sample: sample, identity: identity, distance: { a, b in
            a == b ? 0 : (a.first == 9 && b.first == 9 ? 0.2 : 100)
        })

        check(results.groups[.duplicate]?.map { $0.map(\.id) } == [["dup-a", "dup-b"]],
              "exact duplicates require an equivalent resource group even without a local rendition")
        check(results.groups[.similar]?.map { $0.map(\.id) } == [["dup-a", "dup-raw"], ["sim-a", "sim-b"]],
              "similar photos surface as approximate neighbor candidates")
        check(results.groups[.blurry]?.map { $0.map(\.id) } == [["blur-1"], ["eye-1"]],
              "low sharpness is flagged read-only, as in the folder cleanup")
        check(results.groups[.closedEyes]?.map { $0.map(\.id) } == [["eye-1"]], "closed eyes are flagged read-only")
        let final = results.progress
        let identityIDs = await identityCalls.calls
        check(final.total == 8 && final.checked == 8 && final.indexed == 6, "progress reports the checked and indexed scope")
        check(final.verified == 3 && identityIDs == items.map(\.id),
              "complete local resource groups are verified independently of rendition availability")
        check(progress.count >= 8 && progress.last == final, "progress streams per inspected asset and ends at the totals")

        // The folder entry point still carries file stamps through the shared pixel analysis.
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("epicz-review-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("sharp.jpg")
            let width = 96, height = 96
            var pixels = (0..<(width * height * 4)).map { UInt8(($0 ^ ($0 >> 8) ^ ($0 >> 5)) & 0xff) }
            let image: CGImage? = pixels.withUnsafeMutableBytes { raw in
                CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
            }
            guard let image, let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
                check(false, "could not write the folder cleanup fixture")
                return
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { check(false, "could not finalize the folder cleanup fixture"); return }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let unit = CleanupUnit(primary: url, companions: [], fileSize: attributes[.size] as? Int ?? 0,
                                   modified: attributes[.modificationDate] as? Date)
            guard let folderMetrics = CleanupScanner.analyze(unit) else {
                check(false, "folder cleanup analysis returned no metrics")
                return
            }
            check(folderMetrics.fileSize == unit.fileSize && folderMetrics.modified == unit.modified?.timeIntervalSince1970
                  && folderMetrics.sharpness.isFinite && folderMetrics.version == CleanupScanner.metricsVersion,
                  "folder cleanup analysis keeps file stamps through the shared pixel pass")
        } catch {
            check(false, "folder cleanup fixture failed: \(error)")
        }

        let (windowed, _) = await runReview(items, limit: 4, sample: sample, identity: identity, distance: { _, _ in nil })
        check(windowed.progress.total == 4 && windowed.progress.checked == 4
              && windowed.groups[.duplicate]?.map { $0.map(\.id) } == [["dup-a", "dup-b"]]
              && windowed.groups[.similar] == [] && windowed.groups[.blurry] == nil,
              "the review window inspects an explicit prefix of the scope")

        // Cancellation and replacement: a superseded scan must not report.
        let slowCounter = RunCounter()
        let slow: LibraryQualitySampler = { analyzed in
            await slowCounter.start(analyzed.id)
            return LibraryQualitySample(metrics: reviewMetrics(50, print: Data([1])))
        }
        let scan = LibraryCleanupScan()
        var superseded = false
        var stale = false
        var firstFinished = false
        scan.run(items: items, sample: slow, identity: { _ in nil }, distance: { _, _ in nil }) { event in
            if superseded { stale = true }
            if case .finished = event { firstFinished = true }
        }
        await slowCounter.waitForStarts(2)
        superseded = true
        var secondFinished = false
        scan.run(items: items, sample: slow, identity: { _ in nil }, distance: { _, _ in nil }) { event in
            if case .finished = event { secondFinished = true }
        }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        check(!stale && !firstFinished, "a superseded scan cannot report stale results")
        check(secondFinished, "the replacement scan completes and reports")
        scan.cancel()
    }
}

private actor CallRecorder {
    private(set) var calls: [String] = []
    func record(_ id: String) { calls.append(id) }
}

private actor AnalyzerCount {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor RunCounter {
    private(set) var starts: [String] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func start(_ id: String) async {
        starts.append(id)
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    func waitForStarts(_ n: Int) async {
        if starts.count >= n { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

final class SearchFakeAssets: LibraryAssets {
    let count: Int
    private let editedID: String?
    private(set) var reads = 0
    init(count: Int, editedID: String? = nil) {
        self.count = count
        self.editedID = editedID
    }
    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        reads += 1
        let id = String(index)
        return LibraryImageItem(id: id, pixelSize: CGSize(width: 100, height: 100),
                                modificationDate: id == editedID ? Date(timeIntervalSince1970: 100) : nil)
    }
    func index(of id: String) -> Int? {
        guard let n = Int(id), (0..<count).contains(n) else { return nil }
        return n
    }
}

/// A provider with read-only original filenames. Assets 3 and 5 share
/// "IMG_0003.JPG" so the duplicate-filename identity is exercised end to end.
final class SearchFakeLibrary: SystemLibraryProviding {
    struct Request {
        let token: Int32
        let asset: String
        let size: CGSize
        let network: Bool
        let finish: (LibraryImageResult) -> Void
    }

    var permission = LibraryPermission.allowed
    var loads: [(album: String?, sort: LibrarySortOrder, finish: ([LibraryAlbum], LibraryAssets) -> Void)] = []
    var requests: [Request] = []
    var settled = Set<Int32>()
    var analysisResult: LibraryImageResult?
    var identity: (LibraryImageItem) -> LibraryResourceIdentity? = { _ in nil }
    func reviewIdentity(for item: LibraryImageItem) async -> LibraryResourceIdentity? { identity(item) }
    var stops = 0

    func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed }
    func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool {
        operation == .content && !items.isEmpty && items.allSatisfy(isCurrent)
    }
    func authorize(_ completion: @escaping (LibraryPermission) -> Void) {}
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
    }
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loads.append((albumID, sort, completion))
    }
    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        request(item: item, size: size, network: network, progress: progress) { (result: LibraryImageResult) in completion(result, nil) }
    }
    func request(item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        let token = Int32(requests.count + 1)
        requests.append(Request(token: token, asset: item.id, size: size, network: network, finish: completion))
        return token
    }
    var cancelled = Set<Int32>()
    func cancel(_ request: Int32) { cancelled.insert(request) }
    func requestLocalAnalysis(item: LibraryImageItem, size: CGSize,
                              completion: @escaping (LibraryImageResult) -> Void) -> Int32 {
        let token = request(item: item, size: size, network: false, progress: { _ in }, completion: completion)
        if let analysisResult { completion(analysisResult) }
        return token
    }

    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
        completion(item.id == "3" || item.id == "5" ? "IMG_0003.JPG" : "IMG_00\(item.id).JPG")
    }
    func observe(_ changed: @escaping (Set<String>?) -> Void) {}
    func stop() { stops += 1 }
}
#endif
