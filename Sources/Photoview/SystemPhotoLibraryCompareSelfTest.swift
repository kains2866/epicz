#if DEBUG
import AppKit
import Photos

@MainActor
enum SystemPhotoLibraryCompareSelfTest {
    private struct Snapshot: LibraryAssets {
        var count = 1000
        var revision = 0
        func index(of id: String) -> Int? { Int(id).flatMap { (0..<count).contains($0) ? $0 : nil } }
        func item(at index: Int) -> LibraryImageItem {
            LibraryImageItem(id: String(index), pixelSize: CGSize(width: 8000, height: 6000),
                             modificationDate: Date(timeIntervalSinceReferenceDate: Double(index == 2 ? revision : 0)),
                             hasAdjustments: index == 2)
        }
    }

    static func run() -> Int32 {
        let source = FakeLibrary()
        let details = SystemPhotoLibraryToolsSelfTest.Details()
        let viewer = SystemPhotoLibraryViewController(source: source, details: details)
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        var checks = 0
        var failures: Int32 = 0
        func check(_ value: Bool, _ description: String) {
            checks += 1
            if !value { failures += 1; NSLog("LIBRARYCOMPARE FAIL %@", description) }
        }
        do {
            let names = SystemPhotoLibraryToolsSelfTest.Details()
            let first = Snapshot().item(at: 0)
            let pane = LibraryComparisonRendition(first, version: .current, image: viewer.canvas, source: source)
            pane.canRead = { true }
            pane.loadFilename(using: names) {}
            let stale = names.info.last
            pane.replace(with: Snapshot().item(at: 1))
            pane.replace(with: first)
            pane.loadFilename(using: names) {}
            names.info.last?.finish(LibraryPhotoDetails(filename: "fresh.jpg", pixelSize: .zero, captureDate: nil, modificationDate: nil))
            stale?.finish(nil)
            check(names.cancelledInfo.contains(0) && pane.filename == "fresh.jpg",
                  "returning to the same asset rejects its cancelled filename callback")
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        func item(_ action: Selector, in menu: NSMenu?) -> NSMenuItem? {
            for child in menu?.items ?? [] {
                if child.action == action { return child }
                if let match = item(action, in: child.submenu) { return match }
            }
            return nil
        }
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                source.loads.last?.finish([], Snapshot())
                window.contentView?.layoutSubtreeIfNeeded()
                guard let strip = find(FilmstripView.self, in: viewer.view),
                      let command = item(#selector(ViewerViewController.toggleCompare(_:)), in: NSApp.mainMenu) else {
                    check(false, "missing production filmstrip or Photo menu"); return
                }
                strip.collectionView.onClick?(2, [])
                strip.collectionView.onClick?(5, .command)
                check(NSApp.sendAction(command.action!, to: nil, from: command), "Photo menu routes Compare to the library window")
                guard let grid = find(CompareView.self, in: viewer.view), grid.panes.count == 2 else {
                    check(false, "two selected assets open two comparison panes"); return
                }
                SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
                let info = viewer.tools.info
                let center = info.convert(NSPoint(x: info.bounds.midX, y: info.bounds.midY), to: viewer.view.superview)
                check(viewer.view.hitTest(center) === info && grid.convert(grid.bounds, to: viewer.view).maxY == viewer.view.bounds.maxY,
                      "comparison extends under the clickable Info button")
                let pixels = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
                @MainActor func requests() -> [FakeLibrary.Request] { source.requests.filter { $0.size.width > FilmstripView.thumbPixel && $0.size != PHImageManagerMaximumSize } }
                @MainActor @discardableResult func key(_ combo: KeyCombo) -> Bool {
                    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers, timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: combo.chars,
                        charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode)!
                    if combo.isMenuCombo, NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
                    window.sendEvent(event)
                    return false
                }
                @MainActor func perform(_ action: ShortcutAction) { key(Shortcuts.combo(for: action)!) }
                @MainActor func press(_ button: NSButton) { _ = button.sendAction(button.action, to: button.target) }
                let initial = requests()
                check(initial.map(\.asset) == ["2", "5"] && initial.allSatisfy { !$0.network && $0.size.width <= 3072 },
                      "ordered picks request only bounded local renditions")
                guard initial.count == 2 else { return }
                details.info.first?.finish(LibraryPhotoDetails(filename: "before.jpg", pixelSize: .zero, captureDate: nil, modificationDate: nil))
                check(grid.panes[0].debugInfo.contains("before.jpg"), "pane footer shows the matching asset filename")
                viewer.picksStore.setPicked(true, ids: ["2"])
                viewer.picksStore.setLocalRating(4, ids: ["2"])
                check(grid.panes[0].debugInfo.contains("[marked] ★★★★") && !grid.panes[1].debugInfo.contains("[marked]"),
                      "comparison updates the correct pane after a pick and rating change")
                let oversized = CGContext(data: nil, width: 5120, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
                initial[0].finish(.image(oversized, final: false))
                check(grid.panes[0].imageView.pixelSizeOfDisplayedImage.width <= initial[0].size.width,
                      "an oversized returned bitmap is reduced before the pane retains it")
                initial[0].finish(.image(pixels, final: false))
                initial[1].finish(.image(pixels, final: true))
                let savedDocking = UserDefaults.standard.object(forKey: "infoPanelDocked")
                defer { UserDefaults.standard.set(savedDocking, forKey: "infoPanelDocked") }
                ViewerViewController.infoPanelDocked = true
                let initialSize = viewer.view.bounds.size
                window.setContentSize(NSSize(width: 900, height: 520))
                viewer.view.layoutSubtreeIfNeeded()
                let fullComparison = grid.frame
                viewer.toggleInfoPanel(nil)
                viewer.view.layoutSubtreeIfNeeded()
                if let panel = find(InfoPanelView.self, in: viewer.view) {
                    check(panel.docked && grid.frame == viewer.canvas.frame && !grid.frame.intersects(panel.frame),
                          "comparison uses the docked canvas without overlapping Info")
                    check(grid.panes[1].imageView.currentImage === pixels, "docking keeps the loaded comparison image")
                    viewer.toggleInfoPanel(nil)
                    viewer.view.layoutSubtreeIfNeeded()
                    check(panel.isHidden && grid.frame == fullComparison && viewer.comparison?.grid === grid,
                          "closing Info restores the same comparison to full width")
                } else { check(false, "comparison can open Info") }
                window.setContentSize(initialSize)
                viewer.view.layoutSubtreeIfNeeded()
                viewer.zoomActual(nil)
                let zoom = grid.panes[1].imageView.viewState
                check(!zoom.fit && abs(grid.panes[0].imageView.viewState.zoom - zoom.zoom) < 0.02, "Zoom menu synchronizes both panes")
                grid.panes[1].imageView.debugPan(dx: -60, dy: -40)
                check(abs(grid.panes[1].imageView.viewState.center.x - grid.panes[0].imageView.viewState.center.x) < 0.002,
                      "drag synchronizes normalized position")
                perform(.compareSync)
                let fixed = grid.panes[0].imageView.viewState
                viewer.zoomOut(nil)
                check(grid.panes[0].imageView.viewState == fixed, "sync shortcut lets the active pane zoom independently")
                perform(.compareSync)
                perform(.next)
                check(viewer.displayedAsset?.id == "6" && grid.panes[0].imageView.currentImage === pixels, "arrow replaces only candidate")
                let leftRequest = requests().last(where: { $0.asset == "2" })!
                leftRequest.finish(.cloud)
                let download = grid.panes[0].subviews.compactMap { $0 as? NSButton }.first { $0.title == L10n.t("photoLibrary.download", "下载以查看") }
                check(download != nil && !requests().contains(where: \.network), "cloud pane waits for explicit download")
                if let download {
                    viewer.showLibraryPhotoSearch(nil)
                    viewer.view.layoutSubtreeIfNeeded()
                    let buttonFrame = download.convert(download.bounds, to: viewer.view)
                    let point = viewer.view.convert(NSPoint(x: buttonFrame.midX, y: buttonFrame.midY), to: viewer.view.superview)
                    if let search = find(EpiczPhotoSearchBar.self, in: viewer.view) {
                        check(buttonFrame.maxY < search.convert(search.bounds, to: viewer.view).minY && viewer.view.hitTest(point) === download,
                              "the pane download remains clickable below search")
                    } else { check(false, "comparison can show the search controls") }
                    viewer.searchController.close()
                    press(download)
                    let cloud = requests().last!
                    check(cloud.asset == "2" && cloud.network, "download button targets and activates its pane")
                    cloud.progress(0.999)
                    cloud.progress(0.5)
                    check(download.title.contains(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 99)),
                          "comparison download progress does not move backward")
                    cloud.finish(.failure)
                    check(download.title == L10n.t("photoLibrary.retry", "重试") &&
                          download.toolTip == L10n.t("clip.err.network", "下载没有完成，请检查网络后重试"),
                          "a failed comparison download offers Retry with connection guidance")
                    press(download)
                    let retry = requests().last!
                    cloud.progress(0.8)
                    check(retry.token != cloud.token && retry.asset == cloud.asset && retry.network &&
                          download.title.contains(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 0)),
                          "comparison retries the same rendition and ignores old progress")
                    perform(.comparePane)
                    check(source.cancelled.contains(retry.token), "switching panes cancels the inactive transfer")
                    retry.finish(.image(pixels, final: true))
                }
                let custom = KeyCombo(keyCode: 8, mods: [.command, .control], chars: "c")
                let saved = Shortcuts.combo(for: .compare4)
                Shortcuts.set(custom, for: .compare4)
                check(key(custom), "custom binding dispatches via the main menu")
                Shortcuts.set(saved, for: .compare4)
                check(grid.panes.count == 4, "configured four-pane menu binding expands the existing comparison")
                for (appearance, size) in [(NSAppearance.Name.darkAqua, NSSize(width: 640, height: 420)), (.aqua, NSSize(width: 1000, height: 720))] {
                    window.appearance = NSAppearance(named: appearance)
                    window.setContentSize(size)
                    viewer.view.layoutSubtreeIfNeeded()
                    check(grid.panes.allSatisfy { !$0.frame.isEmpty && grid.bounds.contains($0.frame) }, "all four panes fit in \(appearance.rawValue)")
                }
                strip.collectionView.onClick?(12, [])
                check(viewer.displayedAsset?.id == "12", "filmstrip replaces the active pane")
                source.changed?()
                check(viewer.displayedAsset == nil && !viewer.validateMenuItem(command) && grid.isHidden, "pending scope hides and disables comparison")
                let beforeRefresh = requests().count
                source.loads.last?.finish([], Snapshot(revision: 1))
                check(!grid.isHidden && requests().dropFirst(beforeRefresh).map(\.asset) == ["2"], "refresh independently replaces edited rendition")
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
                source.loads.last?.finish([], Snapshot(revision: 1))
                check(find(CompareView.self, in: viewer.view) === grid, "foreground scope refresh restores the same grid")
                let survivingPane = grid.panes[0]
                source.changed?()
                source.loads.last?.finish([], Snapshot(count: 12, revision: 1))
                check(grid.panes.count == 3 && grid.panes[0] === survivingPane, "removing a compared asset preserves surviving panes")
                key(KeyCombo(keyCode: 53, chars: "\u{1b}"))
                check(find(CompareView.self, in: viewer.view) == nil, "Escape returns to the library")
                strip.collectionView.onClick?(2, [])
                strip.collectionView.onClick?(5, .command)
                let beforeAfter = #selector(ViewerViewController.toggleBeforeAfter(_:))
                @MainActor func contextComparison(at index: Int) -> NSMenuItem? {
                    strip.collectionView.onContextMenu?(index)?.items.first {
                        LibraryContextTarget.command(beforeAfter, in: $0)
                    }
                }
                let retained = contextComparison(at: 5)
                let contextCommand = contextComparison(at: 2)
                if let retained, let dispatch = retained.action {
                    _ = NSApp.sendAction(dispatch, to: retained.target, from: retained)
                    check(!viewer.validateMenuItem(retained) && viewer.comparison == nil,
                          "a replaced right-click menu cannot start comparison on a different photo")
                } else { check(false, "missing retained comparison command") }
                check(contextCommand.map(viewer.validateMenuItem) == true, "thumbnail offers before/after")
                if let contextCommand, let dispatch = contextCommand.action {
                    _ = NSApp.sendAction(dispatch, to: contextCommand.target, from: contextCommand)
                }
                check(viewer.displayedAsset?.id == "2" && viewer.orderedSelectionIDs == ["2", "5"],
                      "current-photo commands follow the context comparison without losing the pair")
                let versions = Array(requests().suffix(2))
                check(versions.map(\.asset) == ["2", "2"] && versions.map(\.version) == [.original, .current],
                      "right-click edited asset uses that asset for both versions")
                guard let overlay = find(EpiczBeforeAfterView.self, in: viewer.view) else { check(false, "missing before/after controls"); return }
                let zoomIn = #selector(ViewerViewController.zoomIn(_:))
                let zoomCommand = NSMenuItem(title: "", action: zoomIn, keyEquivalent: "")
                check(!viewer.validateMenuItem(zoomCommand), "Before/After disables zoom until a rendition loads")
                versions.last?.finish(.image(pixels, final: true))
                window.contentView?.layoutSubtreeIfNeeded()
                check(window.makeFirstResponder(overlay.afterView) && window.firstResponder === overlay.afterView &&
                      overlay.beforeView.currentImage == nil && overlay.afterView.currentImage != nil,
                      "the edited rendition loads and can receive focus while the original is pending")
                check(viewer.validateMenuItem(zoomCommand), "Before/After enables menu zoom on the loaded edited rendition")
                let initialZoom = overlay.afterView.viewState.zoom
                _ = NSApp.sendAction(zoomIn, to: viewer, from: zoomCommand)
                check(overlay.afterView.viewState.zoom > initialZoom, "the Zoom menu magnifies the focused edited rendition")
                check(window.makeFirstResponder(overlay.beforeView), "the pending original can receive focus")
                check(viewer.validateMenuItem(zoomCommand), "Before/After falls back to the loaded rendition when focus has no pixels")
                let editedZoom = overlay.afterView.viewState.zoom
                _ = NSApp.sendAction(zoomIn, to: viewer, from: zoomCommand)
                check(overlay.afterView.viewState.zoom > editedZoom, "the Zoom menu magnifies the loaded fallback rendition")
                window.setContentSize(NSSize(width: 480, height: 360))
                window.contentView?.layoutSubtreeIfNeeded()
                let actualSize = #selector(ViewerViewController.zoomActual(_:))
                let actualSizeCommand = NSMenuItem(title: "", action: actualSize, keyEquivalent: "")
                _ = NSApp.sendAction(actualSize, to: viewer, from: actualSizeCommand)
                check(abs(overlay.afterView.debugImageFrame.width / overlay.afterView.pixelSize.width - 1) < 0.01,
                      "an unloaded original does not cap Actual Size on the edited rendition")
                // Resizing can replace the pending PhotoKit request with one sized for the new viewport.
                let pendingOriginal = requests().last {
                    $0.asset == "2" && $0.version == .original && !source.cancelled.contains($0.token)
                }
                pendingOriginal?.finish(.image(pixels, final: true))
                check(overlay.beforeView.currentImage != nil &&
                      abs(overlay.beforeView.viewState.zoom - overlay.afterView.viewState.zoom) < 0.02,
                      "the late original adopts the zoom of the edited rendition")
                check(window.makeFirstResponder(overlay.afterView) && viewer.comparison?.zoomTarget === overlay.afterView,
                      "zoom follows the edited pane when both renditions are loaded and the edited pane has focus")
                check(window.makeFirstResponder(overlay.beforeView) && viewer.comparison?.zoomTarget === overlay.beforeView,
                      "zoom follows the original pane when focus moves back")
                window.setContentSize(initialSize)
                window.contentView?.layoutSubtreeIfNeeded()
                let title = viewer.titleBar.convert(viewer.titleBar.bounds, to: nil)
                let blank = NSPoint(x: title.midX - 32, y: title.midY)
                let origin = window.frame.origin
                if let hit = viewer.view.superview?.hitTest(blank) as? ZoomableImageView {
                    hit.fit()
                    SystemPhotoLibraryPreviewSelfTest.drag(hit, from: blank, in: window)
                }
                check(window.frame.minX == origin.x + 12, "before/after supports window dragging through unused title space")
                window.setFrameOrigin(origin)
                check(overlay.beforeView.pixelSize == CGSize(width: 8000, height: 6000), "original uses oriented resource dimensions at preview resolution")
                if let slider = find(NSSlider.self, in: overlay) {
                    slider.doubleValue = 0.4
                    _ = slider.sendAction(slider.action, to: slider.target)
                    check(abs(overlay.editedOpacity - 0.4) < 0.001, "opacity slider updates the reveal")
                } else { check(false, "missing opacity slider") }
                if let divider = overlay.subviews.first(where: { $0.accessibilityRole() == .slider }) {
                    check(divider.accessibilityPerformIncrement() && overlay.splitPosition > 0.5, "divider accessibility control moves the split")
                } else { check(false, "missing split control") }
                perform(.beforeAfter)
                perform(.beforeAfter)
                check(requests().suffix(2).map(\.asset) == ["2", "5"] && requests().suffix(2).allSatisfy { $0.version == .current },
                      "two selected finished photos form an ordered before/after pair")
                perform(.beforeAfter)
                strip.collectionView.onClick?(4, [])
                let count = requests().count
                perform(.beforeAfter)
                let unedited = find(EpiczBeforeAfterView.self, in: viewer.view)
                check(unedited?.subviews.compactMap { $0 as? NSTextField }.contains { !$0.stringValue.isEmpty } == true
                      && requests().count == count, "unedited photo explains pairing without redundant requests")
                perform(.beforeAfter)
                strip.collectionView.onClick?(2, [])
                strip.collectionView.onClick?(5, .shift)
                perform(.compare)
                check(viewer.comparison?.renditions.map(\.item.id) == ["2", "3"],
                      "Compare 2 uses the first two assets of a larger selection")
                perform(.compare)
                check(viewer.comparison == nil, "invoking Compare 2 again closes its grid")
                for count in 3...8 {
                    strip.collectionView.onClick?(1, [])
                    strip.collectionView.onClick?(count, .shift)
                    _ = key(KeyCombo(keyCode: 8, mods: .option, chars: "c"))
                    check(viewer.comparison?.renditions.map(\.item.id) == (1...count).map(String.init),
                          "selection shortcut opens exactly \(count) photos without padding")
                    viewer.endComparison(resume: true)
                }
                strip.collectionView.onClick?(1, [])
                strip.collectionView.onClick?(11, .shift)
                let selectedCommand = item(#selector(ViewerViewController.compareSelection(_:)), in: NSApp.mainMenu)
                check(selectedCommand.map(viewer.validateMenuItem) == true && selectedCommand?.title.contains("9") == true,
                      "selection menu reports the capped count")
                check(key(KeyCombo(keyCode: 8, mods: .option, chars: "c")), "selection shortcut routes through Photo menu")
                guard let session = viewer.comparison, let multi = session.grid, multi.panes.count == 9 else {
                    check(false, "eleven selections open nine panes"); return
                }
                check(session.renditions.map(\.item.id) == (1...9).map(String.init), "first nine selected assets in strip order")
                for slot in session.renditions {
                    requests().last { $0.asset == slot.item.id }?.finish(.image(pixels, final: true))
                }
                viewer.zoomActual(nil)
                let reference = multi.panes[0].imageView.viewState
                check(!reference.fit && multi.panes.allSatisfy { abs($0.imageView.viewState.zoom - reference.zoom) < 0.02 },
                      "all nine loaded panes follow zoom")
                for _ in 1..<9 { perform(.comparePane) }
                check(viewer.displayedAsset?.id == "9" && window.firstResponder === multi.panes[8].imageView &&
                      multi.panes[8].debugInfo.hasPrefix("10 / 12"), "Tab updates focus and asset info through the ninth pane")
                for (n, code) in [(2,19), (3,20), (4,21), (5,23), (6,22), (7,26), (8,28), (9,25)] {
                    check(key(KeyCombo(keyCode: UInt16(code), mods: [.control, .command], chars: String(n))), "count shortcut \(n)")
                    viewer.view.layoutSubtreeIfNeeded()
                    check(multi.panes.count == n && multi.panes.filter(\.isActive).count == 1 &&
                          viewer.displayedAsset?.id == "9" && window.firstResponder === multi.panes[1].imageView,
                          "resize to \(n) preserves active asset and responder")
                    for (appearance, size) in [(NSAppearance.Name.darkAqua, NSSize(width: 640, height: 760)), (.aqua, NSSize(width: 1000, height: 520))] {
                        window.appearance = NSAppearance(named: appearance)
                        window.setContentSize(size)
                        viewer.view.layoutSubtreeIfNeeded()
                        let rows = Dictionary(grouping: multi.panes, by: { $0.frame.minY }).sorted { $0.key < $1.key }
                        check(rows.map { $0.value.count } == CompareView.rowDistribution(for: n, size: multi.bounds.size) &&
                              multi.panes.allSatisfy { !$0.frame.isEmpty && multi.bounds.contains($0.frame) },
                              "\(n) panes fit in \(appearance.rawValue)")
                    }
                }
                perform(.compare4)
                check(session.renditions.count == 4 && viewer.displayedAsset?.id == "9", "Shift-C reduces nine to four")
                viewer.endComparison(resume: true)
                strip.collectionView.onClick?(2, [])
                source.mainRequest?.finish(.cloud)
                @MainActor func visibleCancel(in view: NSView) -> NSButton? {
                    if view.isHidden { return nil }
                    if let button = view as? NSButton, button.title == L10n.t("alert.cancel", "取消") { return button }
                    return view.subviews.lazy.compactMap { visibleCancel(in: $0) }.first
                }
                if let button = visibleCancel(in: viewer.view) { press(button) }
                else { check(false, "cloud canvas exposes cancel") }
                let transfers = source.requests.filter(\.network).count
                perform(.beforeAfter)
                perform(.beforeAfter)
                source.mainRequest?.finish(.cloud)
                check(source.requests.filter(\.network).count == transfers, "closing comparison preserves explicit canvas download cancellation")
                perform(.beforeAfter)
                let pending = Array(requests().suffix(2))
                let requestCount = source.requests.count
                if let activeOverlay = find(EpiczBeforeAfterView.self, in: viewer.view),
                   let eventSource = CGEventSource(stateID: .privateState),
                   let cg = CGEvent(scrollWheelEvent2Source: eventSource, units: .line, wheelCount: 1,
                                    wheel1: ZoomableImageView.wheelNavInverted ? 1 : -1, wheel2: 0, wheel3: 0),
                   let wheel = NSEvent(cgEvent: cg) {
                    activeOverlay.afterView.scrollWheel(with: wheel)
                    let newCanvasRequests = source.requests.dropFirst(requestCount).filter { $0.size == PHImageManagerMaximumSize }
                    check(viewer.comparison == nil && viewer.displayedAsset?.id == "3" && newCanvasRequests.map(\.asset) == ["3"],
                          "wheel paging out of Before/After only requests the destination photo")
                    pending.forEach { $0.finish(.image(pixels, final: true)) }
                    check(pending.allSatisfy { source.cancelled.contains($0.token) }
                          && activeOverlay.afterView.currentImage == nil && activeOverlay.beforeView.currentImage == nil
                          && viewer.canvas.currentImage == nil,
                          "wheel paging cancels both Before/After requests and rejects late frames")
                } else { check(false, "missing Before/After wheel fixture") }
                strip.collectionView.onClick?(2, [])
                perform(.beforeAfter)
                let beforeJump = source.requests.count
                if let activeOverlay = find(EpiczBeforeAfterView.self, in: viewer.view) {
                    _ = window.makeFirstResponder(activeOverlay.afterView)
                    perform(.first)
                    let canvasRequests = source.requests.dropFirst(beforeJump).filter { $0.size == PHImageManagerMaximumSize }
                    check(viewer.comparison == nil && viewer.displayedAsset?.id == "0" && canvasRequests.map(\.asset) == ["0"],
                          "jumping out of Before/After only requests the destination photo")
                } else { check(false, "missing Before/After jump fixture") }
                strip.collectionView.onClick?(2, [])
                perform(.beforeAfter)
                let pendingOnRevocation = Array(requests().suffix(2))
                source.permission = .denied
                pendingOnRevocation[1].finish(.image(pixels, final: false))
                check(source.stops == 1 && find(EpiczBeforeAfterView.self, in: viewer.view) == nil && pendingOnRevocation.allSatisfy { source.cancelled.contains($0.token) },
                      "revocation releases both versions before a late image can appear")
            }
        } catch { check(false, String(describing: error)) }
        NSLog("LIBRARYCOMPARE summary checks=%d failures=%d", checks, failures)
        return failures
    }
}
#endif
