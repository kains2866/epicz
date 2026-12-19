#if DEBUG
import AppKit
import ObjectiveC
import Photos

/// Exercises the actual window controller, source sheet and AppKit action routing.
@MainActor
enum SystemPhotoLibraryHostSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func run(searchChromeOnly: Bool = false) -> Int32 {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epicz-library-host-\(UUID().uuidString)", isDirectory: true)
        var failures: Int32 = 0
        let membershipActions = ["addPhotosToAlbum:", "removePhotosFromAlbum:", "reverseAlbumMembership:"]
        let fileMenu = NSApp.mainMenu?.items.first { item in
            item.submenu?.items.contains { $0.action == #selector(AppDelegate.openSystemPhotoLibrary(_:)) } == true
        }?.submenu
        for action in membershipActions where fileMenu?.items.contains(where: { $0.action == NSSelectorFromString(action) }) != true {
            NSLog("LIBRARYHOSTTEST FAIL missing File menu membership command %@", action)
            failures += 1
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let files = ["one.png", "two.png"].map { directory.appendingPathComponent($0) }
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            // Include clipped regions and a sharp edge for the inspection masks.
            let black = NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 1)
            let white = NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 1)
            for y in 0..<16 {
                for x in 0..<24 { bitmap?.setColor(x < 12 ? black : white, atX: x, y: y) }
            }
            guard let png = bitmap?.representation(using: .png, properties: [:]) else {
                throw Failure("cannot encode fixture")
            }
            for file in files { try png.write(to: file) }

            let packages = ["Selected.photoslibrary", "Other.photoslibrary"].map {
                directory.appendingPathComponent($0, isDirectory: true)
            }
            for package in packages {
                try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
            }
            let originals = packages[0].appendingPathComponent("originals", isDirectory: true)
            try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: false)
            let nested = originals.appendingPathComponent("private.png")
            try png.write(to: nested)

            let searchChrome = ("search keys follow the active folder or Photos viewer", {
                try routeSearchKeys(files[0], verifyFullscreen: searchChromeOnly)
            })
            let cases: [(String, () throws -> Void)] = searchChromeOnly ? [searchChrome] : [
                ("source panel cancellation preserves folder state", { try panelCancellation(files) }),
                ("confirming the marked package opens the injected library", { try packageSheet(packages[0], file: files[0], confirm: true) }),
                ("cancelling a marked package preserves the folder", { try packageSheet(packages[0], file: files[0], confirm: false) }),
                ("ordinary file clears the package prompt and opens normally", { try ordinaryFile(files[1], after: packages[0]) }),
                ("package confirmation requires the marked URL and panel", { try mismatchedSelection(packages, nested: nested) }),
                ("File menu opens the injected system library directly", explicitMenuSource),
                ("choosing a folder in the sheet bypasses Photos", { try chooseOrdinaryFolder(files) }),
                ("denied access preserves the original folder selection", { try refused(.denied, files) }),
                ("restricted access preserves the original folder selection", { try refused(.restricted, files) }),
                ("direct package open shows guidance without authorization", { try directPackage(packages[0], file: files[0]) }),
                ("new folder supersedes pending authorization", { try supersededAuthorization(files) }),
                ("library commands cannot reach a background folder", { try actionIsolation(files[0]) }),
                ("photo tool commands follow the active window", { try toolsInActiveWindow(files[0]) }),
                ("superseded queued inspection releases its rendition", releaseQueuedInspection),
                ("inspection follows the displayed Photos rendition and active window", { try inspection(files[0]) }),
                ("original resource export opens a folder chooser for the active asset", originalResourceMenu),
                ("Open With drops background folder targets", { try refreshOpenWithMenu(files[0]) }),
                ("Finder opens a new window beside the active library", { try finderOpen([files[1]]) }),
                ("Finder multi-selection opens together beside the library", { try finderOpen(files) }),
                ("returning to a folder stops the library", { try leaveLibrary(files[1]) }),
                searchChrome,
                ("window close invalidates pending authorization", closeDuringAuthorization),
                ("window close stops the active source", closeDuringLoad)
            ]
            for (name, test) in cases {
                do {
                    try test()
                    NSLog("LIBRARYHOSTTEST ok %@", name)
                } catch {
                    failures += 1
                    NSLog("LIBRARYHOSTTEST FAIL %@: %@", name, String(describing: error))
                }
            }
            NSLog("LIBRARYHOSTTEST summary %d checks, %d failures", cases.count + membershipActions.count, failures)
        } catch {
            NSLog("LIBRARYHOSTTEST fixture failure: %@", String(describing: error))
            return 1
        }
        return failures
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message) }
    }

    private static func wait(_ message: String, until ready: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure(message) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private static func drainMainQueue() throws {
        var drained = false
        DispatchQueue.main.async { drained = true }
        try wait("main queue did not drain") { drained }
    }

    private static func shows(_ host: ViewerWindowController, _ file: URL) -> Bool {
        host.currentPhotoURL?.resolvingSymlinksInPath() == file.resolvingSymlinksInPath()
    }

    private static func panelCancellation(_ files: [URL]) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        host.open(urls: files)
        guard let viewer = host.contentViewController as? ViewerViewController,
              let window = host.window else { throw Failure("missing folder viewer") }
        try wait("fixture selection never loaded") { viewer.debugHasImage && viewer.stripPicked.count == 2 }
        viewer.zoomActual(nil)
        let zoom = viewer.debugZoomState
        let selection = Set(viewer.stripPicked)
        let current = host.currentPhotoURL
        let panel = host.makeSourcePanel()
        try expect(panel.accessoryView == nil && !panel.treatsFilePackagesAsDirectories,
                   "source chooser should present packages as items with no accessory")
        try expect(panel.canChooseDirectories && panel.canChooseFiles, "folder or file selection unavailable")

        let factory = HostFactory(host)
        let sheet = try openSheet(host)
        sheet.cancel(nil)
        try wait("source sheet did not dismiss") { window.attachedSheet == nil }
        try drainMainQueue()
        try expect(factory.calls == 0 && host.contentViewController === viewer && host.currentPhotoURL == current
                   && Set(viewer.stripPicked) == selection && viewer.debugZoomState == zoom,
                   "cancel changed the folder, selection or zoom")
    }

    private final class HostFactory {
        let source = HostLibrary()
        private(set) var calls = 0

        @MainActor init(_ host: ViewerWindowController) {
            host.makeSystemLibrarySource = {
                self.calls += 1
                return self.source
            }
        }
    }

    private static func openSheet(_ host: ViewerWindowController) throws -> NSOpenPanel {
        host.openFolderPanel()
        try wait("source sheet did not open") { host.window?.attachedSheet is NSOpenPanel }
        guard let panel = host.window?.attachedSheet as? NSOpenPanel else { throw Failure("missing source panel") }
        try expect(panel.accessoryView == nil, "unexpected accessory on attached open panel")
        return panel
    }

    private static func packageSheet(_ package: URL, file: URL, confirm: Bool) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        host.open(file)
        try wait("folder fixture did not open") { shows(host, file) }
        let original = host.contentViewController
        let sheet = try openSheet(host)
        let ordinaryPrompt = sheet.prompt
        try withPanelSelection(package, in: sheet) {
            sheet.delegate?.panelSelectionDidChange?(sheet)
            try expect(sheet.prompt != ordinaryPrompt && sheet.prompt == L10n.t("library.open", "打开系统照片图库"),
                       "selecting a package did not change the native confirmation button")
            try expect(sheet.message == L10n.t("library.packageSelection", "此操作将打开这台 Mac 指定的系统照片图库。其他图库暂不支持。"),
                       "package selection did not explain which library will open")
            try expect(factory.calls == 0 && factory.source.authorizations == 0, "selection requested Photos access")
            if confirm {
                host.window?.endSheet(sheet, returnCode: .OK)
                sheet.orderOut(nil)
            } else {
                sheet.cancel(nil)
            }
            try wait("package sheet did not dismiss") { host.window?.attachedSheet == nil && !sheet.isVisible }
            try drainMainQueue()
        }
        try expect(host.contentViewController === original && shows(host, file), "folder displaced before authorization")
        if confirm {
            try expect(factory.calls == 1 && factory.source.authorizations == 1, "confirmation did not authorize exactly once")
            try factory.source.reply(.allowed)
            try wait("confirmed package did not enter the library") {
                host.contentViewController is SystemPhotoLibraryViewController && factory.source.loadCount > 0
            }
        } else {
            try expect(factory.calls == 0 && factory.source.authorizations == 0, "cancel requested Photos access")
        }
    }

    /// AppKit owns the file browser in another process. Substitute its selected
    /// URL on this panel while exercising the real delegate and sheet completion.
    private static func withPanelSelection(_ url: URL, in panel: NSOpenPanel, check: () throws -> Void) throws {
        guard let one = class_getInstanceMethod(NSOpenPanel.self, #selector(getter: NSOpenPanel.url)),
              let many = class_getInstanceMethod(NSOpenPanel.self, #selector(getter: NSOpenPanel.urls)),
              let testOne = class_getInstanceMethod(NSOpenPanel.self, #selector(NSOpenPanel.hostFixtureURL)),
              let testMany = class_getInstanceMethod(NSOpenPanel.self, #selector(NSOpenPanel.hostFixtureURLs))
        else { throw Failure("cannot simulate the native browser selection") }
        objc_setAssociatedObject(panel, &hostSelectionKey, url as NSURL, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        method_exchangeImplementations(one, testOne)
        method_exchangeImplementations(many, testMany)
        defer {
            method_exchangeImplementations(many, testMany)
            method_exchangeImplementations(one, testOne)
            objc_setAssociatedObject(panel, &hostSelectionKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        try check()
    }

    private static func ordinaryFile(_ file: URL, after package: URL) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        let sheet = try openSheet(host)
        let normalPrompt = sheet.prompt
        let normalMessage = sheet.message
        host.updateSourcePrompt(sheet, selection: package)
        try withPanelSelection(file, in: sheet) {
            sheet.delegate?.panelSelectionDidChange?(sheet)
            try expect(sheet.prompt == normalPrompt && sheet.message == normalMessage, "ordinary file retained the package prompt")
            host.window?.endSheet(sheet, returnCode: .OK)
            sheet.orderOut(nil)
            try wait("ordinary file selection did not open") { host.window?.attachedSheet == nil && shows(host, file) }
        }
        try expect(factory.calls == 0 && factory.source.authorizations == 0, "ordinary file requested Photos access")
    }

    private static func mismatchedSelection(_ packages: [URL], nested: URL) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        let first = host.makeSourcePanel()
        let second = host.makeSourcePanel()
        let normalPrompt = first.prompt
        let normalMessage = first.message
        func reject(_ url: URL, from panel: NSOpenPanel) throws {
            host.openPanelSelection(url, from: panel)
            try expect(factory.calls == 0 && factory.source.authorizations == 0, "unmarked package or descendant authorized Photos")
            try dismissMessage(packageHint, on: host)
        }
        host.updateSourcePrompt(first, selection: packages[0])
        try reject(packages[1], from: first)
        host.updateSourcePrompt(first, selection: packages[0])
        try reject(packages[0], from: second)
        host.updateSourcePrompt(first, selection: packages[0])
        host.updateSourcePrompt(first, selection: nested)
        try expect(first.prompt == normalPrompt && first.message == normalMessage, "nested file offered to open the system library")
        try reject(nested, from: first)
        try reject(packages[0], from: first)
    }

    private static func explicitMenuSource() throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        let action = #selector(ViewerWindowController.openSystemPhotoLibrary(_:))
        guard let window = host.window, let delegate = NSApp.delegate as? AppDelegate,
              let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { submenu in
                  submenu.items.contains { $0.action == #selector(ViewerViewController.openFolderPanel(_:)) }
              }),
              let item = menu.items.first(where: { $0.action == action }) else {
            throw Failure("File menu lacks an explicit system library action")
        }
        let previous = delegate.windowController
        delegate.windowController = host
        defer { delegate.windowController = previous }
        try withKeyWindow(window) {
            let target = NSApp.target(forAction: action, to: item.target, from: item) as AnyObject?
            try expect(target === host || target === delegate, "File menu did not resolve to the test host or app delegate")
            try expect(NSApp.sendAction(action, to: item.target, from: item), "File menu action was not delivered")
        }
        try expect(window.attachedSheet == nil && factory.calls == 1 && factory.source.authorizations == 1,
                   "explicit menu action did not authorize directly")
        try factory.source.reply(.allowed)
        try wait("menu action did not enter the library") { host.contentViewController is SystemPhotoLibraryViewController }
    }

    private static func chooseOrdinaryFolder(_ files: [URL]) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        let sheet = try openSheet(host)
        let directory = files[0].deletingLastPathComponent()
        try withPanelSelection(directory, in: sheet) {
            sheet.delegate?.panelSelectionDidChange?(sheet)
            host.window?.endSheet(sheet, returnCode: .OK)
            sheet.orderOut(nil)
            try wait("Open did not accept the fixture directory") {
                host.window?.attachedSheet == nil && files.contains { shows(host, $0) }
            }
        }
        try expect(factory.calls == 0 && host.contentViewController is ViewerViewController,
                   "ordinary folder selection created a library source")
    }

    private static func refused(_ permission: LibraryPermission, _ files: [URL]) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        host.open(urls: files)
        guard let viewer = host.contentViewController as? ViewerViewController else { throw Failure("missing folder") }
        try wait("no original multi-selection") { viewer.debugHasImage && viewer.stripPicked.count == 2 }
        let current = host.currentPhotoURL
        let selection = Set(viewer.stripPicked)
        let source = HostLibrary()
        host.openSystemLibrary(using: source)
        try source.reply(permission)
        let message = permission == .restricted
            ? L10n.t("library.restricted", "照片图库访问受系统限制。")
            : L10n.t("library.denied", "请在系统设置中允许 epicz 访问照片图库。")
        try dismissMessage(message, on: host)
        try expect(host.contentViewController === viewer && host.currentPhotoURL == current
                   && Set(viewer.stripPicked) == selection && source.loadCount == 0,
                   "refused access changed the selected photos or began loading the library")
    }

    private static var packageHint: String {
        L10n.t("library.packageHint", "请通过「文件 → 打开系统照片图库」浏览这台 Mac 的系统照片图库。")
    }

    private static func directPackage(_ package: URL, file: URL) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        let factory = HostFactory(host)
        host.showWindow(nil)
        host.open(file)
        try wait("original photo unavailable") { shows(host, file) }
        let viewer = host.contentViewController
        host.open(package)
        try dismissMessage(packageHint, on: host)
        try expect(host.contentViewController === viewer && shows(host, file) && factory.calls == 0,
                   "opening a package URL replaced the folder or requested Photos access")
    }

    private static func dismissMessage(_ text: String, on host: ViewerWindowController) throws {
        func containsMessage(_ view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == text || view.subviews.contains(where: containsMessage)
        }
        try wait("expected alert did not appear: \(text)") {
            host.window?.attachedSheet?.contentView.map(containsMessage) == true
        }
        guard let sheet = host.window?.attachedSheet else { throw Failure("missing alert sheet") }
        host.window?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try wait("alert did not dismiss") { host.window?.attachedSheet == nil }
    }

    private static func supersededAuthorization(_ files: [URL]) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        host.open(files[0])
        try wait("first folder image did not load") { shows(host, files[0]) }
        let original = host.contentViewController
        let source = HostLibrary()
        host.openSystemLibrary(using: source)
        try expect(host.contentViewController === original && shows(host, files[0]), "pending request displaced folder")
        host.open(files[1])
        try wait("replacement folder image did not load") { shows(host, files[1]) }
        try source.reply(.allowed)
        try drainMainQueue()
        try expect(host.contentViewController === original && shows(host, files[1]) && source.loadCount == 0,
                   "late permission replaced the newer folder")
    }

    private static func enterLibrary(_ host: ViewerWindowController, _ source: HostLibrary) throws {
        host.openSystemLibrary(using: source)
        try source.reply(.allowed)
        try wait("authorized library did not become active and load") {
            host.contentViewController is SystemPhotoLibraryViewController && source.loadCount > 0
        }
    }

    private static func actionIsolation(_ file: URL) throws {
        let folder = ViewerWindowController()
        let library = ViewerWindowController()
        defer { library.close(); folder.close() }
        folder.showWindow(nil)
        folder.open(file)
        try wait("background folder failed to select fixture") { shows(folder, file) }
        guard let folderViewer = folder.contentViewController as? ViewerViewController,
              let foreground = library.window else { throw Failure("missing test window") }
        let original = try Data(contentsOf: file)
        let actions = [#selector(ViewerViewController.trashCurrent(_:)), #selector(ViewerViewController.setRatingMenu(_:)),
                       #selector(ViewerViewController.renameCurrent(_:))]
        guard let folderWindow = folder.window, let delegate = NSApp.delegate as? AppDelegate else {
            throw Failure("missing application delegate or folder window")
        }
        let previousFallback = delegate.windowController
        delegate.windowController = folder
        defer { delegate.windowController = previousFallback }

        try withKeyWindow(folderWindow) {
            try expect(delegate.activeViewer === folderViewer, "folder focus did not reach the active viewer")
            for action in actions {
                try expect(folder.supplementalTarget(forAction: action, sender: nil) as? ViewerViewController === folderViewer,
                           "folder does not handle \(action)")
            }
        }

        library.showWindow(nil)
        try enterLibrary(library, HostLibrary())
        try withKeyWindow(foreground) {
            try expect(delegate.activeViewer == nil, "library focus fell back to the background folder")
            guard let responder = foreground.firstResponder else { throw Failure("missing library responder") }
            for action in actions {
                let item = NSMenuItem(title: "Fixture", action: action, keyEquivalent: "")
                item.tag = 4
                let target = NSApp.target(forAction: action, to: nil, from: item)
                try expect(!(target is ViewerViewController), "\(action) targets the background folder")
                try expect(library.supplementalTarget(forAction: action, sender: item) as? ViewerViewController == nil,
                           "\(action) forwarded to a detached viewer")
                try expect(!responder.tryToPerform(action, with: item), "library responder handled \(action)")
            }
        }
        let after = try Data(contentsOf: file)
        try expect(shows(folder, file) && original == after, "background fixture changed")
    }

    private static func toolsInActiveWindow(_ file: URL) throws {
        let folder = ViewerWindowController()
        let photos = ViewerWindowController()
        defer { photos.close(); folder.close() }
        guard let folderWindow = folder.window, let photosWindow = photos.window,
              let viewer = folder.contentViewController as? ViewerViewController,
              let mainMenu = NSApp.mainMenu else { throw Failure("missing folder or application menu") }
        func item(in menu: NSMenu, action: Selector, tag: Int? = nil) -> NSMenuItem? {
            for candidate in menu.items {
                if candidate.action == action && (tag == nil || candidate.tag == tag) { return candidate }
                if let submenu = candidate.submenu, let match = item(in: submenu, action: action, tag: tag) { return match }
            }
            return nil
        }
        let sort = #selector(ViewerViewController.setSortKey(_:))
        let actions = [#selector(ViewerViewController.exportAs(_:)), #selector(ViewerViewController.resizeAs(_:)),
                       #selector(ViewerViewController.exportWithWatermark(_:)), #selector(ViewerViewController.addBorder(_:)),
                       #selector(ViewerViewController.showExportPresets(_:)), #selector(ViewerViewController.toggleLUTPanel(_:)),
                       #selector(ViewerViewController.revealInFinder(_:)), #selector(ViewerViewController.setWallpaper(_:)),
                       #selector(ViewerViewController.openInEditor(_:)),
                       #selector(ViewerViewController.toggleToolbar(_:)), #selector(ViewerViewController.toggleSlideshow(_:)),
                       #selector(ViewerViewController.toggleInfoPanel(_:)), #selector(ViewerViewController.shareCurrent(_:)),
                       #selector(ViewerViewController.togglePinned(_:)), sort, #selector(ViewerViewController.toggleSortReversed(_:)),
                       #selector(ViewerViewController.switchRawJPEGMember(_:)), #selector(ViewerViewController.playLivePhoto(_:))]
        let copyActions = [#selector(NSText.copy(_:)), #selector(ViewerViewController.copyFileNames(_:))]
            + (TextRecognition.isAvailable ? [#selector(ViewerViewController.copyAllText(_:))] : [])
        let commands = try (actions + copyActions).map { action -> NSMenuItem in
            guard let command = item(in: mainMenu, action: action, tag: action == sort ? -1 : nil) else {
                throw Failure("missing application menu command for \(action)")
            }
            return command
        }
        folder.showWindow(nil)
        folder.open(file)
        try wait("folder fixture did not load") { viewer.debugHasImage }
        let source = HostLibrary()
        photos.showWindow(nil)
        try enterLibrary(photos, source)
        source.loadCompletion?([], FakeAssets(count: 3))
        guard let library = photos.contentViewController as? SystemPhotoLibraryViewController,
              let order = commands.first(where: { $0.action == sort }) else { throw Failure("missing library or sort menu") }
        let finderTitle = L10n.t("sort.finder", "跟随访达")
        try withKeyWindow(photosWindow) {
            library.toggleCleanup(nil)
            defer { library.reviewView?.finish(nil) }
            try expect(library.reviewView != nil && !library.helpContext.tooltip.contains(cleanupText("keepOnly")),
                       "the Photos viewer must not advertise commands from a separate cleanup panel")
            let lut = NSMenuItem(title: "", action: #selector(SystemPhotoLibraryViewController.toggleLUTPanel(_:)), keyEquivalent: "")
            try expect(library.validateMenuItem(lut) &&
                       Set(library.helpContext.lines).isDisjoint(with: ContextHelp.keys([.thumbnailGallery, .playLive])) &&
                       Set(ContextHelp.keys([.prev, .next, .lutPanel])).isSubset(of: library.helpContext.lines),
                       "still photo help matches navigation and LUT availability during review")
        }
        viewer.toggleCleanup(nil)
        try withKeyWindow(folderWindow) {
            defer { viewer.cleanup?.finish(nil) }
            folderWindow.makeFirstResponder(viewer.imageView)
            guard let review = viewer.cleanup else { throw Failure("missing folder review") }
            let hints = viewer.helpContext.lines
            try expect(Set(ContextHelp.keys([.prev, .next, .info, .filmstrip, .cleanup])).isSubset(of: hints) &&
                       Set(hints).isDisjoint(with: ContextHelp.keys([.thumbnailGallery, .mark, .photoSearch])) &&
                       !hints.contains { $0.hasPrefix("⌘W ") || $0.hasPrefix("Esc ") || $0.hasPrefix("⌘Z ") ||
                           $0.contains(cleanupText("keepOnly")) || $0 == ContextHelp.ratings },
                       "folder help follows the available viewer commands while Cleanup is open")
            @MainActor func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                    timestamp: 0, windowNumber: folderWindow.windowNumber, context: nil, characters: chars,
                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { throw Failure("missing key event") }
                return event
            }
            let infoHidden = viewer.exifPanel.isHidden, stripHidden = viewer.filmstrip.isHidden
            let marked = viewer.folder.current?.marked, rating = viewer.currentRating
            for (chars, code) in [("i", UInt16(34)), ("t", 17), ("p", 35), ("1", 18)] {
                viewer.imageView.keyDown(with: try key(chars, code))
            }
            try expect(viewer.exifPanel.isHidden != infoHidden && viewer.filmstrip.isHidden != stripHidden &&
                       viewer.folder.current?.marked == marked && viewer.currentRating == rating,
                       "folder review allows display shortcuts but blocks mark and rating writes")
            viewer.imageView.keyDown(with: try key("i", 34))
            viewer.imageView.keyDown(with: try key("t", 17))
            let forward = viewer.folder.index == 0
            let left = try key("\u{f702}", 123), right = try key("\u{f703}", 124)
            viewer.imageView.keyDown(with: forward ? right : left)
            try expect(!shows(folder, file), "folder navigation stays available during review")
            viewer.imageView.keyDown(with: forward ? left : right)
            try review.decisions?.setSeen(true, for: .init(id: "files:test", version: "1"))
            let undo = try key("z", 6, .command)
            try expect(viewer.helpContext.lines.contains { $0.hasPrefix("⌘Z ") } && mainMenu.performKeyEquivalent(with: undo) &&
                       !review.canUndo, "folder help and the menu forward undo for current review decisions")
            let close = try key("w", 13, .command)
            try expect(mainMenu.performKeyEquivalent(with: close) && viewer.cleanup == nil && folderWindow.isVisible && shows(folder, file),
                       "the folder responder handles Command-W without closing the viewer")
        }
        try withKeyWindow(photosWindow) {
            guard let menu = order.menu else { throw Failure("missing Sort submenu") }
            menu.delegate?.menuNeedsUpdate?(menu)
            try expect(order.title == L10n.t("photoLibrary.sortOrder", "图库默认顺序"), "Sort submenu did not replace Finder order with library order")
            for key in SortKey.allCases {
                let visible = [SortKey.name, .captureDate, .modified].contains(key)
                try expect(menu.items.first { $0.action == sort && $0.tag == key.rawValue }?.isHidden == !visible,
                           "wrong library sort visibility for \(key)")
            }
            for command in commands {
                let action = command.action!
                try expect(NSApp.target(forAction: action, to: command.target, from: command) as? SystemPhotoLibraryViewController === library,
                           "active library did not receive \(action)")
                if action != #selector(NSText.copy(_:)) && action != #selector(ViewerViewController.copyAllText(_:)) {
                    let expectedEnabled = action != #selector(ViewerViewController.switchRawJPEGMember(_:)) &&
                        action != #selector(ViewerViewController.playLivePhoto(_:))
                    try expect(library.validateMenuItem(command) == expectedEnabled, "unexpected library availability for \(action)")
                }
            }
            let selectAll = #selector(NSText.selectAll(_:))
            guard let command = item(in: mainMenu, action: selectAll),
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                    windowNumber: photosWindow.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a",
                    isARepeat: false, keyCode: 0)
            else { throw Failure("missing Select All fixture") }
            try expect(NSApp.target(forAction: selectAll, to: command.target, from: command) as? SystemPhotoLibraryViewController === library,
                       "Edit > Select All did not target the active library")
            try expect(mainMenu.performKeyEquivalent(with: event) && library.strip.collectionView.selectionIndexPaths.count == 3,
                       "Command-A did not select the current album")
            try expect(viewer.stripPicked.isEmpty, "library Command-A changed the background folder selection")
            let field = NSTextField(string: "Selected field text")
            library.view.addSubview(field)
            field.selectText(nil)
            guard let fieldEditor = photosWindow.firstResponder as? NSTextView else { throw Failure("missing field editor") }
            let selection = NSRange(location: 0, length: 8)
            fieldEditor.setSelectedRange(selection)
            try expect(NSApp.target(forAction: #selector(NSText.copy(_:))) as? NSTextView === fieldEditor &&
                       fieldEditor.selectedRange() == selection, "standard Copy must reach the focused text selection")
            try expect(NSApp.target(forAction: selectAll) as? NSTextView === fieldEditor && mainMenu.performKeyEquivalent(with: event)
                       && fieldEditor.selectedRange().length == (field.stringValue as NSString).length,
                       "Command-A in the field editor must select its text")
            field.removeFromSuperview()
            let zoomAction = #selector(library.toggleLibraryPagingZoom(_:))
            guard let zoom = item(in: mainMenu, action: zoomAction) else { throw Failure("missing library paging zoom preference") }
            try expect(NSApp.target(forAction: zoomAction, to: zoom.target, from: zoom) as? SystemPhotoLibraryViewController === library,
                       "paging zoom did not reach the active library")
            let pinAction = #selector(ViewerViewController.togglePinned(_:))
            guard let pin = commands.first(where: { $0.action == pinAction }) else { throw Failure("missing Window Pin menu") }
            let backgroundLevel = folderWindow.level
            // QuietTest places top-level windows below desktop icons. Exercise real levels
            // synchronously on a transparent fixture, then restore its quiet configuration.
            let quietLevel = photosWindow.level, alpha = photosWindow.alphaValue
            photosWindow.alphaValue = 0
            photosWindow.level = .normal
            defer { photosWindow.level = quietLevel; photosWindow.alphaValue = alpha }
            for level in [NSWindow.Level.floating, .normal] {
                try expect(NSApp.sendAction(pinAction, to: pin.target, from: pin), "pin menu did not dispatch")
                try expect(photosWindow.level == level && folderWindow.level == backgroundLevel,
                           "pin changed the wrong window or left the wrong window level")
                try expect(library.validateMenuItem(pin) && pin.state == (level == .floating ? .on : .off),
                           "pin checkmark did not follow active window level")
            }
        }
        try withKeyWindow(folderWindow) {
            for action in copyActions {
                let command = NSMenuItem(title: "", action: action, keyEquivalent: "")
                try expect(!library.validateMenuItem(command), "background library accepts \(action)")
            }
            guard let menu = order.menu else { throw Failure("lost Sort submenu") }
            menu.delegate?.menuNeedsUpdate?(menu)
            for key in SortKey.allCases {
                try expect(menu.items.first { $0.action == sort && $0.tag == key.rawValue }?.isHidden == false,
                           "folder sort key remained hidden: \(key)")
            }
            for command in commands {
                try expect(NSApp.target(forAction: command.action!, to: command.target, from: command) as? ViewerViewController === viewer,
                           "switching focus did not restore folder target")
                _ = viewer.validateMenuItem(command)
            }
            try expect(order.title == finderTitle, "switching back to the folder did not restore its sort title")
        }
    }

    private static func releaseQueuedInspection() throws {
        let inspect = ViewerInspectState()
        let canvas = ZoomableImageView()
        inspect.showHistogram = true
        inspect.queue.suspend()
        defer { inspect.queue.resume() }
        weak var discarded: CGImage?
        try autoreleasepool {
            guard let image = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            else { throw Failure("missing queued rendition") }
            discarded = image
            inspect.refresh(on: canvas, image: image)
        }
        try expect(discarded != nil, "fixture did not queue its pixels")
        inspect.refresh(on: canvas, image: nil)
        try expect(discarded == nil, "invalidated work retained its queued image")
    }

    private static func inspection(_ file: URL) throws {
        let folder = ViewerWindowController()
        let library = ViewerWindowController()
        defer { library.close(); folder.close() }
        folder.showWindow(nil)
        folder.open(file)
        guard let viewer = folder.contentViewController as? ViewerViewController,
              let window = library.window else { throw Failure("missing inspection windows") }
        try wait("folder pixels unavailable") { viewer.imageView.currentImage != nil }
        guard let pixels = viewer.imageView.currentImage else { throw Failure("missing fixture pixels") }
        viewer.toggleHistogram(nil)
        viewer.toggleClipping(nil)
        viewer.toggleFocusPeaking(nil)
        try wait("folder analysis unavailable") { viewer.inspect.histogramView.histogram != nil && viewer.imageView.debugInspectHasMask }
        let expected = viewer.inspect.histogramView.histogram
        let mask = viewer.imageView.debugInspectMaskBytes
        viewer.toggleClipping(nil)
        viewer.toggleFocusPeaking(nil)
        let source = HostLibrary()
        library.showWindow(nil)
        try enterLibrary(library, source)
        source.loadCompletion?([], FakeAssets(count: 2))
        guard let photos = library.contentViewController as? SystemPhotoLibraryViewController else {
            throw Failure("missing library viewer")
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let match = view as? T { return match }
            return view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        guard let canvas = find(ZoomableImageView.self, in: photos.view) else { throw Failure("missing canvas") }
        let histogram = #selector(ViewerViewController.toggleHistogram(_:))
        let clipping = #selector(ViewerViewController.toggleClipping(_:))
        let peaking = #selector(ViewerViewController.toggleFocusPeaking(_:))
        source.fullImage?(.image(pixels, final: false))
        let eyes = NSMenuItem(title: "", action: #selector(ViewerViewController.zoomToEye(_:)), keyEquivalent: "")
        try expect(!photos.validateMenuItem(eyes), "eye zoom must skip a draft")
        try withKeyWindow(window) {
            for action in [histogram, clipping, peaking] {
                guard let item = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == action })
                else { throw Failure("missing inspection menu action \(action)") }
                try expect(NSApp.target(forAction: action, to: item.target, from: item) as? SystemPhotoLibraryViewController === photos,
                           "Photos must own \(action) in the foreground")
                try expect(NSApp.sendAction(action, to: item.target, from: item), "could not toggle \(action)")
                try expect(photos.validateMenuItem(item) && item.state == .on, "missing checkmark for \(action)")
            }
        }
        guard let graph = find(ViewerHistogramView.self, in: photos.view) else { throw Failure("missing Photos histogram") }
        try wait("same pixels produced different inspection results") {
            !graph.isHidden && graph.histogram == expected && mask != nil && canvas.debugInspectMaskBytes == mask
        }
        for (appearance, size) in [(NSAppearance.Name.aqua, NSSize(width: 640, height: 420)),
                                    (.darkAqua, NSSize(width: 960, height: 680))] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(size)
            photos.view.layoutSubtreeIfNeeded()
            try expect(canvas.bounds.contains(canvas.convert(graph.bounds, from: graph)), "histogram extends outside Photos canvas")
        }
        guard let contextItem = canvas.menu?.items.first(where: {
            ($0.representedObject as? LibraryContextTarget)?.action == histogram
        }), let dispatch = contextItem.action else { throw Failure("missing canvas inspection menu") }
        try withKeyWindow(window) {
            try expect(NSApp.sendAction(dispatch, to: contextItem.target, from: contextItem) && graph.isHidden,
                       "context menu did not toggle the Photos histogram")
        }
        let previous = Shortcuts.combo(for: .histogram)
        defer { Shortcuts.set(previous, for: .histogram) }
        let binding = KeyCombo(keyCode: 32, chars: "u")
        Shortcuts.set(binding, for: .histogram)
        func press(_ combo: KeyCombo) throws {
            guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: combo.chars,
                                             charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode)
            else { throw Failure("missing shortcut event") }
            canvas.keyDown(with: key)
        }
        try press(KeyCombo(keyCode: 4, chars: "h"))
        try expect(graph.isHidden, "old shortcut still toggles the histogram")
        try press(binding)
        try expect(!graph.isHidden, "configured shortcut did not toggle inspection")
        guard let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure("cannot construct inspection fixtures") }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let final = context.makeImage() else { throw Failure("missing final rendition") }
        source.fullImage?(.image(final, final: true))
        try wait("final rendition did not replace preview analysis") { graph.histogram?.highlightPercent == 100 }
        try expect(photos.validateMenuItem(eyes), "eye zoom unavailable for a final still")
        try withKeyWindow(window) {
            try expect(NSApp.target(forAction: eyes.action!, to: nil, from: eyes) as? SystemPhotoLibraryViewController === photos,
                       "eye zoom routed to the background folder")
        }
        // Finish analysis while its callback is still waiting for this main-thread turn.
        try press(binding)
        try press(binding)
        photos.inspect.queue.sync {}
        photos.navigateForward(nil)
        try drainMainQueue()
        try expect(graph.histogram == nil && graph.isHidden && !canvas.debugInspectHasMask, "selection restored obsolete inspection")
        source.fullImage?(.image(final, final: false))
        photos.inspect.queue.sync {}
        source.lastObserver?()
        source.loadCompletion?([], FakeAssets(count: 2, modificationDate: Date()))
        try drainMainQueue()
        try expect(graph.histogram == nil && !canvas.debugInspectHasMask, "asset edit restored obsolete inspection")
        source.fullImage?(.image(pixels, final: false))
        source.permission = .denied
        try wait("inspection completion did not discard pixels after revocation") { source.stops == 1 }
        try expect(!photos.validateMenuItem(eyes), "revoked Photos access still permits eye zoom")
        try expect(graph.histogram == nil && !canvas.debugInspectHasMask, "revoked pixels still inspected")
        try expect(viewer.inspect.showHistogram && !viewer.inspect.showClipping && !viewer.inspect.showPeaking &&
                   viewer.inspect.histogramView.histogram == expected, "Photos changed the background folder inspection")
    }

    private static func originalResourceMenu() throws {
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        let source = HostLibrary()
        try enterLibrary(host, source)
        source.loadCompletion?([], FakeAssets(count: 2))
        let action = NSSelectorFromString("exportOriginalResources:")
        guard let window = host.window, let library = host.contentViewController as? SystemPhotoLibraryViewController,
              let command = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first(where: { $0.action == action })
        else { throw Failure("File menu lacks Export Original Resources") }
        try withKeyWindow(window) {
            try expect(NSApp.target(forAction: action, to: command.target, from: command) as? SystemPhotoLibraryViewController === library,
                       "original resource command targets the wrong window")
            try expect(library.validateMenuItem(command) && NSApp.sendAction(action, to: command.target, from: command),
                       "original resource command unavailable")
        }
        try wait("folder chooser did not open") { window.attachedSheet is NSOpenPanel }
        guard let panel = window.attachedSheet as? NSOpenPanel else { throw Failure("missing folder chooser") }
        try expect(panel.canChooseDirectories && !panel.canChooseFiles && !panel.allowsMultipleSelection && panel.accessoryView != nil,
                   "chooser must select one folder and offer paired resources")
        panel.cancel(nil)
        try wait("folder chooser did not dismiss") { window.attachedSheet == nil }
        try drainMainQueue()
        try withKeyWindow(window) {
            try expect(library.validateMenuItem(command), "cancel left export unavailable")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let access = OriginalFixtureAccess(item: FakeAssets(count: 2).item(at: 0))
        library.originals.access = access
        try withKeyWindow(window) { _ = NSApp.sendAction(action, to: command.target, from: command) }
        try wait("second chooser missing") { window.attachedSheet is NSOpenPanel }
        guard let confirmed = window.attachedSheet as? NSOpenPanel else { throw Failure("missing second chooser") }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try withPanelSelection(root, in: confirmed) {
            window.endSheet(confirmed, returnCode: .OK)
            confirmed.orderOut(nil)
            try drainMainQueue()
            try expect(library.originals.isBusy, "confirming during activation discarded the destination")
            source.loadCompletion?([], FakeAssets(count: 2))
            try wait("confirmed export did not publish") { FileManager.default.fileExists(atPath: root.appendingPathComponent("Camera/Camera.jpg").path) }
            try wait("export did not finish or dismiss its sheet") { !library.originals.isBusy && window.attachedSheet == nil }
        }
        let bytes = try Data(contentsOf: root.appendingPathComponent("Camera/Camera.jpg"))
        try expect(bytes == OriginalFixtureAccess.bytes, "confirmed export delivered different bytes")
        let slow = OriginalFixtureAccess(item: access.item, pause: true)
        library.originals.access = slow
        try withKeyWindow(window) { _ = NSApp.sendAction(action, to: command.target, from: command) }
        try wait("third chooser missing") { window.attachedSheet is NSOpenPanel }
        guard let downloading = window.attachedSheet as? NSOpenPanel else { throw Failure("missing third chooser") }
        try withPanelSelection(root, in: downloading) {
            window.endSheet(downloading, returnCode: .OK)
            try wait("transfer did not show progress") { window.attachedSheet != nil && !(window.attachedSheet is NSOpenPanel) }
        }
        guard let progress = window.attachedSheet else { throw Failure("missing transfer progress") }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loadCompletion?([], FakeAssets(count: 2))
        try expect(window.attachedSheet === progress && library.originals.isBusy, "activation cancelled an unchanged asset")
        window.endSheet(progress, returnCode: .alertFirstButtonReturn)
        try wait("cancel did not stop the resource request") { slow.wasCancelled && window.attachedSheet == nil }
        let groups = try FileManager.default.contentsOfDirectory(atPath: root.path)
        try expect(groups == ["Camera"], "cancel published a partial group")
        let failed = OriginalFixtureAccess(item: access.item, pause: true)
        library.originals.access = failed
        try withKeyWindow(window) { _ = NSApp.sendAction(action, to: command.target, from: command) }
        try wait("failure chooser missing") { window.attachedSheet is NSOpenPanel }
        guard let chooser = window.attachedSheet as? NSOpenPanel else { throw Failure("missing chooser") }
        try withPanelSelection(root, in: chooser) {
            window.endSheet(chooser, returnCode: .OK)
            try wait("failure transfer did not begin") { failed.isPending && window.attachedSheet == nil }
        }
        let other = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 150), styleMask: .titled, backing: .buffered, defer: true)
        window.beginSheet(other)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        try expect(window.sheets == [other], "delayed progress queued over an unrelated sheet")
        failed.fail()
        try wait("failed transfer still busy") { !library.originals.isBusy }
        try drainMainQueue()
        try expect(window.sheets == [other], "transfer error displaced an unrelated sheet")
        window.endSheet(other)
        try wait("late transfer sheet after busy-host fallback") { window.attachedSheet == nil }
        source.permission = .denied
        try expect(!library.validateMenuItem(command), "export available without Photos permission")
    }

    private static func refreshOpenWithMenu(_ file: URL) throws {
        let folder = ViewerWindowController()
        let library = ViewerWindowController()
        defer { library.close(); folder.close() }
        guard let delegate = NSApp.delegate as? AppDelegate, let folderWindow = folder.window,
              let libraryWindow = library.window, let viewer = folder.contentViewController as? ViewerViewController
        else { throw Failure("missing menu test windows") }
        let previous = delegate.windowController
        delegate.windowController = folder
        defer { delegate.windowController = previous }
        folder.showWindow(nil)
        folder.open(file)
        try wait("folder A did not open the menu fixture") { shows(folder, file) }
        let menu = NSMenu()
        try withKeyWindow(folderWindow) {
            viewer.populateOpenWithMenu(menu)
            try expect(menu.items.contains { $0.action != nil && $0.target === viewer },
                       "Open With did not produce a command targeting folder A")
        }
        let oldItems = menu.items
        library.showWindow(nil)
        let source = HostLibrary()
        try enterLibrary(library, source)
        source.loadCompletion?([], FakeAssets(count: 1))
        guard let photos = library.contentViewController as? SystemPhotoLibraryViewController else {
            throw Failure("missing library viewer")
        }
        var retained: NSMenuItem?
        var requestedDestination = false
        photos.handoffEndpoints.chooseFolder = { _, completion in
            requestedDestination = true
            completion(nil)
            return {}
        }
        try withKeyWindow(libraryWindow) {
            let oldPicker = viewer.debugPickApplication
            var picked = false
            viewer.debugPickApplication = { _ in picked = true }
            defer { viewer.debugPickApplication = oldPicker }
            if let retainedOther = oldItems.last, let action = retainedOther.action {
                NSApp.sendAction(action, to: retainedOther.target, from: retainedOther)
            }
            try expect(!picked, "a retained folder command must not open a picker behind Photos")
            delegate.menuNeedsUpdate(menu)
            let commands = menu.items.filter { !$0.isSeparatorItem }
            try expect(!commands.isEmpty && commands.allSatisfy { item in
                !oldItems.contains { $0 === item } && item.target === photos && item.action == #selector(photos.openCopyWith(_:))
            }, "Open With must offer copy commands targeting the active Photos window")
            retained = commands.first
            try expect(retained != nil, "missing retained Open With command")
        }
        let child = NSPanel(contentRect: .init(x: 0, y: 0, width: 220, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        defer { child.close() }
        try expect(ViewerCommandContext(key: nil).target == nil, "missing key window cannot target the main viewer")
        libraryWindow.beginSheet(child)
        try withKeyWindow(child) {
            delegate.menuNeedsUpdate(menu)
            try expect(menu.items.isEmpty, "a sheet cannot run Open With on its host")
            let sort = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).compactMap(\.submenu).first {
                $0.items.contains { $0.action == #selector(ViewerViewController.setSortKey(_:)) }
            }
            if let sort { delegate.menuNeedsUpdate(sort) }
            try expect(sort?.items.first?.title == L10n.t("photoLibrary.sortOrder", "图库默认顺序"), "sheet inherits Photos sort label")
        }
        libraryWindow.endSheet(child)
        try withKeyWindow(child) {
            delegate.menuNeedsUpdate(menu)
            try expect(menu.items.isEmpty, "detached child has no command target")
        }
        try withKeyWindow(folderWindow) {
            if let retained { photos.openCopyWith(retained) }
            try expect(!requestedDestination, "a retained Open With command cannot start a handoff in the background gallery")
            delegate.menuNeedsUpdate(menu)
            let commands = menu.items.filter { !$0.isSeparatorItem }
            try expect(!commands.isEmpty && commands.allSatisfy { $0.target === viewer },
                       "Open With must restore commands targeting the active folder window")
        }
    }

    private static func finderOpen(_ files: [URL]) throws {
        guard let delegate = NSApp.delegate as? AppDelegate else { throw Failure("missing Finder route") }
        let library = ViewerWindowController()
        guard let window = library.window else { throw Failure("missing library window") }
        let previous = delegate.windowController
        let previousPreference = UserDefaults.standard.object(forKey: "openInSameWindow")
        delegate.windowController = library
        AppDelegate.openInNewWindow = true
        defer {
            if let opened = delegate.windowController, opened !== library && opened !== previous { opened.close() }
            library.close()
            delegate.windowController = previous
            UserDefaults.standard.set(previousPreference, forKey: "openInSameWindow")
        }
        library.showWindow(nil)
        let source = HostLibrary()
        try enterLibrary(library, source)
        let original = library.contentViewController
        try withKeyWindow(window) { delegate.application(NSApp, open: files) }
        guard let opened = delegate.windowController, opened !== library else {
            throw Failure("Finder reused the active library as an empty folder window")
        }
        try wait("new window did not open the Finder selection") {
            guard let viewer = opened.contentViewController as? ViewerViewController,
                  let first = files.first, shows(opened, first) else { return false }
            return files.count == 1 || Set(viewer.stripPicked.map { $0.resolvingSymlinksInPath() })
                == Set(files.map { $0.resolvingSymlinksInPath() })
        }
        try expect(library.contentViewController === original && window.isVisible && source.stops == 0,
                   "Finder displaced the existing library")
    }

    /// Accessory-mode tests cannot take keyboard focus from the user's app.
    /// Override the key-window lookup just for synchronous routing checks.
    static func withKeyWindow(_ window: NSWindow, check: () throws -> Void) throws {
        window.makeKeyAndOrderFront(nil)
        if NSApp.keyWindow === window { try check(); return }
        guard QuietTest.on,
              let getter = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.keyWindow)),
              let substitute = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.hostTestKeyWindow))
        else { throw Failure("could not focus test window") }
        simulatedKeyWindow = window
        method_exchangeImplementations(getter, substitute)
        defer {
            method_exchangeImplementations(getter, substitute)
            simulatedKeyWindow = nil
        }
        try expect(NSApp.keyWindow === window, "key window simulation unavailable")
        try check()
    }

    private static func routeSearchKeys(_ file: URL, verifyFullscreen: Bool) throws {
        let folderHost = ViewerWindowController()
        let photosHost = ViewerWindowController()
        defer { photosHost.close(); folderHost.close() }
        let source = HostLibrary()
        guard let folderWindow = folderHost.window, let photosWindow = photosHost.window,
              let folder = folderHost.contentViewController as? ViewerViewController else { throw Failure("missing folder window") }
        folderHost.showWindow(nil)
        folderHost.open(file)
        try wait("folder failed to open") { shows(folderHost, file) }
        #if !FLIPIC_PRO
        if verifyFullscreen {
            let original = Shortcuts.combo(for: .mark)
            defer { Shortcuts.set(original, for: .mark) }
            guard let desk = ShortcutAction.workbench.defaultCombo else { throw Failure("missing workbench key") }
            Shortcuts.set(desk, for: .mark)
            try expect(Shortcuts.combo(for: .workbench) == nil && folder.helpContext.tooltip.contains(desk.display),
                       "an existing binding must win over workbench and be shown in folder help")
            Shortcuts.set(KeyCombo(keyCode: 8, mods: .option, chars: "c"), for: .mark)
            try expect(!ContextHelp.grids.contains("⌥C") && Shortcuts.combo(for: .workbench) == desk,
                       "selection help must hide a shadowed comparison shortcut and restore workbench")
            Shortcuts.set(nil, for: .mark)
            try expect(!folder.helpContext.tooltip.contains(ShortcutAction.mark.title), "cleared shortcuts must disappear")
        }
        #endif
        photosHost.showWindow(nil)
        try enterLibrary(photosHost, source)
        source.loadCompletion?([], FakeAssets(count: 2))
        guard let photos = photosHost.contentViewController as? SystemPhotoLibraryViewController else { throw Failure("missing Photos viewer") }
        for (mode, window, root, canvas) in [("folder", folderWindow, folder.view, folder.imageView), ("Photos", photosWindow, photos.view, photos.canvas)] {
            window.setContentSize(NSSize(width: 640, height: 420))
            root.layoutSubtreeIfNeeded()
            try withKeyWindow(window) {
                @MainActor func press(_ characters: String, keyCode: UInt16) -> Bool {
                    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode) else { return false }
                    return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
                }
                @MainActor func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
                    (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
                }
                window.makeFirstResponder(canvas)
                try expect(press("f", keyCode: 3), "Command-F was unhandled in \(mode)")
                root.layoutSubtreeIfNeeded()
                guard let bar = find(EpiczPhotoSearchBar.self, in: root),
                      let field = find(NSSearchField.self, in: bar), let editor = field.currentEditor() else {
                    let targets = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
                        .filter { $0.keyEquivalent == "f" && $0.keyEquivalentModifierMask == .command }
                        .map { item in
                            "\(item.action.map(NSStringFromSelector) ?? "nil") enabled=\(item.isEnabled) target=\(String(describing: item.action.flatMap { NSApp.target(forAction: $0, to: item.target, from: item) }))"
                        } ?? []
                    throw Failure("Command-F did not focus the \(mode) search (responder=\(String(describing: window.firstResponder)); \(targets))")
                }
                bar.restoreQuery("fixture", mode: .text)
                try expect(press("a", keyCode: 0) && editor.selectedRange.length == 7,
                           "Command-A did not select the focused search text")
                if verifyFullscreen {
                    try verifyFullscreenSearch(window: window, root: root, bar: bar, field: field, editor: editor)
                }
                let exit = bar.subviews.lazy.compactMap(findSearchExit).first
                exit?.performClick(nil)
                try expect(bar.window == nil && window.firstResponder === canvas,
                           "closing search did not restore keyboard navigation")
            }
        }
    }

    private static func findSearchExit(in view: NSView) -> NSButton? {
        if view.identifier?.rawValue == "photoSearch.exit" { return view as? NSButton }
        return view.subviews.lazy.compactMap { findSearchExit(in: $0) }.first
    }

    private static func verifyFullscreenSearch(window: NSWindow, root: NSView, bar: EpiczPhotoSearchBar,
                                               field: NSSearchField, editor: NSText) throws {
        let originalFrame = window.frame
        let originalAlpha = window.alphaValue
        window.alphaValue = 0
        window.collectionBehavior.insert(.fullScreenPrimary)
        defer { window.alphaValue = originalAlpha }
        let originalSelection = editor.selectedRange
        for (notification, fullScreen) in [(NSWindow.didEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false)] {
            var completed = false
            let token = NotificationCenter.default.addObserver(forName: notification, object: window, queue: .main) { _ in completed = true }
            defer { NotificationCenter.default.removeObserver(token) }
            window.toggleFullScreen(nil)
            try wait("native fullscreen \(fullScreen ? "entry" : "exit") did not finish") { completed }
            root.layoutSubtreeIfNeeded()
            try expect(window.styleMask.contains(.fullScreen) == fullScreen && root.bounds.contains(bar.convert(bar.bounds, to: root)),
                       "search did not stay in the canvas during fullscreen transition")
            try expect(window.firstResponder === editor && field.currentEditor() === editor && editor.string == "fixture"
                       && editor.selectedRange == originalSelection, "fullscreen transition lost the focused search text")
        }
        try expect(window.frame == originalFrame, "fullscreen exit did not restore the 640×420 window")
    }

    private static func leaveLibrary(_ file: URL) throws {
        let host = ViewerWindowController()
        defer { host.close() }
        host.showWindow(nil)
        let source = HostLibrary()
        try enterLibrary(host, source)
        let library = host.contentViewController
        guard let photos = library as? SystemPhotoLibraryViewController, let window = host.window,
              let frameView = window.contentView?.superview else { throw Failure("missing library window chrome") }
        source.loadCompletion?([], FakeAssets(count: 2))
        try expect(window.appearance?.name == .darkAqua, "Photos uses the dark viewer appearance")
        window.setContentSize(NSSize(width: 640, height: 420))
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: photos)
        let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(window.standardWindowButton)
        try expect(lights.count == 3, "missing a native traffic light")
        for control in lights + [photos.albums, photos.tools.sort, photos.tools.pickFilter, photos.tools.search,
                                 photos.tools.info, photos.tools.pin, photos.tools.share] {
            let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
            let target = frameView.hitTest(point)
            try expect(target === control || target?.isDescendant(of: control) == true,
                       "the production window intercepted \(control.identifier?.rawValue ?? control.className)")
        }
        host.open(file)
        try expect(window.appearance?.name == .darkAqua, "returning to folder restores its viewing appearance")
        try wait("folder did not replace active library") { shows(host, file) }
        try checkStopped(source, retaining: library)
        try expect(host.contentViewController is ViewerViewController && shows(host, file),
                   "late library callback displaced folder")
    }

    private static func closeDuringAuthorization() throws {
        let host = ViewerWindowController()
        host.showWindow(nil)
        let source = HostLibrary()
        host.openSystemLibrary(using: source)
        host.close()
        try source.reply(.allowed)
        try drainMainQueue()
        try expect(!(host.contentViewController is SystemPhotoLibraryViewController) && source.loadCount == 0
                   && host.window?.isVisible != true, "late permission reopened a closed session")
    }

    private static func closeDuringLoad() throws {
        let host = ViewerWindowController()
        host.showWindow(nil)
        defer { if host.window?.isVisible == true { host.close() } }
        let source = HostLibrary()
        try enterLibrary(host, source)
        let library = host.contentViewController
        host.close()
        try checkStopped(source, retaining: library)
        try expect(host.window?.isVisible != true, "late load reopened window")
    }

    private static func checkStopped(_ source: HostLibrary, retaining library: NSViewController?) throws {
        try withExtendedLifetime(library) {
            try wait("host never stopped the source") { source.stops > 0 }
            let loads = source.loadCount
            let requests = source.requests
            guard let lateLoad = source.loadCompletion else { throw Failure("no in-flight load") }
            lateLoad([], HostAssets())
            source.lastObserver?()
            try drainMainQueue()
            try expect(source.requests == requests && source.loadCount == loads,
                       "detached library performed work after a late callback")
        }
    }

    private final class HostLibrary: SystemLibraryProviding {
        var permission = LibraryPermission.unknown
        var authorization: ((LibraryPermission) -> Void)?
        var loadCompletion: (([LibraryAlbum], LibraryAssets) -> Void)?
        var lastObserver: (() -> Void)?
        var fullImage: ((LibraryImageResult) -> Void)?
        var loadCount = 0
        var requests: Int32 = 0
        var stops = 0

        var authorizations = 0
        func isCurrent(_ item: LibraryImageItem) -> Bool { permission == .allowed }
        func authorize(_ completion: @escaping (LibraryPermission) -> Void) {
            authorizations += 1
            authorization = completion
        }
        func reply(_ result: LibraryPermission) throws {
            guard let completion = authorization else { throw Failure("host did not request permission") }
            authorization = nil
            permission = result
            completion(result)
        }
        func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
            loadCount += 1
            loadCompletion = completion
        }
        func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                     resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
            if size == PHImageManagerMaximumSize { fullImage = { completion($0, nil) } }
            requests += 1
            return requests
        }
        func cancel(_ request: Int32) {}
        func observe(_ changed: @escaping (Set<String>?) -> Void) { lastObserver = { changed(nil) } }
        func stop() { stops += 1 }
    }

    private struct HostAssets: LibraryAssets {
        let count = 1
        func item(at index: Int) -> LibraryImageItem {
            LibraryImageItem(id: "fixture", pixelSize: CGSize(width: 24, height: 16), modificationDate: nil)
        }
        func index(of id: String) -> Int? { id == "fixture" ? 0 : nil }
    }
}

@MainActor private weak var simulatedKeyWindow: NSWindow?

private var hostSelectionKey: UInt8 = 0

private extension NSOpenPanel {
    @objc func hostFixtureURL() -> URL? {
        (objc_getAssociatedObject(self, &hostSelectionKey) as? URL) ?? hostFixtureURL()
    }

    @objc func hostFixtureURLs() -> [URL] {
        if let url = objc_getAssociatedObject(self, &hostSelectionKey) as? URL { return [url] }
        return hostFixtureURLs()
    }
}

private extension NSApplication {
    @objc func hostTestKeyWindow() -> NSWindow? { simulatedKeyWindow }
}
#endif
