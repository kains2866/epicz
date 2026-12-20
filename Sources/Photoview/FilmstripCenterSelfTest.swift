#if DEBUG
import AppKit

@MainActor
enum FilmstripCenterSelfTest {
    static func run(in fixtures: URL) -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ ok: Bool, _ message: String) {
            checks += 1
            if !ok { failures += 1; NSLog("FILMSTRIPCENTER FAIL %@", message) }
        }
        exerciseFolderDateGroups(check: check)
        func host(_ viewer: NSViewController) -> NSWindow {
            let window = NSWindow(contentViewController: viewer)
            window.setContentSize(NSSize(width: 720, height: 480))
            window.alphaValue = 0
            window.orderBack(nil)
            viewer.view.layoutSubtreeIfNeeded()
            return window
        }
        FilmstripView.thumbSize = 64
        let thumbnail = FilmstripItem()
        _ = thumbnail.view
        thumbnail.itemIndex = 2
        thumbnail.representedURL = fixtures.appendingPathComponent("preview.mov")
        thumbnail.setDuration(65)
        thumbnail.setMarked(true)
        thumbnail.setTagColors(TagColorSet([.blue]))
        thumbnail.isSelected = true
        let label = thumbnail.view.accessibilityLabel() ?? ""
        check(thumbnail.view.isAccessibilitySelected() && label.contains("preview.mov") && label.contains("1:05") &&
              label.contains(TagColor.blue.title) && label.contains(L10n.t("ui.marked", "已标记")),
              "thumbnail exposes selection, filename, duration, mark and color")
        thumbnail.prepareForReuse()
        thumbnail.itemIndex = 4
        let reused = thumbnail.view.accessibilityLabel() ?? ""
        check(reused.contains("5") && !reused.contains("preview.mov") && !reused.contains("1:05") &&
              !reused.contains(TagColor.blue.title), "reused Photos thumbnail announces its new position without stale state")
        exerciseFolderThumbnails(in: fixtures, host: host, check: check)
        let folder = ViewerViewController()
        let folderWindow = host(folder)
        defer { folderWindow.orderOut(nil) }
        let dir = fixtures.appendingPathComponent("folder-\(UUID().uuidString)")
        ViewerViewController.makeThumbMenuPhotos(workDir: dir.path)
        exerciseFolderSizes(in: dir, host: host, check: check)
        exerciseLiveChanges(in: dir, check: check)
        folder.open(url: dir.appendingPathComponent("photos"))
        if folder.filmstripHeight.constant == 0 { folder.toggleFilmstrip(nil) }
        folder.view.layoutSubtreeIfNeeded()
        exerciseKeys(folder.filmstrip, window: folderWindow, canvas: folder.imageView,
                     position: { folder.folder.index }, check: check)
        folder.goFirst(nil)
        exercise("folder", folder.filmstrip, displayed: { folder.folder.index }, refresh: {
            folder.showImage(resetToFit: false)
        }, navigate: { folder.goFirst(nil) }, check: check)

        // Move twice within one run-loop turn to trigger the production fast-scroll threshold.
        let folderStrip = folder.filmstrip
        if let cell = folderStrip.collectionView.visibleItems().first as? FilmstripItem {
            let click = folderStrip.collectionView.onClick
            var pressed: Int?
            folderStrip.collectionView.onClick = { index, _ in pressed = index }
            check(cell.view.accessibilityPerformPress() && pressed == cell.itemIndex, "VoiceOver press selects the represented item")
            pressed = nil
            if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: folderWindow.windowNumber, context: nil, characters: " ",
                                          charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                cell.view.keyDown(with: key)
            }
            check(cell.view.acceptsFirstResponder && pressed == cell.itemIndex, "Space activates a focused thumbnail")
            folderStrip.collectionView.onClick = click
        } else { check(false, "missing accessible filmstrip item") }
        let settle = folderStrip.onScrollSettled
        var settled = 0
        folderStrip.onScrollSettled = { settled += 1; settle?() }
        folderStrip.contentView.scroll(to: NSPoint(x: 720, y: 0))
        folderStrip.contentView.scroll(to: NSPoint(x: 600, y: 0))
        folderStrip.collectionView.layoutSubtreeIfNeeded()
        check(folderStrip.isFastScrolling, "a fast scroll has deferred visible thumbnail loading")
        click(15, in: folderStrip)
        spin(0.4)
        check(folder.folder.index == 15 && settled == 1 && !folderStrip.isFastScrolling,
              "click takeover delivers the pending visible thumbnail reload exactly once (\(settled))")
        folderStrip.onScrollSettled = settle
        exerciseEyeZoom(check: check)
        exerciseEditor(in: dir, check: check)
        exerciseDelivery(folder, in: dir, check: check)
        exerciseFilenameSelection(folder, window: folderWindow, check: check)
        exerciseWatchedSelection(folder, check: check)
        exerciseFolderScan(folder, in: dir, check: check)
        let smallFolder = dir.appendingPathComponent("small")
        do {
            try FileManager.default.createDirectory(at: smallFolder, withIntermediateDirectories: true)
            if let photo = folder.folder.items.first?.url {
                let copy = smallFolder.appendingPathComponent(photo.lastPathComponent)
                try FileManager.default.copyItem(at: photo, to: copy)
                folder.open(url: copy)
                spin(0.2)
                exerciseBar("fitting folder", folderStrip, fits: true, check: check)
                try QueuedRatingSelfTest.run(folder, in: dir, check: check)
            } else { check(false, "Missing folder fixture photo") }
        } catch { check(false, "Could not create the fitting folder fixture: \(error)") }

        let source = FakeLibrary()
        let photos = SystemPhotoLibraryViewController(source: source)
        let photosWindow = host(photos)
        defer { photos.stop(); photosWindow.orderOut(nil) }
        let snapshot = FakeAssets(count: 32)
        source.loads.last?.finish([], snapshot)
        photos.view.layoutSubtreeIfNeeded()
        exerciseKeys(photos.strip, window: photosWindow, canvas: photos.canvas,
                     position: { Int(photos.displayedAsset?.id ?? "") ?? -1 }, check: check)
        photos.goFirst(nil)
        folder.open(url: dir.appendingPathComponent("photos"))
        exerciseStationaryPointer(folder, photos, check: check)
        exercise("Photos", photos.strip, displayed: { Int(photos.displayedAsset?.id ?? "") ?? -1 }, refresh: {
            source.changed?()
            source.loads.last?.finish([], snapshot)
        }, navigate: { photos.goFirst(nil) }, check: check)
        let strip = photos.strip
        exerciseThumbSettings(photos, source: source, check: check)
        func refreshPhotos() {
            source.changed?()
            spin(0.12) // Allow the temporary empty snapshot to lay out before PhotoKit answers.
            source.loads.last?.finish([], FakeAssets(count: 32))
            spin(0.3)
        }
        for useWheel in [true, false] {
            photos.goFirst(nil)
            spin(0.08)
            click(7, in: strip)
            spin(0.04)
            let before = strip.debugScrollX
            if useWheel, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0),
               let wheel = NSEvent(cgEvent: cg) {
                if let queued = cg.copy() {
                    queued.timestamp = UInt64((ProcessInfo.processInfo.systemUptime - 0.5) * 1e9)
                    if let stale = NSEvent(cgEvent: queued) { strip.scrollWheel(with: stale) }
                }
                check(strip.debugScrollX == before, "a queued wheel tick cannot move the strip after input stops")
                strip.scrollWheel(with: wheel)
            } else if let bar = strip.subviews.compactMap({ $0 as? FilmstripScrollBar }).first {
                let p = bar.convert(NSPoint(x: bar.bounds.width * 0.8, y: bar.bounds.midY), to: nil)
                if let press = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                    windowNumber: photosWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
                    bar.mouseDown(with: press)
                    bar.mouseUp(with: press)
                }
            }
            let manual = strip.debugScrollX
            check(abs(manual - before) > 10, "manual \(useWheel ? "wheel" : "scrollbar") changes the viewport")
            refreshPhotos()
            check(photos.displayedAsset?.id == "7" && abs(manual - strip.debugScrollX) <= 1,
                  "Photos refresh preserves \(useWheel ? "wheel" : "scrollbar") offset \(manual), actual \(strip.debugScrollX)")
        }
        let beforeActivation = strip.debugScrollX
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        spin(0.12)
        source.loads.last?.finish([], FakeAssets(count: 32))
        spin(0.1)
        check(photos.displayedAsset?.id == "7" && abs(beforeActivation - strip.debugScrollX) <= 1,
              "activation refresh of the same album preserves the manual viewport")
        source.changed?()
        source.loads.last?.finish([], FakeAssets(count: 32, offset: -11))
        spin(0.3)
        let reordered = strip.collectionView.layoutAttributesForItem(at: IndexPath(item: 18, section: 0))?.frame
        check(photos.displayedAsset?.id == "7" && abs((reordered?.midX ?? 0) - strip.contentView.bounds.midX) <= 1,
              "refresh moving the current photo follows its new index")
        photos.goFirst(nil)
        check(strip.debugScrollX == 0, "explicit navigation still reveals its destination")
        source.changed?()
        source.loads.last?.finish([], FakeAssets(count: 3))
        photos.view.layoutSubtreeIfNeeded()
        click(2, in: photos.strip)
        spin(0.35)
        check(photos.displayedAsset?.id == "2" && photos.strip.debugScrollX == 0, "a fitting strip stays in place")
        exerciseBar("fitting Photos", strip, fits: true, check: check)

        func rule(_ position: Int, _ modifiers: NSEvent.ModifierFlags, selected: [Int], anchor: Int? = nil,
                  displayed: Int, expect: ([Int], Int, Int?)) {
            var members = Dictionary(uniqueKeysWithValues: selected.map { ($0, $0) })
            let change = FilmstripSelectionRules.click(position, modifiers: modifiers, selected: &members,
                                                       anchor: anchor, displayed: displayed) { $0 }
            check((members.keys.sorted(), change.display, change.anchor) == expect,
                  "click \(position) with \(modifiers) in \(selected) produced \(members.keys.sorted()), \(change)")
        }
        rule(4, [], selected: [1, 2, 3], anchor: 2, displayed: 2, expect: ([4], 4, nil))
        for modifier: NSEvent.ModifierFlags in [.command, .control] {
            rule(5, modifier, selected: [2, 3], displayed: 2, expect: ([2, 3, 5], 5, 5))
        }
        rule(3, .command, selected: [2, 3], displayed: 2, expect: ([2], 2, 3))
        rule(2, .command, selected: [2, 5, 9], displayed: 2, expect: ([5, 9], 5, 2))
        rule(2, .command, selected: [2], displayed: 2, expect: ([2], 2, 2))
        rule(6, .shift, selected: [1, 2, 9], anchor: 4, displayed: 9, expect: ([4, 5, 6], 6, 4))
        rule(1, .shift, selected: [], displayed: 3, expect: ([1, 2, 3], 1, 3))
        rule(7, [.shift, .command], selected: [1, 2], anchor: 4, displayed: 2, expect: ([1, 2, 4, 5, 6, 7], 7, 4))
        func next(_ description: String, _ actual: Int?, _ expected: Int?) {
            check(actual == expected, "\(description) (actual \(actual.map(String.init) ?? "nil"), expected \(expected.map(String.init) ?? "nil"))")
        }
        next("paging inside a group steps to the next selected item",
             FilmstripSelectionRules.next(in: [1, 3, 7], displayed: 3, delta: 1, wrap: false), 7)
        next("paging stops at the group boundary without wrap",
             FilmstripSelectionRules.next(in: [1, 3], displayed: 3, delta: 1, wrap: false), nil)
        next("paging wraps inside the group when enabled",
             FilmstripSelectionRules.next(in: [1, 3, 7], displayed: 7, delta: 1, wrap: true), 1)
        next("backward paging picks the previous selected item",
             FilmstripSelectionRules.next(in: [1, 3, 7], displayed: 7, delta: -1, wrap: false), 3)
        next("a single-item group has nowhere to page",
             FilmstripSelectionRules.next(in: [4], displayed: 4, delta: 1, wrap: true), nil)
        NSLog("FILMSTRIPCENTER summary %d checks, %d failures", checks, failures)
        return failures
    }

    private static func exerciseFolderDateGroups(check: (Bool, String) -> Void) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 2))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let items = [
            ImageItem(url: URL(fileURLWithPath: "/folder/a.jpg"), modified: day1, captureDate: day1),
            ImageItem(url: URL(fileURLWithPath: "/folder/b.jpg"), modified: day1, captureDate: day1.addingTimeInterval(3600)),
            ImageItem(url: URL(fileURLWithPath: "/folder/c.jpg"), modified: day2, captureDate: day2),
            ImageItem(url: URL(fileURLWithPath: "/folder/d.jpg"), modified: nil, captureDate: nil),
        ]
        let capture = FolderModel.dateGroups(in: items, for: .captureDate, calendar: calendar)
        check(capture.map { $0.indices } == [[0, 1], [2], [3]], "capture dates form local-day groups and keep item order")
        check(capture.last?.isUnknownDate == true, "unknown capture dates stay in a dedicated trailing group")
        let modified = FolderModel.dateGroups(in: items, for: .modified, calendar: calendar)
        check(modified.map { $0.indices } == [[0, 1], [2], [3]], "modification dates form independent local-day groups")
        let reversed = FolderModel.dateGroups(in: items.reversed(), for: .captureDate, calendar: calendar)
        check(reversed.map { $0.indices } == [[1], [2, 3], [0]], "reversed folder order reverses dated groups and keeps unknown dates last")
        let large = (0..<20_000).map {
            ImageItem(url: URL(fileURLWithPath: "/folder/\($0).jpg"), modified: day1, captureDate: day1)
        }
        let start = CACurrentMediaTime()
        let largeGroups = FolderModel.dateGroups(in: large, for: .captureDate, calendar: calendar)
        check(largeGroups.count == 1 && largeGroups[0].indices.count == large.count &&
              CACurrentMediaTime() - start < 0.25, "large synthetic folder groups in bounded time")
    }

    private static func exerciseStationaryPointer(_ folder: ViewerViewController, _ photos: SystemPhotoLibraryViewController,
                                                  check: (Bool, String) -> Void) {
        let original = ViewerViewController.toolbarMode
        defer { ViewerViewController.toolbarMode = original }
        func buttons(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        let viewers: [NSViewController] = [folder, photos]
        let forward = #selector(folder.navigateForward(_:)), backward = #selector(folder.navigateBackward(_:))
        let actions = [forward, backward, #selector(folder.zoomFit(_:))]
        let previousTrace = ViewerControlVisibility.debugTrace
        defer { ViewerControlVisibility.debugTrace = previousTrace }
        let start = ProcessInfo.processInfo.systemUptime
        var scenario = ""
        func trace(_ window: NSWindow, _ event: String) {
            guard let viewer = viewers.first(where: { $0.view.window === window }) else { return }
            let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            let context = "\(scenario) \(type(of: viewer)) window=\(window.windowNumber) key=\(window.isKeyWindow) " +
                "responder=\(responder) physicalButtons=\(NSEvent.pressedMouseButtons) mouse=\(window.mouseLocationOutsideOfEventStream)"
            NSLog("FILMSTRIPCENTER toolbar +%.3f %@ %@", ProcessInfo.processInfo.systemUptime - start, context, event)
        }
        ViewerControlVisibility.debugTrace = trace
        func position(_ viewer: NSViewController) -> Int {
            viewer === folder ? folder.folder.index : Int(photos.displayedAsset?.id ?? "") ?? -1
        }
        func press(_ button: NSButton) {
            let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            guard let window = button.window,
                  let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 1,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 1.1,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)
            else { check(false, "cannot synthesize button press"); return }
            // AppKit may consume mouse-up inside its nested button tracking loop.
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(down)
            if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                window.sendEvent(release)
            }
        }
        for mode in [ViewerViewController.ToolbarMode.mouseMove, .edges] {
            ViewerViewController.toolbarMode = mode
            for action in actions {
                scenario = "\(mode) \(action)"
                // A missed forward click must not leave the backward test at the first item.
                let initial = action == backward ? 4 : 0
                if position(folder) != initial { folder.goTo(initial) }
                if position(photos) != initial { photos.select(initial) }
                let controls = viewers.compactMap { viewer -> NSButton? in
                    viewer.view.layoutSubtreeIfNeeded()
                    guard let button = buttons(viewer.view).first(where: { $0.action == action }) else { return nil }
                    let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: viewer.view)
                    if let window = button.window { trace(window, "move to=\(point) index=\(position(viewer))") }
                    // The synthetic pointer has its own button state, independent of physical drags.
                    if viewer === folder { folder.pointerMoved(to: point, buttons: 0) }
                    else { photos.moveBrowsePointer(to: point, buttons: 0) }
                    return button
                }
                guard controls.count == 2 else { check(false, "missing \(action) controls"); continue }
                spin(0.25)
                for _ in 0..<3 {
                    for button in controls { button.performClick(nil) }
                    spin(1.1)
                }
                for (viewer, button) in zip(viewers, controls) {
                    let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: viewer.view.superview)
                    let hit = viewer.view.hitTest(point)
                    let before = position(viewer)
                    if let window = button.window {
                        let target = hit.map { String(describing: type(of: $0)) } ?? "nil"
                        let selector = (hit as? NSControl)?.action.map(NSStringFromSelector) ?? "nil"
                        trace(window, "click point=\(point) hit=\(target) action=\(selector) matches=\(hit === button) " +
                              "hidden=\(button.isHiddenOrHasHiddenAncestor) enabled=\(button.isEnabled) index=\(before)")
                    }
                    check(hit === button && !button.isHiddenOrHasHiddenAncestor,
                          "\(type(of: viewer)) \(mode) keeps \(action) clickable beyond the hide deadline")
                    let others = buttons(viewer.view).filter { $0 !== button && $0.action.map(actions.contains) == true }
                    check(others.allSatisfy(\.isHiddenOrHasHiddenAncestor), "\(type(of: viewer)) \(mode) hides unrelated controls")
                    press(button)
                    let after = position(viewer)
                    if let window = button.window { trace(window, "release index=\(after)") }
                    if action == forward || action == backward {
                        let delta = action == forward ? 1 : -1
                        check(after == before + delta, "\(type(of: viewer)) \(scenario) must page once (\(before) to \(after))")
                    }
                }
                let expected = action == forward ? 4 : 0
                check(folder.folder.index == expected && photos.displayedAsset?.id == String(expected),
                      "\(mode) delivers the click after the deadline for \(action)")
            }
            scenario = "\(mode) departure"
            if mode == .mouseMove {
                for viewer in viewers { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: viewer.view.window) }
            } else {
                folder.pointerMoved(to: NSPoint(x: 360, y: 240), buttons: 0)
                photos.moveBrowsePointer(to: NSPoint(x: 360, y: 240), buttons: 0)
            }
            spin(1.6)
            folder.navigateForward(nil)
            photos.navigateForward(nil)
            for viewer in viewers {
                check(buttons(viewer.view).filter { $0.action.map(actions.contains) == true }.allSatisfy(\.isHiddenOrHasHiddenAncestor),
                      "\(type(of: viewer)) \(mode) keeps controls hidden when paging after departure")
            }
            folder.goFirst(nil)
            photos.goFirst(nil)
        }

        let arrow = NSView(frame: NSRect(x: 12, y: 200, width: 44, height: 56))
        let visibility = ViewerControlVisibility(targets: { $0 == .left ? [arrow] : [] },
                                                 requiredZones: { [.top] }) { _, _ in }
        visibility.pointerMoved(to: CGPoint(x: 34, y: 228), in: folder.view.bounds, buttons: 1)
        check(!visibility.shownZones.contains(.left), "a drag does not reveal the paging control")
        visibility.pointerMoved(to: CGPoint(x: 34, y: 228), in: folder.view.bounds, buttons: 0)
        visibility.scheduleHide(.left, after: 0.01)
        spin(0.1)
        check(visibility.shownZones == [.left, .top], "hover and required search survive a hide deadline")
        arrow.setFrameOrigin(NSPoint(x: 12, y: 300))
        spin(1.2)
        check(visibility.shownZones == [.top], "relayout releases the stationary hover and preserves search")
        for mode in [ViewerViewController.ToolbarMode.mouseMove, .edges] {
            ViewerViewController.toolbarMode = mode
            let tracking = ViewerControlVisibility(targets: { $0 == .left ? [arrow] : [] },
                                                   livePointer: { CGPoint(x: 360, y: 240) }) { _, _ in }
            tracking.pointerMoved(to: CGPoint(x: 34, y: 328), in: folder.view.bounds, buttons: 0)
            tracking.scheduleHide(.left, after: 0.01)
            spin(0.1)
            check(!tracking.shownZones.contains(.left), "\(mode) releases hover after dragging away without mouseMoved")
        }
    }

    private static func exerciseFolderSizes(in dir: URL, host: (NSViewController) -> NSWindow,
                                            check: (Bool, String) -> Void) {
        let photos = dir.appendingPathComponent("sizes")
        do {
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
            for index in 1...6 {
                let name = "a\(index).jpg"
                try FileManager.default.copyItem(at: dir.appendingPathComponent("photos/\(name)"), to: photos.appendingPathComponent(name))
            }
        } catch { check(false, "size fixtures: \(error)"); return }
        let viewers = [ViewerViewController(), ViewerViewController()]
        let windows = viewers.map(host)
        defer { windows.forEach { $0.orderOut(nil) } }
        for (i, viewer) in viewers.enumerated() {
            windows[i].appearance = NSAppearance(named: i == 0 ? .aqua : .darkAqua)
            windows[i].setContentSize(NSSize(width: 970, height: 700))
            viewer.open(url: photos.appendingPathComponent("a4.jpg"))
            waitForScan(viewer)
            if viewer.filmstripHeight.constant == 0 { viewer.toggleFilmstrip(nil) }
            if i == 0 {
                viewer.filmstripClicked(1, [])
                viewer.filmstripClicked(3, .command)
                check(viewer.stripPicked.count == 2 && viewer.folder.index == 3, "folder starts with two selected photos")
            }
        }
        func resize(_ size: CGFloat) {
            FilmstripView.thumbSize = size
            SettingsWindowController.notify(.thumbs)
        }
        func verify(_ viewer: ViewerViewController, _ size: CGFloat) {
            viewer.view.layoutSubtreeIfNeeded()
            let strip = viewer.filmstrip, collection = strip.collectionView
            let visible = strip.contentView.bounds
            let current = IndexPath(item: 3, section: 0)
            let selection: Set<IndexPath> = viewer === viewers[0] ? [IndexPath(item: 1, section: 0), current] : [current]
            let cells = collection.visibleItems()
            check(visible.height == size + 12 && (visible.width < 900 || cells.count == 6) && cells.allSatisfy {
                let frame = $0.view.frame
                return frame.height == size && frame.minY >= visible.minY && frame.maxY <= visible.maxY
            }, "\(size)pt cells fit \(visible)")
            guard let frame = collection.layoutAttributesForItem(at: current)?.frame else { check(false, "missing selection"); return }
            let center = NSPoint(x: frame.midX, y: frame.midY)
            let target = min(max(0, frame.midX - visible.width / 2), strip.debugMaxScrollX)
            check(collection.selectionIndexPaths == selection, "\(size)pt retains folder selection \(selection)")
            check(viewer.folder.current?.url.lastPathComponent == "a4.jpg" &&
                  abs(visible.minX - target) <= 1 && visible.contains(center) && collection.indexPathForItem(at: center) == current,
                  "\(size)pt selected cell is centered and hittable in \(visible), target \(target)")
        }
        for size: CGFloat in [48, 64, 96, 128, 64] {
            resize(size)
            spin(0.35)
            viewers.forEach { verify($0, size) }
        }
        windows[0].setContentSize(NSSize(width: 560, height: 420))
        viewers[1].toggleFilmstrip(nil)
        for size: CGFloat in [128, 48, 96, 64, 128] {
            resize(size)
            verify(viewers[0], size)
            check(viewers[1].filmstrip.isHidden && viewers[1].filmstripHeight.constant == 0, "hidden folder strip stays collapsed")
        }
        viewers[1].toggleFilmstrip(nil)
        verify(viewers[1], 128)
        resize(64)
    }

    private static func exerciseThumbSettings(_ photos: SystemPhotoLibraryViewController, source: FakeLibrary,
                                              check: (Bool, String) -> Void) {
        let strip = photos.strip
        let collection = strip.collectionView
        let originalSize = FilmstripView.thumbSize
        let originalAppearance = strip.window?.appearance
        strip.window?.appearance = NSAppearance(named: .darkAqua)
        func changeSize(_ size: CGFloat) {
            FilmstripView.thumbSize = size
            SettingsWindowController.notify(.thumbs)
        }
        defer {
            strip.window?.appearance = originalAppearance
            changeSize(originalSize)
        }
        func scroll(to offset: CGFloat) {
            strip.contentView.scroll(to: NSPoint(x: offset, y: strip.contentView.bounds.minY))
            strip.reflectScrolledClipView(strip.contentView)
            collection.layoutSubtreeIfNeeded()
            spin(0.05)
        }
        func itemSize(at index: Int) -> NSSize? {
            collection.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.size
        }

        collection.onClick?(6, [])
        collection.onClick?(8, .command)
        scroll(to: 180)
        let offset = strip.debugScrollX
        let selectedPaths: Set<IndexPath> = [IndexPath(item: 6, section: 0), IndexPath(item: 8, section: 0)]
        check(offset > 0 && collection.selectionIndexPaths == selectedPaths && photos.displayedAsset?.id == "8",
              "thumb settings fixture starts with a manually scrolled multiselection")
        let oldRequests = source.requests.filter { $0.size.width == FilmstripView.thumbPixel && !source.cancelled.contains($0.token) }
        let start = source.requests.count
        let loads = source.loads.count
        changeSize(96)
        check(abs(strip.bounds.height - 108) <= 1 && itemSize(at: 6) == NSSize(width: 96, height: 96),
              "Photos applies the larger strip and cell sizes on the settings notification")
        spin(0.05)
        check(photos.displayedAsset?.id == "8" && collection.selectionIndexPaths == selectedPaths && abs(strip.debugScrollX - offset) <= 1,
              "resizing preserves the displayed photo, multiselection and manual viewport")
        check(source.loads.count == loads, "resizing does not reload the album snapshot")
        check(!oldRequests.isEmpty && oldRequests.allSatisfy { source.cancelled.contains($0.token) },
              "resizing cancels all in-flight requests at the old thumbnail size")
        let newRequests = source.requests.dropFirst(start)
        check(!newRequests.isEmpty && newRequests.allSatisfy { $0.size == CGSize(width: 192, height: 192) && !$0.network },
              "resizing requests only local thumbnails at the new pixel size")
        let path = IndexPath(item: 6, section: 0)
        if let old = oldRequests.last(where: { $0.asset == "6" }),
           let new = newRequests.last(where: { $0.asset == "6" && !source.cancelled.contains($0.token) }),
           let cell = collection.item(at: path) as? FilmstripItem,
           let image = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() {
            old.finish(.image(image, final: true))
            check(cell.thumbnailImage == nil, "late completion from the old size cannot paint the cell")
            new.finish(.image(image, final: true))
            check(cell.thumbnailImage != nil, "the replacement request paints the visible cell")
        } else { check(false, "missing the visible cell or its old and replacement thumbnail requests") }

        strip.window?.appearance = NSAppearance(named: .aqua)
        scroll(to: strip.debugMaxScrollX)
        let end = strip.debugScrollX
        changeSize(48)
        check(strip.debugMaxScrollX < end && abs(strip.debugScrollX - strip.debugMaxScrollX) <= 1,
              "shrinking clamps the old scroll position to the new trailing edge")
        check(abs(strip.bounds.height - 60) <= 1 && itemSize(at: 6) == NSSize(width: 48, height: 48),
              "Photos applies the smaller strip and cell sizes immediately")

        photos.toggleFilmstrip(nil)
        changeSize(128)
        check(strip.isHidden && photos.stripHeight.constant == 0, "changing settings keeps a hidden Photos strip collapsed")
        photos.toggleFilmstrip(nil)
        check(!strip.isHidden && abs(strip.bounds.height - 140) <= 1 && itemSize(at: 6) == NSSize(width: 128, height: 128),
              "reopening a hidden Photos strip uses the updated dimensions")
        check(photos.displayedAsset?.id == "8" && collection.selectionIndexPaths == selectedPaths,
              "changing size while hidden preserves the displayed photo and multiselection")
    }

    private static func waitForScan(_ viewer: ViewerViewController) {
        let deadline = Date().addingTimeInterval(10)
        while viewer.debugScanningFolder && Date() < deadline { spin(0.002) }
    }

    private static func exerciseFolderScan(_ viewer: ViewerViewController, in dir: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default, large = dir.appendingPathComponent("large", isDirectory: true)
        guard let source = viewer.folder.current?.url else { check(false, "missing scan fixture"); return }
        do {
            try fm.createDirectory(at: large, withIntermediateDirectories: false)
            for index in 0..<2000 { try fm.linkItem(at: source, to: large.appendingPathComponent("photo-\(index).jpg")) }
            viewer.open(url: large)
            viewer.debugStopFolderWatcher()
            waitForScan(viewer)
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let worker = DispatchSemaphore(value: 0)
            viewer.debugBeforeFolderScan = {
                if !Thread.isMainThread { worker.signal() }
                entered.signal()
                if !Thread.isMainThread { release.wait() }
            }
            defer { viewer.debugBeforeFolderScan = nil; viewer.debugAfterFolderScan = nil; release.signal() }
            viewer.requestFolderScan()
            check(entered.wait(timeout: .now() + 5) == .success && worker.wait(timeout: .now()) == .success,
                  "directory reader runs off the main thread")
            viewer.filmstripClicked(3, [])
            for _ in 0..<8 { viewer.requestFolderScan() }
            check(viewer.folder.index == 3 && viewer.debugScanningFolder, "paging works during a paused scan")
            viewer.debugBeforeFolderScan = { entered.signal() }
            release.signal()
            waitForScan(viewer)
            check(entered.wait(timeout: .now()) == .success && entered.wait(timeout: .now()) == .timedOut,
                  "one follow-up scan services an event burst")
            viewer.debugBeforeFolderScan = nil
            let edited = large.appendingPathComponent("photo-2.jpg")
            try Data(contentsOf: source).write(to: edited, options: .atomic)
            FolderWatcher.noteOwnWrite(edited)
            let own = FolderModel.scan(folderURL: large, knownItems: viewer.folder.allItems, eventPaths: [edited.path])
            check(own.sidecars == nil && own.changed.isEmpty && own.stamps[edited] == FolderWatcher.stamp(of: edited),
                  "own-write events use only the matching file stamps")
            viewer.requestFolderScan(eventPaths: [edited.path])
            waitForScan(viewer)
            viewer.filmstripClicked(3, [])
            viewer.filmstripClicked(5, .command)
            let ownSelection = viewer.actionURLs
            guard let writing = ownSelection.first, ownSelection.count == 2 else { check(false, "missing batch selection"); return }
            let original = dir.appendingPathComponent("original-held.jpg")
            try fm.moveItem(at: writing, to: original)
            try fm.copyItem(at: source, to: writing)
            viewer.debugAfterFolderScan = { entered.signal(); release.wait() }
            viewer.requestFolderScan()
            check(entered.wait(timeout: .now() + 5) == .success, "scan observed a temporary replacement")
            try fm.removeItem(at: writing)
            try fm.moveItem(at: original, to: writing)
            viewer.debugAfterFolderScan = nil
            viewer.requestFolderScan(eventPaths: [writing.path])
            release.signal()
            waitForScan(viewer)
            check(!viewer.debugScanningFolder && viewer.actionURLs == ownSelection,
                  "an event during a scan supersedes stale replacement results before selection changes")
            try Data(contentsOf: source).write(to: writing, options: .atomic)
            viewer.debugAfterFolderScan = { entered.signal(); release.wait() }
            viewer.requestFolderScan()
            check(entered.wait(timeout: .now() + 5) == .success, "scan held while a self-write is being published")
            FolderWatcher.noteOwnWrite(writing)
            viewer.debugAfterFolderScan = nil
            release.signal()
            waitForScan(viewer)
            check(viewer.actionURLs == ownSelection, "publishing a self-write invalidates an older external-replacement classification")
            viewer.filmstripClicked(3, [])
            let sidecar = large.appendingPathComponent("photo-2.xmp")
            try Data("sidecar".utf8).write(to: sidecar)
            viewer.folderDidChange()
            check(viewer.folder.hasSidecar(for: edited), "explicit reconciliation records sidecars before returning")
            let moved = large.appendingPathComponent("sync-late.jpg")
            try fm.linkItem(at: source, to: moved)
            viewer.debugAfterFolderScan = { entered.signal(); release.wait() }
            viewer.requestFolderScan()
            check(entered.wait(timeout: .now() + 5) == .success, "scan held before explicit reconciliation")
            viewer.folderDidChange()
            try fm.removeItem(at: moved)
            viewer.folderDidChange(removing: true)
            viewer.debugAfterFolderScan = nil
            release.signal()
            waitForScan(viewer)
            check(!viewer.debugScanningFolder && !viewer.folder.items.contains { $0.url == moved },
                  "an older worker cannot undo explicit reconciliation")
            let transient = large.appendingPathComponent("photo-1.jpg"), saved = dir.appendingPathComponent("temporarily-missing.jpg")
            try fm.moveItem(at: transient, to: saved)
            viewer.requestFolderScan()
            waitForScan(viewer)
            check(viewer.folder.items.contains { $0.url == transient }, "first missing observation leaves the photo visible")
            try fm.moveItem(at: saved, to: transient)
            // Wait for the actual delayed scan rather than assuming the timer fired after a fixed sleep.
            viewer.debugBeforeFolderScan = { entered.signal() }
            let confirmationDeadline = Date().addingTimeInterval(5)
            var confirmed = false
            while !confirmed && Date() < confirmationDeadline {
                spin(0.002)
                confirmed = entered.wait(timeout: .now()) == .success
            }
            waitForScan(viewer)
            viewer.debugBeforeFolderScan = nil
            check(confirmed && viewer.folder.items.contains { $0.url == transient }, "temporary disappearance survives the delayed confirmation")
            try fm.removeItem(at: transient)
            viewer.requestFolderScan()
            waitForScan(viewer)
            let removalDeadline = Date().addingTimeInterval(5)
            while viewer.folder.items.contains(where: { $0.url == transient }) && Date() < removalDeadline { spin(0.002) }
            check(!viewer.folder.items.contains { $0.url == transient }, "persistent missing file is removed by the delayed scan")
            try fm.linkItem(at: source, to: transient)
            viewer.folderDidChange()
            for _ in 0..<5 {
                let start = ProcessInfo.processInfo.systemUptime
                viewer.requestFolderScan()
                let dispatched = ProcessInfo.processInfo.systemUptime
                waitForScan(viewer)
                check(!viewer.debugScanningFolder && viewer.folder.count == 2000 && viewer.folder.index == 3,
                      "no-change scan finishes without disturbing the displayed photo")
                NSLog("FOLDERSCAN entries=%d main_ms=%.3f total_ms=%.3f", viewer.folder.count,
                      (dispatched - start) * 1000 + viewer.debugScanApplyMS, (ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
            let offline = dir.appendingPathComponent("offline-large", isDirectory: true)
            try fm.moveItem(at: large, to: offline)
            viewer.requestFolderScan()
            waitForScan(viewer)
            check(viewer.folder.count == 2000, "failed listing keeps the current members")
            try fm.moveItem(at: offline, to: large)
            let recovered = large.appendingPathComponent("recovered.jpg")
            try fm.linkItem(at: source, to: recovered)
            let recoveryDeadline = Date().addingTimeInterval(5)
            while !viewer.folder.items.contains(where: { $0.url == recovered }) && Date() < recoveryDeadline { spin(0.002) }
            check(viewer.folder.items.contains { $0.url == recovered }, "one bounded retry recovers after a listing failure")
            viewer.debugAfterFolderScan = {
                entered.signal()
                if !Thread.isMainThread { release.wait() }
            }
            try fm.linkItem(at: source, to: large.appendingPathComponent("late.jpg"))
            viewer.requestFolderScan()
            check(entered.wait(timeout: .now() + 5) == .success, "old directory scan started")
            viewer.debugAfterFolderScan = nil
            viewer.open(url: source)
            viewer.debugStopFolderWatcher()
            let newFolderFile = source.deletingLastPathComponent().appendingPathComponent("while-old-blocked.jpg")
            try fm.copyItem(at: source, to: newFolderFile)
            viewer.requestFolderScan()
            let newFolderDeadline = Date().addingTimeInterval(5)
            while !viewer.folder.items.contains(where: { $0.url == newFolderFile }) && Date() < newFolderDeadline { spin(0.002) }
            check(viewer.folder.items.contains { $0.url == newFolderFile }, "a new folder does not wait for the previous folder's blocked I/O")
            release.signal()
            waitForScan(viewer)
            check(!viewer.debugScanningFolder && viewer.folder.current?.url == source && !viewer.folder.items.contains { $0.url.lastPathComponent == "late.jpg" },
                  "switching folders discards the old result")
        } catch { check(false, "scan fixture failed: \(error)") }
    }

    private static func exerciseWatchedSelection(_ viewer: ViewerViewController, check: (Bool, String) -> Void) {
        let model = viewer.folder, strip = viewer.filmstrip
        guard let root = model.folderURL, model.count > 15 else { check(false, "missing selection fixture"); return }
        viewer.filmstripClicked(7, [])
        viewer.filmstripClicked(9, .command)
        let original = viewer.actionURLs, anchor = model.items[9].url, end = model.items[12].url
        strip.contentView.scroll(to: NSPoint(x: 250, y: 0))
        strip.reflectScrolledClipView(strip.contentView)
        func relativeOffset() -> CGFloat? {
            guard let index = model.index(of: anchor),
                  let frame = strip.collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return nil }
            return frame.minX - strip.contentView.bounds.minX
        }
        let offset = relativeOffset()
        do {
            for name in ["000-first.jpg", "zz-last.jpg"] {
                try FileManager.default.copyItem(at: anchor, to: root.appendingPathComponent(name))
                viewer.requestFolderScan()
                waitForScan(viewer)
                check(viewer.actionURLs == original && viewer.exportableTargets() == original, "external insert preserves export selection")
                check(offset != nil && relativeOffset() == offset, "external insert preserves relative viewport")
            }
            guard let start = model.index(of: anchor), let finish = model.index(of: end) else { check(false, "missing anchor"); return }
            viewer.filmstripClicked(finish, .shift)
            let group = model.items[start...finish].map(\.url)
            check(viewer.actionURLs == group, "Shift uses the surviving anchor")
            viewer.ratingCache[end] = 5
            model.setRating(5, url: end)
            model.setMarked(true, url: end)
            let bytes = try Data(contentsOf: end)
            try bytes.write(to: end, options: .atomic)
            viewer.requestFolderScan()
            waitForScan(viewer)
            check(viewer.actionURLs == Array(group.dropLast()) && viewer.folder.current?.url != end, "same-name replacement leaves the batch")
            let fresh = model.allItems.first { $0.url == end }
            check(fresh?.marked == false && fresh?.rating != 5 && viewer.ratingCache[end] != 5,
                  "a replacement does not inherit the previous photo's rating or mark")
            try FileManager.default.removeItem(at: anchor)
            viewer.folderDidChange(removing: true)
            let survivors = Array(group.dropFirst().dropLast())
            check(viewer.exportableTargets() == survivors, "deletion preserves the remaining export targets")
            for url in survivors { model.setMarked(true, url: url) }
            viewer.toggleMarkedOnly(nil)
            viewer.selectAll(nil)
            try FileManager.default.copyItem(at: end, to: root.appendingPathComponent("outside-filter.jpg"))
            viewer.requestFolderScan()
            waitForScan(viewer)
            check(model.markedOnly && viewer.exportableTargets() == survivors, "filtered export selection survives insertion")
            viewer.toggleMarkedOnly(nil)
        } catch { check(false, "selection fixture failed: \(error)") }
    }

    private static func exerciseLiveChanges(in dir: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default, enabled = Video.enabled
        defer { Video.enabled = enabled }
        do {
            for (ext, movieFirst) in [("JPEG", true), ("jpg", false), ("HeIc", true)] {
                Video.enabled = true
                let root = dir.appendingPathComponent(ext, isDirectory: true)
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                let movie = root.appendingPathComponent("Live.MoV"), still = root.appendingPathComponent("live." + ext)
                let other = root.appendingPathComponent("other.mov"), bytes = Data([1, 2, 3])
                try bytes.write(to: other)
                let model = FolderModel()
                _ = model.open(url: root)
                func compare() {
                    _ = model.syncWithDisk(removing: true)
                    let fresh = FolderModel()
                    _ = fresh.open(url: root)
                    check(model.items.map(\.url) == fresh.items.map(\.url), "live pairing must match a fresh open (\(ext))")
                }
                for url in movieFirst ? [movie, still] : [still, movie] {
                    try bytes.write(to: url)
                    compare()
                }
                try fm.removeItem(at: still)
                check(model.syncWithDisk(removing: false).missing == [still], "delay missing still removal")
                compare()
                Video.enabled = false
                compare()
                Video.enabled = true
                compare()
                let moved = dir.appendingPathComponent("offline-" + ext)
                try fm.moveItem(at: root, to: moved)
                check(model.syncWithDisk(removing: true).missing.isEmpty && model.count == 2, "listing failure retains movies")
                try fm.moveItem(at: moved, to: root)
                let files = try fm.contentsOfDirectory(atPath: root.path)
                let intact = try [movie, other].allSatisfy { try Data(contentsOf: $0) == bytes }
                check(files.count == 2 && intact, "both movies untouched")
            }
        } catch { check(false, "Live fixture failed \(error)") }
    }

    private static func exerciseEditor(in dir: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default, root = dir.appendingPathComponent("editor")
        let saved = UserDefaults.standard.string(forKey: "editorAppPath")
        defer { UserDefaults.standard.set(saved, forKey: "editorAppPath") }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            let photo = root.appendingPathComponent("test.jpg")
            for ext in ["jpg", "dng", "arw"] { try Data([1]).write(to: root.appendingPathComponent("test." + ext)) }
            let viewer = ViewerViewController()
            _ = viewer.view
            viewer.open(url: photo)
            ViewerViewController.storedEditorAppURL = root.appendingPathComponent("missing.app")
            viewer.debugOpenedFiles = []
            var prompted = false
            viewer.debugPickApplication = { done in prompted = true; done(dir.appendingPathComponent("apps/Lightroom.app")) }
            viewer.openInEditor(nil)
            check(prompted && viewer.debugOpenCalls.first?.files.map(\.lastPathComponent) == ["test.jpg"],
                  "a missing editor prompts again and ambiguous RAW candidates never replace a selected JPEG")
        } catch { check(false, "editor fixture failed: \(error)") }
    }

    private static func exerciseDelivery(_ viewer: ViewerViewController, in dir: URL, check: (Bool, String) -> Void) {
        let fm = FileManager.default, target = dir.appendingPathComponent("delivery", isDirectory: true)
        let raw = dir.appendingPathComponent("shot.dng"), jpg = dir.appendingPathComponent("shot.jpg")
        let side = dir.appendingPathComponent("shot.xmp"), files = [raw, jpg, side]
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            for file in files { try Data(file.pathExtension.utf8).write(to: file) }
            let favorite = try DeliveryFolder(target)
            let grouped = RatingDelivery.groups([raw: 5, jpg: 3, dir.appendingPathComponent("none.jpg"): 0])
            check(grouped.count == 1 && Set(grouped[5] ?? []) == [raw, jpg], "keep pairs together at the higher rating and omit unrated photos")
            let split = try RatingDelivery.Batch(root: DeliveryFolder(dir), stars: 5, urls: [raw, jpg])
            check(!fm.fileExists(atPath: split.target.path), "rating preview creates no directories")
            check(try split.copy() == 0 && fm.fileExists(atPath: split.target.appendingPathComponent("shot.xmp").path), "rating copy includes XMP")
            do {
                _ = try split.copy()
                check(false, "new destination must invalidate the original preview")
            } catch { check(true, "new destination invalidates rating confirmation") }
            let restored = try JSONDecoder().decode(DeliveryFolder.self, from: JSONEncoder().encode(favorite))
            check(restored.matches(target), "saved destination survives a restart")
            let existing = target.appendingPathComponent("shot.jpg")
            try Data([1]).write(to: existing)
            guard let snapshot = ViewerViewController.deliverySnapshot([raw, jpg]) else {
                check(false, "missing delivery snapshot"); return
            }
            func copy() -> Int {
                ViewerViewController.transfer([raw, jpg], to: target, move: false, expected: snapshot, favorite: restored).done.count
            }
            check(!DeliveryFolder.hasSpace(for: files, available: 8), "space estimate includes XMP")
            check(copy() == 2 && (try? Data(contentsOf: existing)) == Data([1]), "copy preserves existing files")
            let copies = try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil).filter { $0.lastPathComponent != existing.lastPathComponent }
            check(copies.count == 3 && Set(copies.map { $0.deletingPathExtension().lastPathComponent }).count == 1,
                  "collision renames the whole group: \(copies.map(\.lastPathComponent))")
            check(Set(snapshot.keys.map(\.lastPathComponent)) == Set(files.map(\.lastPathComponent)),
                  "snapshot includes all source files: \(snapshot.keys)")
            let dop = dir.appendingPathComponent("shot.dng.dop"), pp3 = dir.appendingPathComponent("shot.pp3")
            try Data([7]).write(to: dop)
            try Data([8]).write(to: pp3)
            let extra = CopySidecars.find([raw, jpg])
            check(extra.files == [raw: [dop]] && extra.conflicts == [pp3], "only unambiguous linked files are eligible: \(extra.files) / \(extra.conflicts) / \(raw)")
            let combined = snapshot.merging(extra.identities) { first, _ in first }
            let linked = ViewerViewController.transfer([raw, jpg], to: target, move: false, expected: combined,
                selectedCompanions: extra.files, favorite: restored)
            check(linked.failed == 0 && (try? Data(contentsOf: target.appendingPathComponent("shot 3.dng.dop"))) == Data([7]),
                  "copy preserves double extensions and collision numbering: \(linked.failed) \(try fm.contentsOfDirectory(atPath: target.path))")
            try fm.removeItem(at: dop)
            try fm.createSymbolicLink(at: dop, withDestinationURL: side)
            check(CopySidecars.find([raw]).files.isEmpty, "linked file symlinks and ambiguous stems are blocked")
            try fm.removeItem(at: dop)
            try fm.removeItem(at: pp3)
            for file in files {
                check((try? Data(contentsOf: file)) == Data(file.pathExtension.utf8), "source changed: \(file.lastPathComponent)")
            }
            let movie = dir.appendingPathComponent("shot.MOV")
            try fm.createDirectory(at: movie, withIntermediateDirectories: false)
            check(ViewerViewController.deliverySnapshot([jpg]) == nil, "directory cannot be confirmed as a movie")
            check(copy() == 0, "MOV directory must not be copied recursively")
            try fm.removeItem(at: movie)
            try fm.createSymbolicLink(at: movie, withDestinationURL: side)
            check(ViewerViewController.deliverySnapshot([jpg]) == nil, "symlink cannot be confirmed as a movie")
            check(copy() == 0, "MOV symlink must not enter delivery")
            try fm.removeItem(at: movie)
            try Data([3]).write(to: movie)
            check(copy() == 0, "new companion invalidates confirmation")
            try fm.removeItem(at: movie)
            try Data([4]).write(to: side, options: .atomic)
            check(copy() == 0, "replaced XMP invalidates confirmation")
            try fm.removeItem(at: side)
            check(copy() == 0, "removed XMP invalidates confirmation")
            let second = dir.appendingPathComponent("second.jpg")
            try Data([5]).write(to: second)
            let pair = [jpg, second]
            let partial = ViewerViewController.transfer(pair, to: target, move: false,
                expected: RawFileSafety.FileIdentity.snapshot(pair), favorite: restored) { progress in
                if progress == 1 { try? Data([6]).write(to: second, options: .atomic) }
            }
            check(partial.done == [jpg] && partial.failed == 1 && !fm.fileExists(atPath: target.appendingPathComponent("second.jpg").path),
                  "changes during batch prevent delivery of the replacement")
            try Data([2]).write(to: raw, options: .atomic)
            check(copy() == 0, "replacement after confirmation blocks the group")
            try fm.removeItem(at: target)
            check(!restored.matches(target) && copy() == 0 && !fm.fileExists(atPath: target.path), "offline folder is never recreated")
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            check(!restored.matches(target), "same path with a different directory identity is rejected")
            let old = DeliveryFolder.saved, moves = ViewerViewController.exportFolderMoves
            defer { DeliveryFolder.saved = old; ViewerViewController.exportFolderMoves = moves }
            ViewerViewController.exportFolderMoves = true
            DeliveryFolder.saved = [try DeliveryFolder(target)]
            let menu = NSMenu()
            DeliveryFolder.populate(menu)
            guard let item = menu.items.first, let window = viewer.view.window, let current = viewer.folder.current?.url else {
                check(false, "missing delivery window"); return
            }
            viewer.copyToFavorite(item)
            spin(0.3)
            guard let sheet = window.attachedSheet else { check(false, "copy must ask first"); return }
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            spin(0.4)
            check(try fm.contentsOfDirectory(atPath: target.path).isEmpty, "cancel does not copy")
            viewer.copyToFavorite(item)
            spin(0.3)
            guard let confirmation = window.attachedSheet else { check(false, "missing second confirmation"); return }
            window.endSheet(confirmation, returnCode: .alertFirstButtonReturn)
            spin(0.5)
            let names = try fm.contentsOfDirectory(atPath: target.path)
            check(names == [current.lastPathComponent] && fm.fileExists(atPath: current.path) && ViewerViewController.exportFolderMoves,
                  "favorite copies only current photo and ignores remembered move: \(names)")
            if let remove = menu.items.last?.submenu?.items.first { viewer.removeFavoriteFolder(remove) }
            check(DeliveryFolder.saved.isEmpty && fm.fileExists(atPath: target.path), "forgetting a destination keeps its files")
        } catch { check(false, "delivery fixture failed: \(error)") }
    }

    private static func exerciseEyeZoom(check: (Bool, String) -> Void) {
        #if !FLIPIC_PRO
        let e = KeyCombo(keyCode: 14, chars: "e")
        let oldBinding = Shortcuts.combo(for: .histogram)
        check(Shortcuts.owner(of: e) == .zoomEye, "E invokes eye zoom by default")
        Shortcuts.set(e, for: .histogram)
        check(Shortcuts.combo(for: .zoomEye) == nil && Shortcuts.owner(of: e) == .histogram,
              "existing custom E bindings take precedence")
        Shortcuts.set(oldBinding, for: .histogram)
        #endif
        let left = CGPoint(x: 0.35, y: 0.42), middle = CGPoint(x: 0.5, y: 0.5)
        check(EyeZoom.target([(left, 2), (middle, 1)]) == left && EyeZoom.target([(left, 2), (middle, 2)]) == middle,
              "eye zoom prefers the largest face, breaking ties by distance to center")
        guard let image = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { check(false, "missing eye zoom fixture"); return }
        let canvas = ZoomableImageView()
        canvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        guard let preview = ImageExporter.scaled(image, longEdge: 400) else {
            check(false, "missing eye zoom preview"); return
        }
        canvas.set(image: preview, logicalSize: CGSize(width: 800, height: 600), resetToFit: true, isNew: true)
        let original = canvas.viewState, zoom = EyeZoom()
        var misses = 0
        func toggle(_ point: CGPoint?) {
            zoom.toggle(in: canvas, detect: { _ in point }, valid: { true }, missing: { misses += 1 })
        }
        toggle(left)
        spin(0.05)
        check(canvas.viewState.center == left && canvas.displayedScale == 1, "eye midpoint centered at actual size")
        canvas.set(image: image, resetToFit: false, isNew: false)
        toggle(left)
        check(canvas.viewState == original, "second press restores the viewport after the full image replaces its preview")
        toggle(nil)
        spin(0.05)
        check(misses == 1 && canvas.viewState == original, "missing eyes leave zoom unchanged")
        toggle(left)
        zoom.reset()
        spin(0.05)
        check(canvas.viewState == original && misses == 1, "paging discards pending eye zoom")
        toggle(left)
        canvas.zoomIn()
        let manual = canvas.viewState
        spin(0.05)
        check(canvas.viewState == manual, "manual zoom supersedes pending eye detection")
    }

    private static func exerciseFilenameSelection(_ viewer: ViewerViewController, window: NSWindow,
                                                  check: (Bool, String) -> Void) {
        let urls = viewer.folder.items.map(\.url)
        guard urls.count > 3 else { check(false, "missing filename selection fixtures"); return }
        viewer.selectByFilename(nil)
        spin(0.3)
        guard let sheet = window.attachedSheet else { check(false, "missing filename sheet"); return }
        defer { if sheet.sheetParent != nil { window.endSheet(sheet, returnCode: .cancel) } }
        let views = sheet.contentView?.subviews ?? []
        guard let input = views.compactMap({ ($0 as? NSScrollView)?.documentView as? NSTextView }).first(where: { $0.isEditable }),
              let apply = views.compactMap({ $0 as? NSStackView }).first?.arrangedSubviews.last as? NSButton else {
            check(false, "missing filename selection controls"); return
        }
        let original = viewer.actionURLs
        input.string = [urls[3], urls[1], urls[3]].map(\.lastPathComponent).joined(separator: "\n")
        input.didChangeText()
        let deadline = Date().addingTimeInterval(3)
        while !apply.isEnabled && Date() < deadline { spin(0.03) }
        check(apply.isEnabled && viewer.actionURLs == original, "preview preserves the existing selection")
        apply.performClick(nil)
        let completed = Date().addingTimeInterval(3)
        while (window.attachedSheet != nil || viewer.actionURLs == original) && Date() < completed { spin(0.01) }
        check(window.attachedSheet == nil && viewer.actionURLs == [urls[1], urls[3]] && viewer.folder.index == 1,
              "confirmed names select visible photos once in filmstrip order and focus the first match")
    }

    private static func exerciseKeys(_ strip: FilmstripView, window: NSWindow, canvas: NSView,
                                     position: () -> Int, check: (Bool, String) -> Void) {
        let collection = strip.collectionView
        func press(_ code: UInt16, shift: Bool = false, repeating: Bool = false) {
            let text = code == 48 ? "\t" : (code == 123 ? "\u{f702}" : "\u{f703}")
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: text,
                                             charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code) else { return }
            window.firstResponder?.keyDown(with: key)
        }
        collection.onClick?(0, [])
        window.makeFirstResponder(canvas)
        window.recalculateKeyViewLoop()
        for _ in 0..<32 where window.firstResponder !== collection { press(48) }
        check(window.firstResponder === collection, "Tab reaches the filmstrip")
        guard window.makeFirstResponder(collection) else { check(false, "strip accepts keyboard focus"); return }
        press(123)
        check(position() == 0, "left arrow stops at the first thumbnail")
        let click = collection.onClick
        var attempts = 0
        collection.onClick = { _, _ in attempts += 1 }
        press(124)
        check(attempts == 1 && position() == 0 && collection.selectionIndexPaths == [IndexPath(item: 0, section: 0)],
              "a declined click delegate leaves the viewer and collection at the original item")
        collection.onClick = click
        press(124)
        press(124, shift: true)
        press(124, shift: true, repeating: true)
        check(position() == 3 && Set(collection.selectionIndexPaths.map(\.item)) == [1, 2, 3] && window.firstResponder === collection,
              "one navigation per arrow, with repeat extending from the stable anchor")
        press(123, shift: true)
        check(position() == 2 && Set(collection.selectionIndexPaths.map(\.item)) == [1, 2],
              "Shift-Left contracts from the same anchor")
        let count = collection.numberOfItems(inSection: 0)
        for _ in 0..<count { press(124, repeating: true) }
        spin(0.25)
        check(position() == count - 1 && collection.selectionIndexPaths.count == 1 && strip.debugScrollX >= strip.debugMaxScrollX - 1,
              "right repeat stops at the last visible item and reveals it")
        check((collection.accessibilityValue() as? String)?.isEmpty == false, "strip announces the current thumbnail")
        let field = NSSearchField(frame: NSRect(x: 4, y: 4, width: 160, height: 24))
        window.contentView?.addSubview(field)
        field.stringValue = "search"
        window.makeFirstResponder(field)
        let editor = field.currentEditor()
        editor?.selectedRange = NSRange(location: 4, length: 0)
        press(123)
        check(editor != nil && window.firstResponder === editor && editor?.selectedRange.location == 3 && position() == count - 1,
              "an arrow in the search field edits text without navigating")
        window.makeFirstResponder(canvas)
        field.removeFromSuperview()
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func click(_ index: Int, in strip: FilmstripView, modifiers: NSEvent.ModifierFlags = [],
                              drag: Bool = false, whilePressed: () -> Void = {}) {
        let cv = strip.collectionView
        guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame,
              let window = cv.window else { return }
        let location = cv.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let events: [NSEvent.EventType] = drag ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in events {
            let point = type == .leftMouseDown ? location : CGPoint(x: location.x + (drag ? 9 : 0), y: location.y)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown:
                cv.mouseDown(with: event)
                whilePressed()
            case .leftMouseDragged: cv.mouseDragged(with: event)
            default: cv.mouseUp(with: event)
            }
        }
    }

    /// Sample the actual drawing at a column inside the knob. A transparent background makes
    /// separate rows of ink distinguishable in either appearance and at any backing scale.
    private static func inkRows(in bar: FilmstripScrollBar, at x: CGFloat) -> IndexSet {
        let width = Int(bar.bounds.width), height = Int(bar.bounds.height)
        guard width > 0, height > 0, let image = NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: image) else { return [] }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        bar.draw(bar.bounds)
        NSGraphicsContext.restoreGraphicsState()
        return IndexSet((0..<height).filter { (image.colorAt(x: Int(x), y: $0)?.alphaComponent ?? 0) > 0.05 })
    }

    private static func exerciseBar(_ name: String, _ strip: FilmstripView, fits: Bool, check: (Bool, String) -> Void) {
        guard let bar = strip.subviews.compactMap({ $0 as? FilmstripScrollBar }).first,
              let window = strip.window else { check(false, "\(name) missing the scrollbar"); return }
        let original = strip.scrollerStyle
        defer { strip.scrollerStyle = original }
        for style in [NSScroller.Style.overlay, .legacy] {
            let label = "\(name) \(style == .legacy ? "always" : "overlay")"
            strip.scrollerStyle = style
            strip.contentView.scroll(to: .zero)
            strip.layoutSubtreeIfNeeded()
            strip.flashScrollers()
            spin(0.12)
            let native = strip.subviews.compactMap { $0 as? NSScroller }
            check(!strip.hasHorizontalScroller && native.isEmpty, "\(label) has native scrollers: \(native.map(\.frame))")
            check(abs(strip.bounds.height - (FilmstripView.thumbSize + 12)) < 1,
                  "\(label) preserves the original six-point margins")
            let start = NSPoint(x: 15, y: bar.bounds.midY)
            func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
                let location = bar.convert(point, to: nil)
                if type == .mouseEntered || type == .mouseExited {
                    return NSEvent.enterExitEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 1, userData: nil)!
                }
                return NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            }
            func hit(_ p: NSPoint) -> NSView? {
                guard let root = window.contentView else { return nil }
                return root.hitTest(bar.convert(p, to: root.superview))
            }
            check(strip.scrollerStyle == style, "\(label) uses the requested AppKit scroller style")
            bar.mouseExited(with: event(.mouseExited, start))
            spin(0.16)
            let idle = inkRows(in: bar, at: start.x)
            check(bar.isAccessibilityElement() == !fits && (strip.accessibilityHorizontalScrollBar() as? NSView === bar) == !fits,
                  "\(label) exposes the horizontal scrollbar only when the content overflows")
            if fits {
                check(strip.debugMaxScrollX <= 1 && idle.isEmpty && hit(start) !== bar, "\(label) has neither ink nor a scrollbar hit")
                continue
            }
            check(idle.count == 4 && idle.rangeView.count == 1, "\(label) draws a single idle knob")
            check(hit(start) === bar && bar.frame.height == 6, "\(label) uses the existing bottom margin for dragging")
            if let frame = strip.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame {
                let bottom = strip.collectionView.convert(NSPoint(x: frame.midX, y: frame.maxY - 1), to: strip.superview)
                check(strip.hitTest(bottom)?.isDescendant(of: strip.collectionView) == true, "\(label) thumbnail owns its bottom edge")
            }
            bar.mouseEntered(with: event(.mouseEntered, start))
            var samples = [IndexSet]()
            for _ in 0..<10 {
                spin(0.016)
                samples.append(inkRows(in: bar, at: start.x))
            }
            let expanded = samples.last!
            check(expanded.count == 6 && samples.allSatisfy { rows in
                rows.rangeView.count == 1 && rows.isSuperset(of: idle) && (rows.first == idle.first || rows.last == idle.last)
            }, "\(label) keeps one anchored knob throughout expansion")
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                check(samples.allSatisfy { $0 == expanded }, "\(label) skips intermediate frames under Reduce Motion")
            }
            bar.mouseDown(with: event(.leftMouseDown, start))
            let drag = NSPoint(x: start.x + 100, y: start.y + 30)
            bar.mouseExited(with: event(.mouseExited, drag))
            bar.mouseDragged(with: event(.leftMouseDragged, drag))
            spin(0.16)
            check(strip.debugScrollX > 0 && inkRows(in: bar, at: drag.x) == expanded && inkRows(in: bar, at: start.x).isEmpty
                && strip.subviews.allSatisfy { !($0 is NSScroller) }, "\(label) drags one expanded knob outside the lane")
            bar.mouseUp(with: event(.leftMouseUp, drag))
            // AppKit can deliver the last animation update after its nominal duration.
            let releaseDeadline = ProcessInfo.processInfo.systemUptime + 0.5
            var released = inkRows(in: bar, at: drag.x)
            while released != idle, ProcessInfo.processInfo.systemUptime < releaseDeadline {
                spin(0.01)
                released = inkRows(in: bar, at: drag.x)
            }
            check(released == idle,
                  "\(label) contracts after release outside (expected \(Array(idle)), got \(Array(released)))")
            if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: -60, wheel3: 0),
               let wheel = NSEvent(cgEvent: cg) {
                let before = strip.debugScrollX
                strip.scrollWheel(with: wheel)
                spin(0.12)
                check(wheel.hasPreciseScrollingDeltas && strip.debugScrollX > before, "\(label) accepts a precise horizontal scroll")
            } else { check(false, "\(label) could not synthesize the horizontal scroll") }
            bar.setAccessibilityValue(0.5)
            let middle = strip.debugScrollX
            check(bar.accessibilityRole() == .scrollBar && bar.accessibilityOrientation() == .horizontal
                && bar.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityValue(_:)))
                && abs(((bar.accessibilityValue() as? NSNumber)?.doubleValue ?? 0) - 0.5) < 0.01
                && abs(middle - strip.debugMaxScrollX / 2) <= 1, "\(label) exposes a writable horizontal scroll position")
            check(bar.accessibilityPerformIncrement() && strip.debugScrollX > middle
                && bar.accessibilityPerformDecrement() && abs(strip.debugScrollX - middle) <= 1,
                  "\(label) scrolls in both directions through accessibility actions")
        }
    }

    private static func exercise(_ name: String, _ strip: FilmstripView, displayed: () -> Int,
                                 refresh: () -> Void, navigate: () -> Void, check: (Bool, String) -> Void) {
        let cv = strip.collectionView
        spin(0.2)
        let last = cv.numberOfItems(inSection: 0) - 1
        guard last >= 20 else { check(false, "\(name) has too few fixtures"); return }
        func target(_ index: Int) -> CGFloat {
            guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return -1 }
            return min(max(frame.midX - strip.contentView.bounds.width / 2, 0), strip.debugMaxScrollX)
        }
        func position(_ x: CGFloat) {
            strip.contentView.scroll(to: NSPoint(x: x, y: strip.contentView.bounds.minY))
            strip.reflectScrolledClipView(strip.contentView)
            cv.layoutSubtreeIfNeeded()
            spin(0.05)
        }
        exerciseBar(name, strip, fits: false, check: check)
        let index = 15, end = target(index), start = end - 190
        position(start)
        guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else {
            check(false, "\(name) fixture is missing the target's layout attributes"); return
        }
        check(cv.visibleRect.contains(frame), "\(name) target starts fully visible and off-center")
        let prepareSingle = cv.prepareDrag
        var dragged: Int?
        cv.prepareDrag = { index, _ in dragged = index; return {} }
        click(index, in: strip, drag: true) {
            check(displayed() == index && cv.selectionIndexPaths == [IndexPath(item: index, section: 0)],
                  "\(name) selects and displays synchronously on mouse-down")
            spin(0.35)
            check(abs(strip.debugScrollX - start) <= 1, "\(name) long press keeps the thumbnail under the pointer")
        }
        cv.prepareDrag = prepareSingle
        spin(0.3)
        check(dragged == index && abs(strip.debugScrollX - start) <= 1, "\(name) single drag never centers on release")
        position(start)
        click(index, in: strip) {
            refresh()
            check(abs(strip.debugScrollX - start) <= 1, "\(name) same-selection refresh while pressed preserves the viewport")
        }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduced {
            check(abs(strip.debugScrollX - end) <= 1, "\(name) centers immediately under Reduce Motion")
        } else {
            check(abs(strip.debugScrollX - start) <= 2, "\(name) click jumped from \(start) to \(strip.debugScrollX)")
            let deadline = Date().addingTimeInterval(0.5)
            while strip.debugScrollX < start + 8, Date() < deadline { spin(0.005) }
            let mid = strip.debugScrollX
            refresh()
            NSLog("FILMSTRIPCENTER %@ start=%.1f intermediate=%.1f refreshed=%.1f target=%.1f", name, start, mid, strip.debugScrollX, end)
            check(mid > start + 2 && mid < end - 2 && abs(mid - strip.debugScrollX) <= 2,
                  "\(name) refresh during motion: start \(start), intermediate \(mid), refreshed \(strip.debugScrollX), target \(end)")
        }
        spin(0.45)
        check(abs(strip.debugScrollX - end) <= 1, "\(name) settles at \(end), actual \(strip.debugScrollX)")
        if !reduced, let window = strip.window, let contentView = window.contentView {
            let originalSize = contentView.bounds.size
            position(start)
            click(index, in: strip)
            spin(0.04)
            window.setContentSize(NSSize(width: 640, height: 420))
            contentView.layoutSubtreeIfNeeded()
            spin(0.4)
            let resizedTarget = target(index)
            check(displayed() == index && abs(strip.debugScrollX - resizedTarget) <= 1,
                  "\(name) finishes centering after resizing to 640×420 (expected \(resizedTarget), actual \(strip.debugScrollX))")
            window.setContentSize(originalSize)
            contentView.layoutSubtreeIfNeeded()
            position(end)
        }
        click(index + 3, in: strip)
        spin(0.045)
        let turn = strip.debugScrollX
        click(index - 2, in: strip)
        if !reduced { check(abs(turn - strip.debugScrollX) <= 2, "\(name) retarget starts at current position") }
        spin(0.45)
        check(displayed() == index - 2 && abs(strip.debugScrollX - target(index - 2)) <= 1,
              "\(name) latest click wins")
        click(index, in: strip)
        spin(0.04)
        navigate()
        spin(0.45)
        check(displayed() == 0 && abs(strip.debugScrollX) <= 1, "\(name) navigation supersedes the click")
        click(2, in: strip, modifiers: .command)
        click(4, in: strip, modifiers: .shift)
        let group = Set([2, 3, 4].map { IndexPath(item: $0, section: 0) })
        check(cv.selectionIndexPaths == group, "\(name) modified clicks preserve range selection")
        let beforeDrag = strip.debugScrollX
        // Intercept the drag handoff before it opens a real system dragging session.
        let prepare = cv.prepareDrag
        var pressed: Int?
        cv.prepareDrag = { index, _ in pressed = index; return {} }
        click(3, in: strip, drag: true)
        cv.prepareDrag = prepare
        spin(0.35)
        check(pressed == 3 && cv.selectionIndexPaths == group && abs(strip.debugScrollX - beforeDrag) <= 1,
              "\(name) dragging a selected group preserves its selection and position")
        for edge in [0, last] {
            let limit = edge == 0 ? 0 : strip.debugMaxScrollX
            position(edge == 0 ? 22 : limit - 22)
            click(edge, in: strip)
            spin(0.4)
            check(displayed() == edge && abs(strip.debugScrollX - limit) <= 1, "\(name) clamps at item \(edge)")
        }
    }
}
#endif
