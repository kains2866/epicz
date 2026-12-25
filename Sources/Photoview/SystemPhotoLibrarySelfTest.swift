#if DEBUG
import AppKit
import Photos

/// The host runs this on the main thread. No Photos framework or real assets are involved.
@MainActor
enum SystemPhotoLibrarySelfTest {
    private static func waitForMouseButtonsToRelease() {
        let deadline = Date().addingTimeInterval(1)
        while NSEvent.pressedMouseButtons != 0 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func hoverBar(_ zone: ViewerControlVisibility.Zone, in viewer: SystemPhotoLibraryViewController) {
        viewer.view.layoutSubtreeIfNeeded()
        let frame = viewer.canvas.frame
        let y = zone == .top ? frame.maxY - 4 : frame.minY + 8
        viewer.moveBrowsePointer(to: CGPoint(x: frame.midX, y: y), buttons: 0)
    }

    private static func checkTitleChrome(_ photos: SystemPhotoLibraryViewController, window: NSWindow,
                                         check: (Bool, String) -> Void) {
        let folder = ViewerViewController()
        let root = folder.view
        let other = NSWindow(contentRect: photos.view.bounds, styleMask: window.styleMask, backing: .buffered, defer: false)
        other.titlebarAppearsTransparent = true
        other.contentViewController = folder
        defer { other.orderOut(nil) }
        other.setContentSize(photos.view.bounds.size)
        root.layoutSubtreeIfNeeded()
        photos.view.layoutSubtreeIfNeeded()
        let folderHUDs = descendants(root).compactMap { $0 as? NSVisualEffectView }
        var tools = [photos.tools.search, photos.tools.pickFilter, photos.tools.sort, photos.tools.info, photos.tools.pin, photos.tools.share]
        func descendants(_ v: NSView) -> [NSView] { v.subviews.flatMap { [$0] + descendants($0) } }
        var expected = ["guide.context"]
        #if !FLIPIC_PRO
        expected.append("menu.workbench")
        #endif
        for id in expected {
            guard let tool = descendants(photos.tools.corner).compactMap({ $0 as? ToolbarButton }).first(where: { $0.identifier?.rawValue == id }) else {
                check(false, "missing corner control \(id)"); return
            }
            tools.append(tool)
        }
        guard let original = folderHUDs.first(where: { hud in descendants(hud).contains {
            ($0 as? NSButton)?.action == #selector(folder.showSortMenu(_:))
        } }), let chip = folderHUDs.first(where: { $0.identifier?.rawValue == "folder.filenameHUD" }),
              let label = chip.subviews.compactMap({ $0 as? NSTextField }).first else {
            check(false, "folder reference HUDs exist in its native window"); return
        }
        if let folderInfo = descendants(original).compactMap({ $0 as? NSButton }).first(where: { $0.action == #selector(folder.toggleInfoPanel(_:)) }) {
            let saved = Shortcuts.combo(for: .info)
            defer { Shortcuts.set(saved, for: .info) }
            let title = L10n.t("menu.info", "照片信息")
            for binding in [KeyCombo(keyCode: 40, mods: [.option], chars: "k"), nil] {
                Shortcuts.set(binding, for: .info)
                for button in [folderInfo, photos.tools.info] {
                    check(button.accessibilityLabel() == title, "Info accessibility label contains only the localized command name")
                    check(button.toolTip == Shortcuts.tooltip(title, .info), "Info tooltip follows a rebound or cleared shortcut in each viewer")
                }
            }
        } else { check(false, "folder Info button is available for shortcut updates") }
        let corner = descendants(photos.view).compactMap { $0 as? NSVisualEffectView }.first { hud in
            tools.allSatisfy { $0.isDescendant(of: hud) }
        }
        if let corner {
            let frame = corner.convert(corner.bounds, to: photos.view)
            let rtl = root.userInterfaceLayoutDirection == .rightToLeft
            let edge = rtl ? frame.minX : photos.view.bounds.maxX - frame.maxX
            let folderEdge = rtl ? original.frame.minX : root.bounds.maxX - original.frame.maxX
            check(type(of: corner) == type(of: original) && edge == folderEdge && edge == 10
                  && frame.maxY == original.frame.maxY && root.bounds.maxY - frame.maxY == 6
                  && frame.size == original.frame.size && frame.size == NSSize(width: tools.count * 34 + 6, height: 34) && corner.layer?.cornerRadius == 13,
                  "both viewers mount the same corner HUD at the folder position (Photos \(frame), folder \(original.frame), edge \(edge), folder edge \(folderEdge))")
            check(tools.allSatisfy { $0.bounds.size == NSSize(width: 32, height: 28) && $0.contentTintColor == .labelColor },
                  "shared controls use the folder hit areas and inactive tint")
            check(!descendants(corner).contains { ($0 as? NSButton)?.action == #selector(photos.toggleSlideshow(_:)) || $0 is NSProgressIndicator },
                  "Photos slideshow and name-sort progress stay outside the shared corner HUD")
            let starMenu = photos.buildPickFilterMenu()
            let commands = starMenu.items + starMenu.items.flatMap { $0.submenu?.items ?? [] }
            check([#selector(photos.setLibraryRatingMenu(_:)), #selector(photos.toggleFavoriteMenu(_:)),
                   #selector(photos.setPickFilter(_:))].allSatisfy { action in
                      commands.contains { $0.action == action && $0.target === photos }
                  } && starMenu.autoenablesItems, "the star exposes selection-bound native rating, favorite and filter commands")
            for key in ["lib.pick.mark", "menu.tags"] {
                check(!commands.contains { $0.identifier?.rawValue == key }, "Photos omits unsupported \(key)")
            }
        } else { check(false, "Photos mounts the shared corner HUD") }
        let positionHUD = photos.positionHUD
        check(positionHUD.material == photos.filenameHUD.material && positionHUD.blendingMode == photos.filenameHUD.blendingMode
              && positionHUD.frame.height == photos.filenameHUD.frame.height && positionHUD.frame.midY == photos.filenameHUD.frame.midY,
              "the position and filename share a material, height and centerline")
        for button in [photos.tools.info, photos.tools.pin] {
            let inactive = button.image?.tiffRepresentation
            button.performClick(nil)
            check(button.state == .on && button.contentTintColor == .controlAccentColor && button.image?.tiffRepresentation != inactive,
                  "activating \(button.identifier!.rawValue) fills and accents its symbol")
            button.performClick(nil)
            check(button.state == .off && button.contentTintColor == .labelColor && button.image?.tiffRepresentation == inactive,
                  "deactivating \(button.identifier!.rawValue) restores its outline and label tint")
        }
        if let hud = photos.filename.superview as? NSVisualEffectView {
            let text = photos.filename.alignmentRect(forFrame: photos.filename.frame)
            let frame = hud.convert(hud.bounds, to: photos.view)
            check(type(of: hud) == type(of: chip) && hud.material == chip.material && hud.layer?.cornerRadius == 7 && frame.height == 22
                  && text.minX == 8 && hud.bounds.maxX - text.maxX == 8
                  && photos.filename.font == label.font && photos.filename.lineBreakMode == label.lineBreakMode
                  && abs(frame.midY - chip.convert(chip.bounds, to: root).midY) <= 1,
                  "filename HUDs share material, padding, font and centerline (Photos \(frame), text \(text), folder \(chip.frame))")
        } else { check(false, "Photos mounts the folder's filename HUD") }
    }

    private static func checkPagingControls(in fixtures: URL, record: (Bool, String) -> Void) {
        var checks = 0, failures = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result { failures += 1 }
            record(result, description)
        }
        defer { NSLog("LIBRARYPAGING summary %d checks, %d failures", checks, failures) }
        let directory = fixtures.appendingPathComponent("paging-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (0..<3).map { directory.appendingPathComponent("\($0).png") }
        var images: [CGImage] = []
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for (index, file) in files.enumerated() {
                guard let context = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { check(false, "cannot create paging fixture bitmap"); return }
                context.setFillColor(red: CGFloat(index) / 2, green: 0.5, blue: 0.2, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
                guard let image = context.makeImage(),
                      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { check(false, "cannot encode paging fixture bitmap"); return }
                try png.write(to: file)
                images.append(image)
            }
        } catch { check(false, "cannot write paging fixtures: \(error)"); return }

        let defaults = UserDefaults.standard
        let keys = ["toolbarMode", "toolbarHidden", "wrapAround"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let browseShortcuts: [(String, ShortcutAction)] = [
            ("zoomIn", .zoomIn), ("zoomOut", .zoomOut), ("actualSize", .actualSize),
            ("slideshow", .slideshow), ("strip", .filmstrip), ("export", .exportAs),
        ]
        let savedShortcuts = ([ShortcutAction.prev, .next] + browseShortcuts.map(\.1)).map { ($0, Shortcuts.combo(for: $0)) }
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            for (action, shortcut) in savedShortcuts { Shortcuts.set(shortcut, for: action) }
        }
        ViewerViewController.toolbarMode = .edges
        ViewerViewController.wrapAround = false
        let folder = ViewerViewController()
        final class PagingLibrary: FakeLibrary {
            var contentChecks = 0
            override func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool {
                if operation == .content { contentChecks += 1 }
                return super.canPerform(operation, on: items)
            }
            override func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
                completion("\(item.id).png")
            }
        }
        let source = PagingLibrary()
        let photos = SystemPhotoLibraryViewController(source: source, details: SystemPhotoLibraryToolsSelfTest.Details())
        func place(_ viewer: NSViewController) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                                  styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.contentViewController = viewer
            window.setContentSize(NSSize(width: 640, height: 420))
            viewer.view.updateTrackingAreas()
            return window
        }
        let folderWindow = place(folder), photosWindow = place(photos)
        defer { photos.stop(); photosWindow.orderOut(nil); folderWindow.orderOut(nil) }
        folder.open(url: files[0])
        func arrows(in root: NSView) -> [NSButton] {
            if let button = root as? NSButton, let action = button.action,
               [#selector(folder.navigateBackward(_:)), #selector(folder.navigateForward(_:))].contains(action) {
                return [button]
            }
            return root.subviews.flatMap(arrows)
        }
        let folderArrows = arrows(in: folder.view), photosArrows = arrows(in: photos.view)
        guard folderArrows.count == 2, photosArrows.count == 2 else {
            check(false, "both viewers mount two paging buttons (folder \(folderArrows.count), Photos \(photosArrows.count))")
            return
        }
        func unavailable(_ buttons: [NSButton]) -> Bool {
            buttons.allSatisfy { $0.isHiddenOrHasHiddenAncestor && !$0.isEnabled }
        }
        check(unavailable(photosArrows), "paging buttons are hidden and disabled before a Photos snapshot arrives")
        source.loads.last?.finish([], FakeAssets(count: 3, size: CGSize(width: 24, height: 16)))
        func finishPhoto() {
            guard let request = source.mainRequest, let index = Int(request.asset) else { return }
            request.finish(.image(images[index], final: true))
        }
        finishPhoto()
        for (size, theme) in [(NSSize(width: 640, height: 420), NSAppearance.Name.aqua),
                              (NSSize(width: 1280, height: 860), NSAppearance.Name.darkAqua)] {
            for window in [folderWindow, photosWindow] {
                window.appearance = NSAppearance(named: theme)
                window.setContentSize(size)
                window.contentView?.layoutSubtreeIfNeeded()
            }
            for (index, pair) in zip(folderArrows, photosArrows).enumerated() {
                let (folderButton, photosButton) = pair
                let frame = folderButton.convert(folderButton.bounds, to: folder.view)
                check(frame == photosButton.convert(photosButton.bounds, to: photos.view) &&
                      frame.size == NSSize(width: 44, height: 56) && frame.midY == folder.view.bounds.midY &&
                      (index == 0 ? frame.minX == 12 : folder.view.bounds.maxX - frame.maxX == 12),
                      "both paging buttons match the folder edge, centerline and 44 × 56 hit area at \(size)")
                check(folderButton.layer?.cornerRadius == 11 && photosButton.layer?.cornerRadius == 11 &&
                      folderButton.image?.tiffRepresentation == photosButton.image?.tiffRepresentation,
                      "each paging button uses the same glyph and rounded hit area")
            }
        }
        for (index, action) in [ShortcutAction.prev, .next].enumerated() {
            let base = index == 0 ? L10n.t("tip.prev", "上一张（←）") : L10n.t("tip.next", "下一张（→）")
            Shortcuts.set(KeyCombo(keyCode: index == 0 ? 43 : 47, mods: [.option], chars: index == 0 ? "," : "."), for: action)
            for button in [folderArrows[index], photosArrows[index]] {
                check(button.toolTip == Shortcuts.tooltip(base, action), "paging tooltip follows a changed shortcut in both viewers")
                check(button.accessibilityLabel() == action.title, "paging accessibility name is the localized command")
            }
            Shortcuts.set(nil, for: action)
            check([folderArrows[index], photosArrows[index]].allSatisfy { $0.toolTip == Shortcuts.tooltip(base, action) },
                  "clearing a paging shortcut removes its key hint in both viewers")
        }

        func descendants(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + descendants($0) } }
        func hasVisibleText(_ text: String) -> Bool {
            descendants(photos.view).contains {
                ($0 as? NSTextField)?.stringValue == text && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        let browseButtons = descendants(photos.view).compactMap { $0 as? NSButton }
        for (id, action) in browseShortcuts {
            guard let button = browseButtons.first(where: { $0.identifier?.rawValue == "photoLibrary.browse.\(id)" }),
                  let title = button.accessibilityLabel() else { check(false, "missing Photos browse button \(id)"); continue }
            let binding = KeyCombo(keyCode: 40, mods: [.option], chars: "k")
            Shortcuts.set(binding, for: action)
            check(button.toolTip == L10n.f("tip.format", "%1$@（%2$@）", title, binding.display),
                  "Photos \(id) displays its new binding and keeps the complete title")
            Shortcuts.set(nil, for: action)
            check(button.toolTip == title && button.accessibilityLabel() == title,
                  "clearing Photos \(id) removes the key hint and preserves its accessibility name")
        }

        func move(_ viewer: NSViewController, to point: CGPoint) {
            waitForMouseButtonsToRelease()
            let root = viewer.view
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: root.convert(point, to: nil), modifierFlags: [],
                                                 timestamp: 0, windowNumber: root.window?.windowNumber ?? 0,
                                                 context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { return }
            guard let responder = root.trackingAreas.first(where: { $0.options.contains(.mouseMoved) })?.owner as? NSResponder
            else { check(false, "viewer has no mouse-movement tracking owner"); return }
            responder.mouseMoved(with: event)
        }
        func moveBoth(x: CGFloat, y: CGFloat? = nil) {
            for viewer in [folder, photos] as [NSViewController] {
                move(viewer, to: CGPoint(x: x, y: y ?? viewer.view.bounds.midY))
            }
        }
        func visible(_ buttons: [NSButton]) -> [Bool] {
            buttons.map { !$0.isHiddenOrHasHiddenAncestor && ($0.superview?.alphaValue ?? 0) > 0.99 }
        }
        func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
        func waitForAnimation(_ ready: () -> Bool) {
            let deadline = Date().addingTimeInterval(1)
            while !ready() && Date() < deadline { wait(0.01) }
        }
        func checkVisible(_ expected: [Bool], _ description: String, afterAnimation: Bool = false) {
            if afterAnimation { waitForAnimation { visible(folderArrows) == expected && visible(photosArrows) == expected } }
            let folderState = visible(folderArrows), photosState = visible(photosArrows)
            check(folderState == expected && photosState == expected, "\(description) (folder \(folderState), Photos \(photosState))")
        }
        func hitTest(_ button: NSButton, in viewer: NSViewController) -> Bool {
            let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: viewer.view.superview)
            return viewer.view.hitTest(point) === button
        }
        let width = photos.view.bounds.width
        let browseBar = photos.canvas.superview?.subviews.compactMap { $0 as? ViewerActionBar }.first
        func barStates() -> (folder: [Bool], photos: [Bool]) {
            func shown(_ view: NSView?) -> Bool {
                guard let view else { return false }
                return !view.isHiddenOrHasHiddenAncestor && view.alphaValue > 0.99
            }
            let top = folder.zoneViewsForTest(.top)
            let folderState = [shown(top.first), shown(top.last), shown(folder.zoneViewsForTest(.bottom).first)]
            let photosState = [shown(photos.tools), shown(photos.titleMetadata) && shown(photos.filenameHUD), shown(browseBar)]
            return (folderState, photosState)
        }
        func checkBars(_ expected: [Bool], _ description: String, afterAnimation: Bool = false) {
            if afterAnimation {
                waitForAnimation {
                    let state = barStates()
                    return state.folder == expected && state.photos == expected
                }
            }
            let state = barStates()
            check(state.folder == expected && state.photos == expected,
                  "\(description) (folder \(state.folder), Photos \(state.photos))")
        }
        checkVisible([false, false], "loading a photo leaves paging arrows hidden in both viewers")
        checkBars([false, false, false], "loading a photo leaves top and bottom controls hidden")
        moveBoth(x: width / 2)
        checkBars([false, false, false], "the center does not reveal bars in edges mode")
        moveBoth(x: width / 2, y: photos.canvas.frame.minY + 100)
        checkBars([false, false, true], "the bottom edge only reveals photo actions", afterAnimation: true)
        check(photos.strip.isHidden == false, "the docked filmstrip remains independent of photo actions")
        moveBoth(x: 4, y: photos.view.bounds.maxY - 4)
        wait(1.5)
        checkBars([true, true, false], "the top edge reveals only the title and corner buttons after departure")
        checkVisible([false, false], "top corner belongs to the top zone in both viewers")
        moveBoth(x: 4)
        checkVisible([true, false], "edges mode only reveals the approached arrow", afterAnimation: true)
        check(hitTest(folderArrows[0], in: folder) && hitTest(photosArrows[0], in: photos),
              "left paging buttons receive clicks above the two canvases")
        photosArrows[0].performClick(nil)
        folderArrows[0].performClick(nil)
        check(photos.displayedAsset?.id == "0" && folder.folder.current?.url == files[0], "previous at the first photo stops at the boundary")
        let first = L10n.t("msg.atFirst", "已是第一张")
        check(hasVisibleText(first), "the edge button shows the first-photo hint")
        photos.show(.cloud)
        photos.strip.onWheelNavigate?(-1)
        let downloadTitle = L10n.t("photoLibrary.download", "下载以查看")
        if let download = browseButtons.first(where: { $0.title == downloadTitle }) {
            photos.view.layoutSubtreeIfNeeded()
            check(hasVisibleText(first) && hasVisibleText(L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")) &&
                  !download.isHiddenOrHasHiddenAncestor && hitTest(download, in: photos),
                  "wheel boundary feedback leaves the cloud notice and download hit target available")
            download.performClick(nil)
            check(source.mainRequest?.network == true && photos.status == .downloading(0),
                  "the download action still starts a cloud request while feedback is visible")
            finishPhoto()
        } else { check(false, "the cloud notice keeps its download action after paging") }
        moveBoth(x: width - 4)
        wait(1.5)
        checkVisible([false, true], "crossing to the opposite edge reveals only that arrow after the departure delay")
        photosArrows[1].performClick(nil)
        folderArrows[1].performClick(nil)
        check(photos.displayedAsset?.id == "1" && folder.folder.current?.url == files[1], "next button advances both viewers")
        finishPhoto()
        photosArrows[1].performClick(nil)
        folderArrows[1].performClick(nil)
        check(photos.displayedAsset?.id == "2" && folder.folder.current?.url == files[2], "next button reaches the last photo")
        photos.canvas.onNavigate?(1)
        let last = L10n.t("msg.atLast", "已是最后一张")
        check(hasVisibleText(last), "canvas navigation shows the last-photo hint")
        ViewerViewController.wrapAround = true
        photosArrows[1].performClick(nil)
        folderArrows[1].performClick(nil)
        check(photos.displayedAsset?.id == "0" && folder.folder.current?.url == files[0] && !hasVisibleText(last),
              "next wraps from the last photo and clears its boundary hint when enabled")
        finishPhoto()
        moveBoth(x: 34)
        wait(3.2)
        checkVisible([true, false], "holding the pointer over the left button keeps it visible past the idle delay")
        photosArrows[0].performClick(nil)
        folderArrows[0].performClick(nil)
        check(photos.displayedAsset?.id == "2" && folder.folder.current?.url == files[2], "previous wraps from the first photo when enabled")
        finishPhoto()
        ViewerViewController.toolbarMode = .mouseMove
        moveBoth(x: width / 2)
        checkVisible([true, true], "mouseMove mode shows both paging buttons from the canvas center", afterAnimation: true)
        checkBars([true, true, true], "mouseMove mode reveals both bars from the canvas center", afterAnimation: true)
        let toolbarAction = #selector(ViewerViewController.toggleToolbar(_:))
        let toolbarMenu = NSMenuItem(title: "", action: toolbarAction, keyEquivalent: "")
        func menusMatch(_ state: NSControl.StateValue) -> Bool {
            let photosMatch = photos.validateMenuItem(toolbarMenu) && toolbarMenu.state == state
            let folderMatch = folder.validateMenuItem(toolbarMenu) && toolbarMenu.state == state
            return photosMatch && folderMatch
        }
        check(menusMatch(.on), "both View menus are checked while the global mode is mouseMove")
        check(NSApp.sendAction(toolbarAction, to: photos, from: toolbarMenu) && ViewerViewController.toolbarMode == .never && menusMatch(.off),
              "the Photos View menu disables the global toolbar and unchecks both menus")
        checkBars([false, true, false], "the Photos command immediately hides ordinary buttons in both open windows and preserves the titles")
        check(hitTest(photos.albums, in: photos), "the top zone keeps the populated album picker clickable in never mode")
        check(NSApp.sendAction(toolbarAction, to: folder, from: toolbarMenu) && ViewerViewController.toolbarMode == .edges && menusMatch(.on),
              "the folder View menu restores edges mode and checks both menus")
        checkBars([true, true, true], "the folder command restores currently revealed ordinary controls in both windows")
        _ = NSApp.sendAction(toolbarAction, to: photos, from: toolbarMenu)
        wait(3.5)
        checkVisible([false, false], "mouseMove mode hides both buttons after the idle delay")
        checkBars([false, false, false], "both bars time out after idle motion")
        moveBoth(x: width / 2, y: photos.canvas.frame.minY + 100)
        wait(0.2)
        checkBars([false, false, false], "never mode leaves the photo action bar hidden at the bottom edge")
        moveBoth(x: 4, y: photos.view.bounds.maxY - 4)
        checkBars([false, true, false], "never mode reveals the title at the top edge", afterAnimation: true)
        moveBoth(x: width - 4)
        checkVisible([false, true], "never mode keeps the side-edge arrow behavior", afterAnimation: true)
        photos.strip.collectionView.onClick?(0, [])
        photos.strip.collectionView.onClick?(2, .command)
        photosArrows[1].performClick(nil)
        let pickedPosition: (Int) -> String = { L10n.f("msg.pickedPos", "选中的第 %1$d / %2$d 张", $0, 2) }
        check(photos.displayedAsset?.id == "0" && photos.orderedSelectionIDs == ["0", "2"] && hasVisibleText(pickedPosition(1)),
              "paging wraps within the selection and reports its first position")
        ViewerViewController.wrapAround = false
        photos.canvas.onNavigate?(-1)
        check(hasVisibleText(L10n.t("msg.atFirstPicked", "已是选中的第一张")), "selection stops at its first photo")
        photos.strip.onWheelNavigate?(1)
        check(photos.displayedAsset?.id == "2" && hasVisibleText(pickedPosition(2)),
              "filmstrip wheel skips the unselected photo and reports its second selected position")
        photos.canvas.onNavigate?(1)
        check(hasVisibleText(L10n.t("msg.atLastPicked", "已是选中的最后一张")), "selection stops at its last photo")
        photos.strip.collectionView.onClick?(0, [])
        finishPhoto()
        func checkBlocked(_ description: String) {
            let previous = photos.displayedAsset?.id
            move(photos, to: CGPoint(x: width - 4, y: photos.view.bounds.midY))
            _ = photosArrows[1].sendAction(photosArrows[1].action, to: photosArrows[1].target)
            check(unavailable(photosArrows) && photos.displayedAsset?.id == previous, description)
        }
        func checkPeekControls() {
            let mode = ViewerViewController.toolbarMode
            ViewerViewController.toolbarMode = .mouseMove
            defer { ViewerViewController.toolbarMode = mode }
            let infoItem = NSMenuItem(title: "", action: #selector(photos.toggleInfoPanel(_:)), keyEquivalent: "")
            let searchItem = NSMenuItem(title: "", action: #selector(photos.showLibraryPhotoSearch(_:)), keyEquivalent: "")
            source.contentChecks = 0
            photos.updateBrowseBar()
            check(source.contentChecks == 1, "one browse bar refresh checks editing access once (\(source.contentChecks))")
            let stripItem = NSMenuItem(title: "", action: #selector(photos.toggleFilmstrip(_:)), keyEquivalent: "")
            let stripButton = browseButtons.first { $0.identifier?.rawValue == "photoLibrary.browse.strip" }
            check(photos.tools.info.isEnabled && photos.validateMenuItem(infoItem), "Info is available before a temporary preview")
            photos.canvas.enterPeek()
            check(photos.isPeeking, "paging fixture opens temporary preview")
            checkBlocked("temporary preview hides and disables the paging buttons")
            check(!photos.tools.info.isEnabled && !photos.validateMenuItem(infoItem),
                  "entering temporary preview disables the Info button and menu item")
            check(!photos.tools.search.isEnabled && !photos.validateMenuItem(searchItem), "temporary preview disables Search")
            check(stripButton?.isEnabled == false && !photos.validateMenuItem(stripItem),
                  "entering temporary preview disables the filmstrip button and menu item")

            photos.canvas.onNavigate?(1)
            finishPhoto()
            check(photos.displayedAsset?.id == "1" && !photos.tools.info.isEnabled, "Info stays disabled when paging in temporary preview")
            photos.canvas.onNavigate?(-1)
            finishPhoto()
            check(photos.displayedAsset?.id == "0" && !photos.tools.info.isEnabled, "Info stays disabled after paging back in temporary preview")
            photos.canvas.endPeek()
            move(photos, to: CGPoint(x: photos.view.bounds.midX, y: photos.view.bounds.maxY - 4))
            check(!photos.tools.info.isHiddenOrHasHiddenAncestor && photos.tools.info.isEnabled && photos.validateMenuItem(infoItem),
                  "ending temporary preview after paging restores the visible Info button and menu item")
            check(stripButton?.isEnabled == true && photos.validateMenuItem(stripItem),
                  "ending temporary preview restores the filmstrip button and menu item")
            check(photos.tools.search.isEnabled && photos.validateMenuItem(searchItem), "ending temporary preview restores Search")
        }
        do { try SystemPhotoLibraryHostSelfTest.withKeyWindow(photosWindow, check: checkPeekControls) }
        catch { check(false, "cannot focus the paging fixture for temporary preview: \(error)") }
        // Folder information panel: a read that finishes after the panel was hidden cannot refill it,
        // even when the same photo is shown again before the read completes.
        do {
            let reader = folder.loadPanelInfo
            defer { folder.loadPanelInfo = reader }
            var reads: [ExifReader.PanelCompletion] = []
            folder.loadPanelInfo = { _, finish in
                reads.append(finish)
                return {}
            }
            if !folder.exifPanel.isHidden { folder.toggleInfoPanel(nil) }
            for order in [[0, 1], [1, 0]] {
                reads.removeAll()
                folder.toggleInfoPanel(nil)
                folder.toggleInfoPanel(nil)
                folder.toggleInfoPanel(nil)
                guard reads.count == 2 else { check(false, "reopening Info starts a new read"); break }
                for index in order {
                    var info = PhotoInfo()
                    info.title = index == 0 ? "Stale" : "Fresh"
                    reads[index](info, [])
                    check(!folder.exifPanel.debugText.contains("Stale"), "a closed panel's read cannot refill Info")
                }
                check(folder.exifPanel.debugText.contains("Fresh"), "the reopened panel accepts its own read")
                folder.toggleInfoPanel(nil)
            }
        }
        photos.toggleSlideshow(nil)
        check(photos.slideshow.active, "paging fixture starts a slideshow")
        checkBlocked("slideshow keeps control of pointer motion and disables browse paging buttons")
        photos.stopSlideshow()
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(photosWindow) {
                let mode = ViewerViewController.toolbarMode
                ViewerViewController.toolbarMode = .mouseMove
                defer { ViewerViewController.toolbarMode = mode }
                let geometry: [(String, Selector)] = [
                    ("rotateLeft", #selector(photos.rotateCCW(_:))),
                    ("rotateRight", #selector(photos.rotateCW(_:))),
                    ("crop", #selector(photos.straighten(_:))),
                ]
                @MainActor func checkGeometry(enabled: Bool) {
                    hoverBar(.bottom, in: photos)
                    for (id, action) in geometry {
                        let button = browseButtons.first { $0.identifier?.rawValue == "photoLibrary.browse.\(id)" }
                        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
                        check(button?.isHiddenOrHasHiddenAncestor == false && button?.isEnabled == enabled
                              && photos.validateMenuItem(item) == enabled,
                              "\(id) button and menu reflect content edit access for photo \(photos.displayedAsset?.id ?? "nil")")
                    }
                }
                checkGeometry(enabled: true)
                source.readOnly[.content] = ["1"]
                photos.canvas.onNavigate?(1)
                finishPhoto()
                checkGeometry(enabled: false)
                photos.canvas.onNavigate?(-1)
                finishPhoto()
                checkGeometry(enabled: true)
                source.readOnly[.content] = nil

                photos.toggleCompare(nil)
                check(photos.comparison != nil, "paging fixture opens comparison")
                checkBlocked("comparison owns navigation while the browse paging buttons are disabled")
                for (_, action) in geometry {
                    let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
                    check(!photos.validateMenuItem(item), "comparison disables the \(action) menu item")
                }
                photos.endComparison(resume: true)
            }
        } catch { check(false, "cannot focus the paging fixture for comparison: \(error)") }
        source.changed?()
        source.loads.last?.finish([], FakeAssets(count: 0))
        check(unavailable(photosArrows), "empty Photos snapshot hides and disables both paging buttons")
        photos.view.layoutSubtreeIfNeeded()
        check(hitTest(photos.albums, in: photos), "the empty album picker remains clickable in never mode")
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(photosWindow) {
                photos.showLibraryPhotoSearch(nil)
                move(photos, to: CGPoint(x: width / 2, y: photos.canvas.frame.midY))
                wait(1.5)
                @MainActor func searchField(in view: NSView) -> NSSearchField? {
                    (view as? NSSearchField) ?? view.subviews.lazy.compactMap { searchField(in: $0) }.first
                }
                let field = searchField(in: photos.view)
                check(photos.searchIsMounted && field?.isHiddenOrHasHiddenAncestor == false && field?.currentEditor() === photosWindow.firstResponder &&
                      photos.tools.info.isHiddenOrHasHiddenAncestor, "never mode keeps mounted search focused and ordinary corner buttons hidden")
                photos.searchController.close()
            }
        } catch { check(false, "cannot focus the paging fixture for search: \(error)") }
        source.permission = .denied
        source.changed?()
        check(unavailable(photosArrows) && photos.stopped, "losing Photos access disables paging controls and stops the source")
    }

    /// The canvas request slot must cancel an ID that arrives after its own completion already ended the generation.
    private static func checkCanvasRequestSlot(check: (Bool, String) -> Void) {
        let slot = LibraryCanvasRequest()
        let first = slot.cancel()
        check(first == nil && slot.generation == 1, "a fresh slot has nothing to cancel and starts its first generation")

        // PhotoKit delivers the completion before `request` returns the ID.
        slot.finish(slot.generation)
        check(!slot.accept(41, for: 1) && slot.token == nil, "an ID arriving after its completion is handed back for cancellation")
        check(slot.isCurrent(2), "finishing a generation advances it")

        // The usual order: the ID arrives first, then a later cancel returns it.
        check(slot.accept(42, for: 2) && slot.token == 42, "an ID for the current generation is kept")
        let second = slot.cancel()
        check(second == 42 && slot.token == nil && !slot.isCurrent(2), "cancelling returns the in-flight ID and ends the generation")

        // A completion from an older generation cannot finish the current one.
        slot.finish(2)
        check(slot.isCurrent(3), "a stale completion leaves the current generation alone")
        check(slot.accept(43, for: 3), "the current generation still accepts its ID")
    }

    private static func checkInfoDocking(check: (Bool, String) -> Void) {
        let defaults = UserDefaults.standard
        let settings = ["infoPanelDocked", "toolbarMode", "toolbarHidden"]
        let savedSettings = settings.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in savedSettings { defaults.set(value, forKey: key) } }
        defaults.removeObject(forKey: "infoPanelDocked")
        ViewerViewController.toolbarMode = .edges
        let source = FakeLibrary()
        let details = SystemPhotoLibraryToolsSelfTest.Details()
        let viewer = SystemPhotoLibraryViewController(source: source, details: details)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
            if let match = view as? T, matches(match) { return match }
            for child in view.subviews {
                if let match = find(type, in: child, where: matches) { return match }
            }
            return nil
        }
        func frame(_ child: NSView) -> NSRect { child.convert(child.bounds, to: root) }
        func resize(_ width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 520))
            root.layoutSubtreeIfNeeded()
        }
        func setDocking(_ enabled: Bool) {
            ViewerViewController.infoPanelDocked = enabled
            SettingsWindowController.notify(.infoDock)
            root.layoutSubtreeIfNeeded()
        }
        func near(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool { abs(lhs - rhs) < 1 }
        let rtl = root.userInterfaceLayoutDirection == .rightToLeft
        func distanceFromTrailingEdge(_ child: NSView) -> CGFloat {
            rtl ? frame(child).minX - root.bounds.minX : root.bounds.maxX - frame(child).maxX
        }

        source.loads.last?.finish([], FakeAssets(count: 2))
        resize(900)
        check(near(frame(viewer.canvas).width, 900), "closed Info leaves the full canvas")
        let request = source.mainRequest
        let pixels = CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        guard let request, let pixels else { check(false, "missing Info docking image fixture"); return }
        request.finish(.image(pixels, final: false))
        viewer.canvas.zoom(toFitMultiple: 2)
        viewer.canvas.debugPan(dx: -50, dy: -40)
        let scale = viewer.canvas.displayedScale
        let viewport = viewer.canvas.viewState
        viewer.toggleInfoPanel(nil)
        root.layoutSubtreeIfNeeded()
        guard let panel = find(InfoPanelView.self, in: root), let bar = find(ViewerActionBar.self, in: root) else {
            check(false, "missing native Info panel or browse bar"); return
        }
        func checkDocked(_ width: CGFloat, _ scenario: String) {
            check(panel.docked && !panel.isHidden && near(distanceFromTrailingEdge(panel), 0)
                  && near(frame(viewer.canvas).width, width - InfoPanelView.width)
                  && !frame(viewer.canvas).insetBy(dx: 0.5, dy: 0).intersects(frame(panel)),
                  "\(scenario) (window \(root.bounds.width), canvas \(frame(viewer.canvas)), panel \(frame(panel)), docked \(panel.docked))")
        }
        checkDocked(900, "default Info docks and releases exactly its width from the canvas")
        check(near(frame(panel).maxY, root.bounds.maxY) && near(frame(panel).minY, frame(viewer.strip).maxY),
              "ordinary wide browsing docks flush with the top, trailing edge and filmstrip")
        hoverBar(.top, in: viewer)
        root.layoutSubtreeIfNeeded()
        let info = viewer.tools.info
        let infoPoint = info.convert(NSPoint(x: info.bounds.midX, y: info.bounds.midY), to: root.superview)
        check(root.hitTest(infoPoint) === info, "the title Info button remains clickable over a docked panel")

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            resize(640)
            check(!panel.docked && !panel.isHidden && distanceFromTrailingEdge(panel) > 0
                  && near(frame(viewer.canvas).width, 640), "narrow Info floats over the full canvas in \(appearance.rawValue) "
                  + "(window \(root.bounds.width), canvas \(frame(viewer.canvas)), panel \(frame(panel)), docked \(panel.docked))")
            resize(660)
            checkDocked(660, "Info re-docks at the folder's minimum canvas width in \(appearance.rawValue)")
            hoverBar(.bottom, in: viewer)
            root.layoutSubtreeIfNeeded()
            check(!bar.isHidden && root.bounds.contains(frame(bar)) && !frame(panel).intersects(frame(bar)),
                  "the browse bar stays in the window and clears Info at the docking threshold")
        }
        resize(900)
        setDocking(false)
        check(!panel.docked && !panel.isHidden && near(frame(viewer.canvas).width, 900), "changing the setting immediately floats open Info")
        setDocking(true)
        checkDocked(900, "changing the setting immediately re-docks open Info")
        let resizedViewport = viewer.canvas.viewState
        check(!resizedViewport.fit && abs(viewer.canvas.displayedScale - scale) < 0.01
              && abs(resizedViewport.center.x - viewport.center.x) < 0.01 && abs(resizedViewport.center.y - viewport.center.y) < 0.01,
              "docking and fallback preserve the pixel scale and off-center zoom (\(viewport.center) → \(resizedViewport.center))")
        check(source.mainRequest?.token == request.token && details.info.count == 1,
              "layout changes reuse the pending pixel and metadata requests")
        let previous = details.info.last
        viewer.toggleInfoPanel(nil)
        viewer.toggleInfoPanel(nil)
        previous?.finish(nil)
        details.info.last?.finish(LibraryPhotoDetails(filename: "Fresh.jpg", pixelSize: .zero, captureDate: nil, modificationDate: nil))
        check(details.cancelledInfo.contains(0) && panel.debugText.contains("Fresh.jpg"),
              "a cancelled Photos callback cannot consume the reopened panel's request")

        resize(660)
        viewer.showLibraryPhotoSearch(nil)
        root.layoutSubtreeIfNeeded()
        if let search = find(EpiczPhotoSearchBar.self, in: root) {
            check(!panel.docked && frame(panel).maxY < frame(search).minY && frame(viewer.canvas).contains(frame(search)),
                  "floating search keeps its full canvas for gestures and leaves Info below it")
            resize(1500)
            checkDocked(1500, "Info docks when search moves inline in a wide window")
            check(frame(panel).maxY < frame(search).minY, "wide inline search also clears the Info panel")
            resize(660)
        } else { check(false, "missing mounted Photos search bar") }
        viewer.searchController.close()
        root.layoutSubtreeIfNeeded()
        checkDocked(660, "closing floating search restores the shared dock preference")
        request.finish(.cloud)
        if let cancel = find(NSButton.self, in: root, where: { !$0.isHiddenOrHasHiddenAncestor && $0.title == L10n.t("alert.cancel", "取消") }),
           let download = source.mainRequest, download.network {
            for (width, docked) in [(900.0, true), (640.0, false)] {
                resize(width)
                let point = cancel.convert(NSPoint(x: cancel.bounds.midX, y: cancel.bounds.midY), to: root.superview)
                check(panel.docked == docked && frame(viewer.canvas).contains(frame(cancel)) && !frame(panel).intersects(frame(cancel))
                      && root.hitTest(point)?.isDescendant(of: cancel) == true, "cloud action is clickable with \(docked ? "docked" : "floating") Info")
            }
            cancel.performClick(nil)
            check(source.cancelled.contains(download.token), "the visible cloud action still cancels the correct transfer")
        } else { check(false, "missing active cloud action with Info open") }
        viewer.toggleInfoPanel(nil)
        resize(900)
        check(panel.isHidden && !panel.docked && near(frame(viewer.canvas).width, 900), "hiding Info restores the full canvas")
    }

    private static func checkDateGroups(record: (Bool, String) -> Void) {
        var checks = 0
        var failures = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result { failures += 1 }
            record(result, description)
        }
        let calendar = Calendar(identifier: .gregorian)
        let day0 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 3))!
        let day1 = calendar.date(byAdding: .day, value: -1, to: day0)!
        let assets = FakeAssets(count: 5, captureDates: [day0, day0, day1, nil, nil],
                                modificationDates: [day1, day1, day0, nil, day0])
        let capture = LibraryDateGrouping.groups(in: assets, sort: LibrarySortOrder(key: .captureDate), calendar: calendar)
        check(capture.map(\.indices) == [[0, 1], [2], [3, 4]],
              "capture-date groups follow the current snapshot order and keep missing dates contiguous")
        check(capture.last?.title == L10n.t("photoLibrary.unknownDate", "未知日期"),
              "missing capture dates expose an accessible unknown-date group")
        let modified = LibraryDateGrouping.groups(in: assets, sort: LibrarySortOrder(key: .modificationDate), calendar: calendar)
        check(modified.map(\.indices) == [[0, 1], [2, 4], [3]],
              "modification-date groups use modification metadata")
        let reversed = LibraryDateGrouping.groups(in: assets, sort: LibrarySortOrder(key: .captureDate, reversed: true), calendar: calendar)
        check(reversed.map(\.indices) == capture.map(\.indices),
              "reverse sort keeps the PhotoKit snapshot's already-oriented group order")
        let filtered = LibrarySearchFilter([assets.item(at: 2), assets.item(at: 0), assets.item(at: 3)])
        let searchGroups = filtered.dateGroups(for: LibrarySortOrder(key: .captureDate))
        check(searchGroups.map(\.indices) == [[0], [1], [2]] &&
              LibraryDateGrouping.group(containing: 1, in: searchGroups) == 1,
              "search results build groups in their filtered snapshot order")
        check(checks == 5 && failures == 0, "date grouping regression suite completed")
    }

    static func run(in fixtures: URL) -> Int32 {
        var failures: Int32 = 0
        func check(_ result: Bool, _ description: String) {
            if !result {
                failures += 1
                NSLog("LIBRARYTEST FAIL %@", description)
            }
        }

        checkDateGroups(record: check)
        checkPagingControls(in: fixtures, record: check)
        checkInfoDocking(check: check)
        checkCanvasRequestSlot(check: check)

        final class FilenameLibrary: FakeLibrary {
            var filenameRequests: [(String, (String?) -> Void)] = []
            override func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
                filenameRequests.append((item.id, completion))
            }
        }
        final class EscapeTestWindow: NSWindow {
            var closeRequests = 0

            override func performClose(_ sender: Any?) { closeRequests += 1 }
        }
        let source = FilenameLibrary()
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "showFileName")
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: SystemPhotoLibraryToolsSelfTest.Details(), preferences: preferences)
        check(viewer.responds(to: #selector(ViewerViewController.switchRawJPEGMember(_:))),
              "Photos viewer receives the active window's RAW/JPEG command")
        let window = EscapeTestWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                                      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let root = viewer.view
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            for child in view.subviews {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        check(source.loads.count == 1 && source.loads.first?.album == nil, "opens All Photos")
        guard let strip = find(FilmstripView.self, in: root),
              let canvas = find(ZoomableImageView.self, in: root),
              let menu = find(NSPopUpButton.self, in: root) else {
            NSLog("LIBRARYTEST FAIL missing canvas, album menu or filmstrip")
            return failures + 1
        }
        func toolButtons(in view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { toolButtons(in: $0) }
        }
        hoverBar(.top, in: viewer)
        for key in ["menu.info", "menu.share", "menu.sort", "menu.pin"] {
            let matches = toolButtons(in: root).filter { $0.identifier?.rawValue == key }
            check(matches.count == 1 && matches.first?.isHiddenOrHasHiddenAncestor == false,
                  "library toolbar exposes \(key)")
            check(matches.first?.accessibilityLabel()?.isEmpty == false, "toolbar supplies an accessibility label for \(key)")
        }
        let albums = [LibraryAlbum(id: "a", title: "Trip"), LibraryAlbum(id: "b", title: "Trip")]
        source.loads.last?.finish(albums, FakeAssets(count: 20))
        root.layoutSubtreeIfNeeded()
        let albumFrame = menu.superview!.convert(menu.alignmentRect(forFrame: menu.frame), to: nil)
        if let zoom = window.standardWindowButton(.zoomButton) {
            let light = zoom.convert(zoom.bounds, to: nil)
            let gap = root.userInterfaceLayoutDirection == .rightToLeft ? light.minX - albumFrame.maxX : albumFrame.minX - light.maxX
            check(abs(gap - 12) <= 1 && abs(albumFrame.midY - light.midY) <= 1,
                  "album menu follows the actual traffic lights on their centerline")
        } else { check(false, "missing native traffic lights") }
        let name = "Estuary at sunset – the long original filename from the camera.JPG"
        func filenameLabel(_ view: NSView) -> NSTextField? {
            if view.identifier?.rawValue == "library.filename" { return view as? NSTextField }
            return view.subviews.lazy.compactMap(filenameLabel).first
        }
        let filename = filenameLabel(root)
        source.filenameRequests.last?.1(name)
        check(filename?.stringValue == name && filename?.toolTip == name && filename?.lineBreakMode == .byTruncatingMiddle,
              "the current filename has a full tooltip and truncates in the middle")
        checkTitleChrome(viewer, window: window, check: check)
        strip.restoreViewport(strip.debugMaxScrollX, for: 0)
        let offset = strip.contentView.bounds.minX
        check(offset > 1 && viewer.displayedAsset?.id == "0", "the filmstrip fixture is scrolled away from its selection")
        viewer.toggleFilmstrip(nil)
        check(strip.isHidden, "toggle hides the filmstrip")
        viewer.toggleFilmstrip(nil)
        check(!strip.isHidden && abs(strip.contentView.bounds.minX - offset) < 1,
              "showing the filmstrip preserves its viewport without centering the selection")
        strip.scrollTo(index: 0)
        source.supportsNativeRatings = true
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                let ratings = viewer.buildPickFilterMenu().items.compactMap(\.submenu).first { menu in
                    menu.items.contains { $0.action == #selector(viewer.setLibraryRatingMenu(_:)) }
                }
                ratings?.update()
                if let ratings, let index = ratings.items.firstIndex(where: { $0.tag == 4 && $0.isEnabled }) {
                    ratings.performActionForItem(at: index)
                    check(source.ratingWrites.last?.rating == 4 && source.ratingWrites.last?.ids == ["0"],
                          "the star menu rates the selected asset through a provider supporting native writes")
                } else { check(false, "the star enables native ratings in the current Photos window") }
            }
        } catch { check(false, "the star menu test could not focus the Photos fixture") }
        source.supportsNativeRatings = false
        preferences.set(false, forKey: "showFileName")
        SettingsWindowController.notify(.fileName)
        check(filename?.isHiddenOrHasHiddenAncestor == true, "changing Show Filename hides the title immediately")
        preferences.set(true, forKey: "showFileName")
        SettingsWindowController.notify(.fileName)
        let earlierName = source.filenameRequests.last?.1
        let requestsBeforePaging = source.filenameRequests.count
        for _ in 0..<12 { viewer.navigateForward(nil) }
        check(source.filenameRequests.count == requestsBeforePaging && source.mainRequest?.asset == "12",
              "rapid paging issues foreground pixel requests without enqueuing superseded title lookups")
        earlierName?(name)
        check(filename?.isHidden == true && source.filenameRequests.count == requestsBeforePaging + 1 && source.filenameRequests.last?.0 == "12",
              "only the latest title is requested when the outstanding lookup completes")
        source.filenameRequests.last?.1("next.JPG")
        hoverBar(.top, in: viewer)
        check(filename?.stringValue == "next.JPG" && filename?.isHiddenOrHasHiddenAncestor == false,
              "an older filename callback cannot replace the newly displayed asset")
        let clip = LibraryImageItem(id: "clip", pixelSize: CGSize(width: 1920, height: 1080), modificationDate: nil,
                                    media: .video(duration: 2))
        source.changed?()
        source.loads.last?.finish(albums, LibrarySearchFilter([clip]))
        let clipName = LibraryPhotoFilename.original(in: [(.pairedVideo, "Live.mov"), (.video, "Estuary.mov")], mediaType: .video)
        source.filenameRequests.last?.1(clipName)
        check(source.filenameRequests.last?.0 == clip.id && filename?.stringValue == "Estuary.mov",
              "video title uses the original movie resource")
        source.changed?()
        let large = FakeAssets(count: 10_000)
        source.loads.last?.finish(albums, large)
        viewer.goFirst(nil)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 640, height: 420))
            root.layoutSubtreeIfNeeded()
            check(!canvas.bounds.isEmpty && !strip.bounds.isEmpty && root.bounds.contains(menu.convert(menu.bounds, to: root)),
                  "controls fit minimum window in " + appearance.rawValue)
        }
        check(strip.collectionView.numberOfItems(inSection: 0) == large.count, "large snapshot")
        check(!source.requests.isEmpty && source.requests.count < 100 && large.reads < 100,
              "bounded first screen")
        check(source.requests.allSatisfy { !$0.network }, "all requests start local")
        guard let first = source.mainRequest, let pixel = CGContext(
            data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )?.makeImage() else { return failures + 1 }
        let cv = strip.collectionView
        if let visible = cv.visibleItems().compactMap({ $0 as? FilmstripItem }).first {
            let id = String(visible.itemIndex)
            visible.setThumbnail(pixel)
            source.changedThumbnailIDs = ["9999"]
            source.changed?()
            check(visible.thumbnailImage != nil && cv.numberOfItems(inSection: 0) == 10_000,
                  "an offscreen edit keeps visible thumbnails during validation")
            let before = source.requests.count
            source.loads.last?.finish(albums, FakeAssets(count: 10_000))
            check(visible.thumbnailImage != nil && !source.requests.dropFirst(before).contains { $0.size.width == FilmstripView.thumbPixel },
                  "unchanged visible thumbnails survive refresh without new requests")
            source.changedThumbnailIDs = [id]
            source.changed?()
            let edited = source.requests.count
            source.loads.last?.finish(albums, FakeAssets(count: 10_000))
            let editedRequests = source.requests.dropFirst(edited).filter { $0.size.width == FilmstripView.thumbPixel }
            check(editedRequests.map(\.asset) == [id] && visible.thumbnailImage != nil,
                  "only the edited visible thumbnail is requested again")
            editedRequests.first?.finish(.failure)
            check(visible.thumbnailImage == nil, "a failed replacement cannot leave stale pixels")
            visible.setThumbnail(pixel)
            source.changedThumbnailIDs = nil
            source.changed?()
            check(cv.numberOfItems(inSection: 0) == 0, "unconfirmed access clears the filmstrip immediately")
            source.loads.last?.finish(albums, FakeAssets(count: 10_000))
            root.layoutSubtreeIfNeeded()
        } else { check(false, "missing visible thumbnail for background refresh") }
        func click(_ index: Int, _ modifiers: NSEvent.ModifierFlags, betweenEvents: () -> Void = {}) {
            let path = IndexPath(item: index, section: 0)
            guard let frame = cv.collectionViewLayout?.layoutAttributesForItem(at: path)?.frame else {
                check(false, "missing thumbnail layout")
                return
            }
            let point = cv.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return }
                if type == .leftMouseDown { cv.mouseDown(with: event); betweenEvents() } else { cv.mouseUp(with: event) }
            }
        }
        click(1, .command)
        check(cv.selectionIndexPaths.map(\.item).sorted() == [0, 1], "Command-click adds the clicked asset to the existing selection")
        click(3, .shift)
        check(cv.selectionIndexPaths.map(\.item).sorted() == [1, 2, 3], "Shift-click extends from the command-click anchor")
        func context(_ index: Int) -> NSMenu? {
            let path = IndexPath(item: index, section: 0)
            guard let frame = cv.collectionViewLayout?.layoutAttributesForItem(at: path)?.frame,
                  let event = NSEvent.mouseEvent(with: .rightMouseDown,
                    location: cv.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return nil }
            return cv.menu(for: event)
        }
        click(5, [.shift, .command])
        viewer.navigateBackward(nil)
        check(viewer.orderedSelectionIDs == ["1", "2", "3", "4", "5"] && viewer.displayedAsset?.id == "4",
              "paging within an additive range preserves its selected IDs")
        canvas.onEscape?()
        check(viewer.orderedSelectionIDs == ["4"], "Escape collapses the range to the displayed asset")
        click(1, [])
        click(3, .shift)
        let beforeContext = source.mainRequest?.token
        click(2, []) {
            let frame = cv.collectionViewLayout!.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))!.frame
            let point = cv.convert(CGPoint(x: frame.midX + 12, y: frame.midY), to: nil)
            if let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
                cv.mouseDragged(with: drag)
            }
        }
        check(viewer.orderedSelectionIDs == ["1", "2", "3"], "dragging an existing selection preserves it on release")
        let menuInside = context(2)
        check(menuInside != nil && cv.selectionIndexPaths.map(\.item).sorted() == [1, 2, 3]
            && source.mainRequest?.token == beforeContext, "inside right-click preserves the selection and rendition request")
        click(2, []) {
            source.changed?()
            source.loads.last?.finish(albums, FakeAssets(count: 10_000, offset: 1))
        }
        check(viewer.orderedSelectionIDs == ["1", "2", "3"], "a refresh cancels the deferred plain click on an old position")
        source.changed?()
        source.loads.last?.finish(albums, large)
        check(context(4) != nil && cv.selectionIndexPaths.map(\.item) == [4] && source.mainRequest?.asset == "4",
              "outside right-click selects and displays only its target")
        click(2, .command)
        click(2, .command)
        check(cv.selectionIndexPaths.map(\.item) == [4] && source.mainRequest?.asset == "4", "toggling off the display picks a survivor")
        click(5, .shift)
        check(cv.selectionIndexPaths.map(\.item).sorted() == [2, 3, 4, 5], "range uses the last toggle anchor")
        cv.onBlankClick?()
        check(cv.selectionIndexPaths.map(\.item) == [5], "blank click collapses the group to the displayed photo")
        strip.scrollTo(index: 100)
        let scrolled = strip.debugScrollX
        cv.onBlankClick?()
        check(strip.debugScrollX == scrolled, "blank click preserves the scroll position with a single selection")
        check(large.reads < 150 && source.requests.allSatisfy { !$0.network },
               "ordinary selection keeps the large snapshot lazy and local (reads=\(large.reads), requests=\(source.requests.count), network=\(source.requests.filter(\.network).count))")
        let readsBeforeValidation = large.reads
        let slideAction = #selector(viewer.toggleSlideshow(_:))
        let slideshowCommand = NSMenuItem(title: "", action: slideAction, keyEquivalent: "")
        check(viewer.validateMenuItem(slideshowCommand) && viewer.validateMenuItem(slideshowCommand)
              && large.reads == readsBeforeValidation, "slideshow validation reuses the current snapshot's photo count check")
        strip.collectionView.onClick?(20, [])
        guard let selected = source.mainRequest else { return failures + 1 }
        check(selected.asset == "20" && source.cancelled.contains(first.token), "select and cancel old request")
        check(window.firstResponder === canvas, "filmstrip click restores canvas focus")
        let thumbnailMenu = strip.collectionView.onContextMenu?(20)
        let actions = [#selector(viewer.copyFileNames(_:)), #selector(viewer.copyImage(_:)),
                       #selector(viewer.exportAs(_:)), #selector(viewer.showExportPresets(_:)), #selector(viewer.shareCurrent(_:)), #selector(viewer.toggleLUTPanel(_:)), #selector(viewer.exportOriginalResources(_:)),
                       #selector(viewer.toggleHistogram(_:)), #selector(viewer.toggleClipping(_:)), #selector(viewer.toggleFocusPeaking(_:)), #selector(viewer.toggleAFPoint(_:)),
                       #selector(viewer.revealInFinder(_:)), #selector(viewer.openInEditor(_:)), #selector(viewer.setWallpaper(_:)),
                       #selector(viewer.toggleCompare(_:)), #selector(viewer.toggleCompare4(_:)), #selector(viewer.toggleBeforeAfter(_:))]
            + (TextRecognition.isAvailable ? [#selector(viewer.copyAllText(_:))] : [])
        check(strip.collectionView.dragURLs == nil && strip.collectionView.prepareDrag != nil,
               "library filmstrip prepares file promises for dragging")
        func checkContextMenu(_ menu: NSMenu?, expectedActions: [Selector], surface: String) {
            guard let items = menu?.items, let displayed = viewer.displayedAsset else {
                check(false, "\(surface) exposes a menu for the displayed photo")
                return
            }
            let leaves = items.filter { !$0.isSeparatorItem && $0.submenu == nil }
            let unavailable = leaves.filter { $0.action == nil }
            check(unavailable.isEmpty, "\(surface) omits unsupported culling commands")
            let commands = leaves.filter { $0.action != nil }
            let submenus = items.compactMap(\.submenu)
            let origins = commands.compactMap { $0.representedObject as? LibraryContextTarget }
            let direct = commands.filter { !($0.representedObject is LibraryContextTarget) }
            check(origins.count == expectedActions.count && Set(origins.map(\.action)) == Set(expectedActions),
                  "\(surface) exposes each library command once")
            check(origins.allSatisfy { $0.viewer === viewer && $0.asset == displayed } && commands.allSatisfy { command in
                command.target === viewer && (!(command.representedObject is LibraryContextTarget)
                    || (command.action == #selector(viewer.performLibraryContextCommand(_:)) && viewer.acceptsContext(command)))
            }, "\(surface) routes commands to the library viewer and displayed revision")
            let favoriteScope = direct.first?.representedObject as? LibraryBatchScope
            check(direct.count == 1 && direct.first?.action == #selector(viewer.toggleFavoriteMenu(_:))
                  && favoriteScope?.viewer === viewer && favoriteScope?.items == [displayed],
                  "\(surface) exposes one favorite command bound to its selection")
            check(submenus.count == 3 && submenus.compactMap { $0 as? LibraryOpenWithMenu }.first?.asset == displayed,
                  "\(surface) exposes three submenus with Open With bound to the displayed revision")
        }
        checkContextMenu(thumbnailMenu, expectedActions: actions, surface: "filmstrip")
        checkContextMenu(canvas.menu, expectedActions: actions + [slideAction], surface: "canvas")
        first.finish(.image(pixel, final: true))
        check(canvas.pixelSize == .zero, "late old image ignored")
        selected.finish(.image(pixel, final: false))
        check(canvas.pixelSize.width > 0, "degraded local rendition shown")
        let cell = FilmstripItem()
        _ = cell.view
        let path = IndexPath(item: 20, section: 0)
        cell.itemIndex = path.item
        let collection = strip.collectionView
        collection.delegate?.collectionView?(collection, willDisplay: cell, forRepresentedObjectAt: path)
        let thumbnail = source.requests.last
        thumbnail?.finish(.image(pixel, final: false))
        check(thumbnail?.network == false && cell.thumbnailImage != nil, "visible cell receives local preview")
        collection.delegate?.collectionView?(collection, didEndDisplaying: cell, forRepresentedObjectAt: path)
        check(cell.thumbnailImage == nil, "offscreen cell releases its pixels")
        cell.prepareForReuse()
        thumbnail?.finish(.image(pixel, final: true))
        check(thumbnail.map { source.cancelled.contains($0.token) } == true && cell.thumbnailImage == nil,
              "offscreen request is cancelled and cannot populate a recycled cell")
        func button(in view: NSView, matching matches: (NSButton) -> Bool) -> NSButton? {
            if view.isHidden { return nil }
            if let button = view as? NSButton, matches(button) { return button }
            for child in view.subviews {
                if let button = button(in: child, matching: matches) { return button }
            }
            return nil
        }
        func press(_ key: String, _ fallback: String) {
            let title = L10n.t(key, fallback)
            guard let button = button(in: root, matching: { $0.title == title }) else {
                check(false, "missing button \(key)")
                return
            }
            _ = button.sendAction(button.action, to: button.target)
        }
        hoverBar(.bottom, in: viewer)
        let edit = button(in: root) { $0.identifier?.rawValue == "photoLibrary.browse.edit" }
        check(edit?.isEnabled == true && edit?.target === viewer && edit?.action == #selector(viewer.beginEdit)
              && edit?.accessibilityLabel() == L10n.t("menu.edit", "编辑"), "selected photo offers accessible in-app Edit")
        selected.finish(.cloud)
        guard let download = source.mainRequest else { return failures + 1 }
        check(download.network && download.asset == selected.asset && download.size == PHImageManagerMaximumSize && selected.size == download.size &&
              source.requests.filter(\.network).count == 1, "cloud selection automatically requests one rendition")
        check(canvas.isShowingDraft && canvas.pixelSize.width > 0, "download retains the local preview")
        selected.finish(.cloud)
        check(source.mainRequest?.token == download.token, "duplicate cloud callbacks cannot restart the download")
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 25, offset: 5))
        check(source.mainRequest?.token == download.token && !source.cancelled.contains(download.token),
              "reordering preserves the automatic download for the same asset")
        download.progress(0.4)
        func hasText(_ view: NSView, _ text: String) -> Bool {
            if view.isHidden { return false }
            return (view as? NSTextField)?.stringValue == text || view.subviews.contains { hasText($0, text) }
        }
        check(hasText(root, L10n.f("photoLibrary.downloading", "正在下载… %d%%", 40)), "download progress is visible")
        download.progress(0.999)
        download.progress(0.5)
        check(hasText(root, L10n.f("photoLibrary.downloading", "正在下载… %d%%", 99)),
              "still download progress neither rounds up to completion nor moves backward")
        press("alert.cancel", "取消")
        check(source.cancelled.contains(download.token), "cancel cloud request")
        check(canvas.isShowingDraft && canvas.pixelSize.width > 0, "cancel keeps the local preview")
        download.finish(.image(pixel, final: true))
        func refreshAfterPause(_ date: Date? = nil) {
            source.changed?()
            source.loads.last?.finish(albums, FakeAssets(count: 25, modificationDate: date))
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            source.loads.last?.finish(albums, FakeAssets(count: 25, modificationDate: date))
            source.mainRequest?.finish(.image(pixel, final: false))
            source.mainRequest?.finish(.cloud)
        }
        refreshAfterPause()
        check(source.requests.filter(\.network).count == 1 && canvas.isShowingDraft,
              "refresh and reactivation preserve cancellation")
        let updated = Date(timeIntervalSinceReferenceDate: 0)
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 25, modificationDate: updated))
        check(canvas.pixelSize == .zero, "changed rendition clears the old pixels before receiving a new preview")
        source.mainRequest?.finish(.cloud)
        check(source.requests.filter(\.network).count == 1, "a changed modification date respects cancellation")
        press("photoLibrary.download", "下载以查看")
        source.mainRequest?.finish(.failure)
        check(hasText(root, L10n.t("clip.err.network", "下载没有完成，请检查网络后重试")), "an interrupted still download shows connection guidance")
        refreshAfterPause(updated)
        check(source.requests.filter(\.network).count == 2, "refresh and reactivation preserve failure")
        press("photoLibrary.retry", "重试")
        check(source.mainRequest?.network == true && source.requests.filter(\.network).count == 3, "retry download")
        let beforeEdit = source.mainRequest
        let editDate = Date(timeIntervalSinceReferenceDate: 1)
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 25, modificationDate: editDate))
        guard let edited = source.mainRequest else { return failures + 1 }
        check(!edited.network && edited.token != beforeEdit?.token &&
              beforeEdit.map { source.cancelled.contains($0.token) } == true,
              "a same-size edit replaces the previous download")
        beforeEdit?.finish(.image(pixel, final: true))
        edited.finish(.cloud)
        source.mainRequest?.progress(0.5)
        check(hasText(root, L10n.f("photoLibrary.downloading", "正在下载… %d%%", 50)),
              "the previous rendition cannot finish the replacement download")
        let downloading = source.mainRequest
        let savedEscCloses = ViewerViewController.escCloses
        ViewerViewController.escCloses = true
        canvas.onEscape?()
        ViewerViewController.escCloses = savedEscCloses
        check(downloading.map { source.cancelled.contains($0.token) } == true && window.closeRequests == 0,
              "Escape cancels a saved-rendition download before requesting window close")
        if button(in: root, matching: { $0.title == L10n.t("photoLibrary.download", "下载以查看") }) != nil {
            press("photoLibrary.download", "下载以查看")
        }

        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 25, size: CGSize(width: 1600, height: 2400),
                                                   modificationDate: editDate))
        check(source.mainRequest?.network == false && source.mainRequest?.token != edited.token,
              "changed dimensions restart local-first loading")
        source.mainRequest?.finish(.image(pixel, final: true))
        edited.finish(.image(pixel, final: true))
        check(canvas.pixelSize == CGSize(width: 1600, height: 2400), "edited dimensions survive a late download")

        viewer.navigateForward(nil)
        viewer.navigateBackward(nil)
        let revisited = source.mainRequest
        check(revisited?.asset == selected.asset && revisited?.network == false, "revisiting starts locally")
        revisited?.finish(.cloud)
        let departing = source.mainRequest
        viewer.navigateForward(nil)
        departing?.progress(0.9)
        departing?.finish(.image(pixel, final: true))
        check(departing?.network == true && departing.map { source.cancelled.contains($0.token) } == true &&
              canvas.pixelSize == .zero, "navigation cancels an automatic download and drops late callbacks")
        viewer.navigateBackward(nil)
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 30, offset: 10))
        check(source.mainRequest?.asset == "20", "refresh preserves identity after reorder")
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 3, offset: 100))
        check(source.mainRequest?.asset == "102", "removal selects nearest surviving index")

        func choose(_ index: Int) {
            guard let popup = menu.menu, popup.items.indices.contains(index), let item = popup.item(at: index) else {
                check(false, "missing album \(index)")
                return
            }
            popup.update()
            check(item.isEnabled, "AppKit keeps album \(index) enabled when opening the popup")
            popup.performActionForItem(at: index)
        }
        choose(1)
        let outdated = source.loads.last
        choose(2)
        check(outdated?.album == "a" && source.loads.last?.album == "b", "same-name albums use distinct IDs")
        source.loads.last?.finish(albums, FakeAssets(count: 0))
        outdated?.finish(albums, large)
        check(filename?.isHiddenOrHasHiddenAncestor == true && filename?.toolTip == nil, "empty album clears filename and tooltip")
        check(canvas.pixelSize == .zero && strip.collectionView.numberOfItems(inSection: 0) == 0,
              "empty album stays empty after late load")
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 4, offset: 100))
        strip.collectionView.onClick?(2, [])
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) { cv.selectAll(nil) }
        } catch { check(false, "could not activate the album fixture") }
        check(cv.selectionIndexPaths.map(\.item).sorted() == [0, 1, 2, 3] && source.mainRequest?.asset == "102",
              "select all stays within the active album and preserves the display")
        choose(0)
        check(source.loads.last?.album == nil && menu.indexOfSelectedItem == 0, "the popup returns to All Photos")
        source.loads.last?.finish(albums, FakeAssets(count: 8, offset: 99))
        choose(2)
        source.loads.last?.finish(albums, FakeAssets(count: 4, offset: 100))
        strip.collectionView.onClick?(2, [])
        check(source.mainRequest?.asset == "102", "the third album photo is selected before album removal")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([], FakeAssets(count: 0))
        check(source.loads.last?.album == nil, "deleted album falls back to All Photos")
        source.loads.last?.finish([], FakeAssets(count: 8, offset: 99))
        check(source.mainRequest?.asset == "102", "deleted album restores accessible ID in All Photos")
        source.changed?()
        source.loads.last?.finish(albums, FakeAssets(count: 5))
        viewer.goFirst(nil)
        source.mainRequest?.finish(.image(pixel, final: true))

        root.layoutSubtreeIfNeeded()
        let fitted = source.mainRequest
        window.setContentSize(NSSize(width: 850, height: 600))
        root.layoutSubtreeIfNeeded()
        check(fitted?.size == PHImageManagerMaximumSize, "the first canvas request loads the full current rendition")
        check(fitted?.token == source.mainRequest?.token, "resizing reuses the full rendition")
        let nativeSelection: Set<IndexPath> = [IndexPath(item: 2, section: 0)]
        strip.collectionView.selectionIndexPaths = nativeSelection
        strip.collectionView.delegate?.collectionView?(strip.collectionView, didSelectItemsAt: nativeSelection)
        check(source.mainRequest?.asset == "2", "keyboard or accessibility selection updates the canvas")
        let added = IndexPath(item: 3, section: 0)
        cv.selectionIndexPaths.insert(added)
        cv.delegate?.collectionView?(cv, didSelectItemsAt: [added])
        check(viewer.orderedSelectionIDs == ["2", "3"], "native additive selection reaches the asset selection model")
        cv.selectionIndexPaths.remove(added)
        cv.delegate?.collectionView?(cv, didDeselectItemsAt: [added])
        check(viewer.orderedSelectionIDs == ["2"] && viewer.displayedAsset?.id == "2", "native deselection chooses a surviving display")
        click(1, .shift)
        check(viewer.orderedSelectionIDs == ["1", "2", "3"], "Shift-click uses the last native toggle anchor")
        viewer.goFirst(nil)
        source.mainRequest?.finish(.image(pixel, final: true))
        let networkCount = source.requests.filter(\.network).count
        let fitRequest = source.mainRequest
        viewer.zoomActual(nil)
        check(source.requests.filter(\.network).count == networkCount, "local final never requests the network")
        let actual = canvas.viewState
        viewer.zoomIn(nil)
        check(!actual.fit && canvas.viewState.zoom > actual.zoom, "zoom menu actions use the canvas")
        viewer.zoomOut(nil)
        viewer.zoomFit(nil)
        check(canvas.viewState.fit, "fit menu restores fit")
        check(source.mainRequest?.token == fitRequest?.token, "all zoom levels reuse the full rendition")
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                                         charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) {
            let savedEscCloses = ViewerViewController.escCloses
            defer { ViewerViewController.escCloses = savedEscCloses }
            func pressEscape() {
                window.makeFirstResponder(canvas)
                window.sendEvent(escape)
            }
            ViewerViewController.escCloses = false
            viewer.zoomActual(nil)
            viewer.toggleInfoPanel(nil)
            pressEscape()
            check(viewer.tools.info.state == .off && !canvas.isFit && window.closeRequests == 0,
                  "Escape hides Info before changing the viewport")
            pressEscape()
            pressEscape()
            check(canvas.isFit && window.closeRequests == 0, "windowed Escape fits the photo with Esc to close off")
            ViewerViewController.escCloses = true
            viewer.zoomActual(nil)
            pressEscape()
            check(canvas.isFit && window.closeRequests == 0, "Escape fits before closing the window")
            pressEscape()
            check(window.closeRequests == 1, "Escape requests the native close of the gallery window when already fitted")

            viewer.toggleInfoPanel(nil)
            check(find(InfoPanelView.self, in: root)?.isHidden == false, "Info is visible before changing albums")
            choose(2)
            source.loads.last?.finish(albums, FakeAssets(count: 0))
            check(source.loads.last?.album == "b" && viewer.displayedAsset == nil &&
                  find(InfoPanelView.self, in: root)?.isHidden == true, "switching to an empty album hides Info")
            let before = window.closeRequests
            pressEscape()
            pressEscape()
            check(window.closeRequests == before + 2, "hidden Info does not swallow Escape in an empty album")
            choose(0)
            source.loads.last?.finish(albums, FakeAssets(count: 5))
            if viewer.tools.info.state == .on { viewer.toggleInfoPanel(nil) }
        } else { check(false, "could not create an Escape key event") }
        viewer.navigateForward(nil)
        viewer.navigateBackward(nil)
        check(source.mainRequest?.asset == "0", "menu navigation returns to first asset")
        viewer.goFirst(nil)
        if let combo = Shortcuts.combo(for: .next), let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: combo.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: combo.chars,
            charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode
        ) {
            window.makeFirstResponder(canvas)
            window.sendEvent(event)
            check(source.mainRequest?.asset == "1", "configured next binding routes to the library")
        }
        viewer.goLast(nil)
        canvas.onMouseWheelNavigate?(1)
        check(source.mainRequest?.asset == (ViewerViewController.wrapAround ? "0" : "4"), "wheel honors wrap preference")
        viewer.goLast(nil)
        source.mainRequest?.finish(.image(pixel, final: false))
        let previousPhoto = source.mainRequest
        let previousLoads = source.loads.count
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        previousPhoto?.finish(.image(pixel, final: true))
        check(previousPhoto.map { source.cancelled.contains($0.token) } == true, "foreground cancels the old scope request")
        check(source.loads.count == previousLoads + 1 && canvas.pixelSize == .zero &&
              strip.collectionView.numberOfItems(inSection: 0) == 0, "foreground clears old access scope before reloading")
        source.loads.last?.finish([], FakeAssets(count: 3, offset: 3))
        check(source.mainRequest?.asset == "4", "foreground restores the still-accessible ID")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([], FakeAssets(count: 2, offset: 30))
        check(source.mainRequest?.asset == "31", "narrower access falls back to nearest authorized photo")
        var opened = 0
        viewer.onOpen = { opened += 1 }
        viewer.openFolderPanel(nil)
        check(opened == 1, "open routes to owning host")
        let closeAction = #selector(ViewerViewController.closePhotosOrWindow(_:))
        check(viewer.responds(to: closeAction), "library owns the File Close menu action")
        var closed = 0
        viewer.onClose = { closed += 1 }
        let closeItem = NSMenuItem(title: "", action: closeAction, keyEquivalent: "w")
        check(viewer.validateMenuItem(closeItem) && closeItem.title == L10n.t("menu.closePhotos", "关闭照片"),
              "library close menu describes returning from photos")
        check(NSApp.sendAction(closeAction, to: viewer, from: closeItem) && closed == 1 && opened == 1,
              "File Close calls the owning host once")
        var loss: [LibraryPermission] = []
        viewer.onAccessLost = { loss.append($0) }
        cell.itemIndex = 0
        let revokedPath = IndexPath(item: 0, section: 0)
        collection.delegate?.collectionView?(collection, willDisplay: cell, forRepresentedObjectAt: revokedPath)
        let revokedThumbnail = source.requests.last
        source.permission = .restricted
        revokedThumbnail?.finish(.image(pixel, final: true))
        check(cell.thumbnailImage == nil, "revoked thumbnail cannot paint before foreground recheck")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.mainRequest?.finish(.image(pixel, final: true))
        check(loss == [.restricted] && source.stops == 1, "foreground revocation stops once")
        check(canvas.pixelSize == .zero && strip.collectionView.numberOfItems(inSection: 0) == 0,
              "revocation clears canvas and strip")
        check(source.authorizations == 0, "browsing never prompts")
        let sortItems = viewer.buildSortMenu().items.filter { $0.action == #selector(viewer.setSortKey(_:)) }
        check(sortItems.map(\.tag) == [-1, SortKey.captureDate.rawValue, SortKey.modified.rawValue, SortKey.name.rawValue]
                  && sortItems.allSatisfy { !$0.title.isEmpty },
              "sort menu offers library order, capture date, modification date and name once each")
        check(source.requests.filter { $0.size.width == FilmstripView.thumbPixel }.allSatisfy { !$0.network },
              "filmstrip requests stay local throughout navigation")
        viewer.stop()
        check(source.stops == 1, "stop is idempotent")
        failures += SystemPhotoLibraryLUTSelfTest.run()
        failures += SystemPhotoLibraryCompareSelfTest.run()
        failures += SystemPhotoLibraryToolsSelfTest.run()
        failures += LibrarySelectionBatchSelfTest.run()
        failures += SystemPhotoLibrarySortProgressSelfTest.run()
        failures += SystemPhotoLibraryEditSelfTest.run()
        failures += SystemPhotoLibraryPreviewSelfTest.run()
        failures += SystemPhotoLibraryPairSelfTest.run(in: fixtures)
        failures += SystemPhotoLibraryLiveSelfTest.run(in: fixtures)
        NSLog("LIBRARYTEST summary failures=%d", failures)
        return failures
    }
}

final class FakeAssets: LibraryAssets {
    var photoCount: Int { count }
    var cleanupHistory: CleanupHistory?
    let count: Int
    let offset: Int
    private(set) var reads = 0
    let size: CGSize
    let modificationDate: Date?
    let captureDates: [Date?]?
    let modificationDates: [Date?]?
    let liveIDs: Set<String>
    init(count: Int, offset: Int = 0, size: CGSize = CGSize(width: 2400, height: 1600),
         modificationDate: Date? = nil, liveIDs: Set<String> = [], captureDates: [Date?]? = nil,
         modificationDates: [Date?]? = nil) {
        self.count = count
        self.offset = offset
        self.size = size
        self.modificationDate = modificationDate
        self.captureDates = captureDates
        self.modificationDates = modificationDates
        self.liveIDs = liveIDs
    }
    func item(at index: Int) -> LibraryImageItem {
        precondition((0..<count).contains(index))
        reads += 1
        let id = String(index + offset)
        let captureDate = captureDates.flatMap { $0.indices.contains(index) ? $0[index] : nil }
        let modifiedDate = modificationDates.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? modificationDate
        return LibraryImageItem(id: id, pixelSize: size, modificationDate: modifiedDate,
                                isLivePhoto: liveIDs.contains(id), captureDate: captureDate)
    }
    func index(of id: String) -> Int? {
        guard let n = Int(id), (0..<count).contains(n - offset) else { return nil }
        return n - offset
    }

    func dateGroups(for sort: LibrarySortOrder) -> [LibraryDateGroup] {
        LibraryDateGrouping.groups(count: count, sort: sort) { index in
            if sort.key == .modificationDate {
                return modificationDates.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? modificationDate
            }
            return captureDates.flatMap { $0.indices.contains(index) ? $0[index] : nil }
        }
    }
}

class FakeLibrary: SystemLibraryProviding, LibraryPairSource, LibraryLivePhotoProviding {
    var liveEditingAccess: LiveEditingAccess?
    var changedThumbnailIDs: Set<String>?
    var pairAccess: LibraryOriginalAccess?
    struct LiveRequest {
        let token: Int32
        let asset: String
        let network: Bool
        let progress: (Double) -> Void
        let finish: (LibraryLivePhotoResult) -> Void
    }
    var liveRequests: [LiveRequest] = []

    func requestLivePhoto(_ item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryLivePhotoResult) -> Void) -> Int32 {
        let token = -Int32(liveRequests.count + 1)
        liveRequests.append(LiveRequest(token: token, asset: item.id, network: network, progress: progress, finish: completion))
        return token
    }
    struct Request {
        let token: Int32
        let asset: String
        let size: CGSize
        let version: PHImageRequestOptionsVersion
        let network: Bool
        let progress: (Double) -> Void
        let finish: (LibraryImageResult) -> Void
    }

    var permission = LibraryPermission.allowed
    var hasLimitedAccess = false
    var deletionProvider: LibraryDeletionProviding?
    var loads: [(album: String?, sort: LibrarySortOrder, finish: ([LibraryAlbum], LibraryAssets) -> Void)] = []
    var requests: [Request] = []
    var mainRequest: Request? { requests.last { $0.size.width != FilmstripView.thumbPixel } }
    var changed: (() -> Void)?
    var cancelled: Set<Int32> = []
    var stops = 0
    var authorizations = 0
    var staleAssetIDs = Set<String>()
    var libraryIdentifier = "system"
    var supportsNativeRatings = false
    var nativeRatings: [String: Int] = [:]
    var favorites = Set<String>()
    var ratingWrites: [(rating: Int, ids: [String])] = []
    var favoriteWrites: [(favorite: Bool, ids: [String])] = []
    var failAllWrites = false
    var recordedWriteFailures = false
    func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed && !staleAssetIDs.contains(item.id) }
    private(set) var loadInvalidations = 0
    func invalidateLoadCache() { loadInvalidations += 1 }
    var galleryValidator: ((LibraryImageItem, @escaping (Bool) -> Void) -> DispatchWorkItem?)?
    func validateGalleryItem(_ item: LibraryImageItem, completion: @escaping (Bool) -> Void) -> DispatchWorkItem? {
        if let galleryValidator { return galleryValidator(item, completion) }
        completion(isCurrent(item))
        return nil
    }

    func authorize(_ completion: @escaping (LibraryPermission) -> Void) { authorizations += 1 }
    func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        load(albumID: albumID, sort: LibrarySortOrder(), completion: completion)
    }
    func load(albumID: String?, sort: LibrarySortOrder, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
        loads.append((albumID, sort, completion))
    }
    func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                 resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                 completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
        let token = Int32(requests.count + 1)
        requests.append(Request(token: token, asset: item.id, size: size, version: version, network: network,
                                progress: progress, finish: { completion($0, version == .original ? CGSize(width: 6000, height: 8000) : nil) }))
        return token
    }
    func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) { completion(nil) }
    func cancel(_ request: Int32) { cancelled.insert(request) }
    func observe(_ changed: @escaping (Set<String>?) -> Void) { self.changed = { [weak self] in changed(self?.changedThumbnailIDs) } }
    func stop() { stops += 1; changed = nil }
    var readOnly: [PHAssetEditOperation: Set<String>] = [:]
    func canPerform(_ operation: PHAssetEditOperation, on items: [LibraryImageItem]) -> Bool {
        !items.isEmpty && items.allSatisfy { isCurrent($0) && readOnly[operation]?.contains($0.id) != true }
    }

    func setFavorites(_ favorite: Bool, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) {
        let ids = items.map(\.id)
        guard !failAllWrites else { recordedWriteFailures = true; completion(false); return }
        favoriteWrites.append((favorite, ids))
        if favorite { favorites.formUnion(ids) } else { favorites.subtract(ids) }
        completion(true)
    }
    func setNativeRatings(_ rating: Int, items: [LibraryImageItem], completion: @escaping (Bool) -> Void) {
        let ids = items.map(\.id)
        guard !failAllWrites else { recordedWriteFailures = true; completion(false); return }
        ratingWrites.append((rating, ids))
        for id in ids { nativeRatings[id] = rating }
        completion(true)
    }
}
#endif
