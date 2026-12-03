#if DEBUG
import AppKit

@MainActor
enum SystemPhotoLibraryToolsSelfTest {
    private struct SortedAssets: LibraryAssets {
        let ids: [String]
        var revision: Date? = nil
        var count: Int { ids.count }
        func item(at index: Int) -> LibraryImageItem {
            LibraryImageItem(id: ids[index], pixelSize: CGSize(width: 24, height: 16), modificationDate: revision)
        }
        func index(of id: String) -> Int? { ids.firstIndex(of: id) }
    }

    private final class Details: LibraryDetailsProviding {
        var info: [(item: LibraryImageItem, finish: (LibraryPhotoDetails?) -> Void)] = []
        var shares: [(item: LibraryImageItem, finish: (Result<URL, Error>) -> Void)] = []
        var cancelledInfo: Set<Int> = []
        var cancelledShares: Set<Int> = []

        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void {
            let index = info.count
            info.append((item, completion))
            return { self.cancelledInfo.insert(index) }
        }

        func share(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
            let index = shares.count
            shares.append((item, completion))
            return { self.cancelledShares.insert(index) }
        }
    }

    private final class Editor: LibraryEditingProviding {
        let image: CGImage
        var preparedID: String?
        var finishSave: ((Result<Void, Error>) -> Void)?

        init(image: CGImage) { self.image = image }
        func prepare(item: LibraryImageItem, progress: @escaping (Double) -> Void,
                     completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void {
            preparedID = item.id
            completion(.success(LibraryEditingInput(image: image)))
            return {}
        }
        func save(input: LibraryEditingInput, image: CGImage, completion: @escaping (Result<Void, Error>) -> Void) {
            finishSave = completion
        }
    }

    private final class ShareFixture {
        let url: URL
        private(set) var completions = 0
        init(in directory: URL) throws {
            url = directory.appendingPathComponent(UUID().uuidString + ".txt")
            try Data("Synthetic share fixture".utf8).write(to: url)
        }
        var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
        func finish() {
            completions += 1
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func clipboardActions(image: CGImage, check: @escaping (Bool, String) -> Void) {
        let source = FakeLibrary(), details = Details()
        let viewer = SystemPhotoLibraryViewController(source: source, details: details)
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                checkClipboard(viewer, window: window, source: source, details: details, image: image, check: check)
            }
        } catch { check(false, "cannot activate the private copy fixture: \(error)") }
    }

    private static func checkClipboard(_ viewer: SystemPhotoLibraryViewController, window: NSWindow,
                                       source: FakeLibrary, details: Details, image: CGImage,
                                       check: @escaping (Bool, String) -> Void) {
        let board = NSPasteboard.withUniqueName()
        viewer.clipboard.pasteboard = board
        defer { board.releaseGlobally() }
        let initial = SortedAssets(ids: ["one", "two"])
        let updated = SortedAssets(ids: initial.ids, revision: Date())
        source.loads.last?.finish([], initial)
        func info(_ name: String?) -> LibraryPhotoDetails {
            LibraryPhotoDetails(filename: name, pixelSize: .zero, captureDate: nil, modificationDate: nil)
        }
        board.setString("keep", forType: .string)
        viewer.copyFileNames(nil)
        let staleName = details.info.last
        let strip = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? FilmstripView }.first
        strip?.collectionView.onClick?(1, .command)
        let inside = strip?.collectionView.onContextMenu?(0)
        let group = strip?.collectionView.selectionIndexPaths.map(\.item).sorted()
        check(group == [0, 1] && source.mainRequest?.asset == "two" && viewer.contextAsset?.id == "one"
              && viewer.orderedSelectionIDs == ["one", "two"], "right-click inside preserves group and displayed asset")
        if let name = inside?.items.first(where: { $0.action == #selector(viewer.copyFileNames(_:)) }),
           let copyImage = inside?.items.first(where: { $0.action == #selector(viewer.copyImage(_:)) }) {
            viewer.copyFileNames(name)
            check(details.info.last?.item.id == "one", "context filename uses the clicked asset")
            details.info.last?.finish(info("inside.heic"))
            check(board.string(forType: .string) == "inside.heic", "context filename reaches the private pasteboard")
            viewer.copyFileNames(nil)
            let canvasName = details.info.last
            viewer.copyAllText(nil)
            viewer.copyImage(nil)
            _ = strip?.collectionView.onContextMenu?(0)
            canvasName?.finish(info("canvas.heic"))
            check(board.string(forType: .string) == "canvas.heic", "reopening context does not cancel a pending canvas copy")
            guard let currentCommand = strip?.collectionView.onContextMenu?(0)?.items.first(where: { $0.action == copyImage.action }) else {
                check(false, "missing reopened context command"); return
            }
            viewer.copyImage(currentCommand)
            let target = source.mainRequest
            check(target?.asset == "one", "explicit context image asks for the clicked rendition")
            target?.finish(.image(image, final: true))
            check(board.data(forType: .tiff) != nil, "context Copy Image delivers the clicked pixels")
            let count = board.changeCount
            viewer.copyImage(currentCommand)
            source.staleAssetIDs.insert("one")
            source.mainRequest?.finish(.image(image, final: true))
            check(board.changeCount == count, "a changed off-canvas rendition cannot publish before its observer fires")
            source.staleAssetIDs.removeAll()
        } else { check(false, "missing context copy commands") }
        viewer.toggleSortReversed(nil)
        source.loads.last?.finish([], SortedAssets(ids: ["two", "one", "new"]))
        check(viewer.orderedSelectionIDs == ["two", "one"] && viewer.displayedAsset?.id == "two"
              && viewer.contextAsset?.id == "one", "sort updates ordered IDs and preserves display and context")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        check(strip?.collectionView.selectionIndexPaths.isEmpty == true && viewer.orderedSelectionIDs.isEmpty
              && viewer.displayedAsset == nil && viewer.contextAsset == nil, "scope refresh hides the old selection before validation")
        source.loads.last?.finish([], SortedAssets(ids: ["new", "one"]))
        check(strip?.collectionView.selectionIndexPaths.map(\.item) == [1] && source.mainRequest?.asset == "one",
              "narrowed permission restores a surviving selected ID before an unrelated neighbor")
        source.changed?()
        source.loads.last?.finish([], initial)
        strip?.collectionView.onClick?(0, [])
        board.clearContents()
        board.setString("keep", forType: .string)
        let baselineCount = details.info.count
        let contextStart = board.changeCount
        let oldMenu = strip?.collectionView.onContextMenu?(0)
        let newMenu = strip?.collectionView.onContextMenu?(1)
        let nameAction = #selector(viewer.copyFileNames(_:))
        if let oldCommand = oldMenu?.items.first(where: { $0.action == nameAction }),
           let newCommand = newMenu?.items.first(where: { $0.action == nameAction }) {
            viewer.copyFileNames(oldCommand)
            check(!viewer.validateMenuItem(oldCommand) && viewer.validateMenuItem(newCommand) && details.info.count == baselineCount,
                  "right-click selects its thumbnail and an old context command cannot copy a different asset")
        } else { check(false, "filmstrip copy commands missing") }
        staleName?.finish(info("wrong.png"))
        viewer.copyFileNames(nil)
        details.info.last?.finish(info(nil))
        check(staleName?.item.id == "one" && details.cancelledInfo.contains(0) && board.changeCount == contextStart,
              "navigation and an absent resource name preserve the clipboard")
        viewer.copyFileNames(nil)
        details.info.last?.finish(info("original.heic"))
        check(details.info.last?.item.id == "two" && board.string(forType: .string) == "original.heic", "copy original resource name")
        viewer.copyFileNames(nil)
        board.clearContents()
        board.setString("newer copy", forType: .string)
        details.info.last?.finish(info("late.heic"))
        let newer = board.changeCount
        let request = source.mainRequest
        request?.finish(.image(image, final: false))
        viewer.copy(nil)
        check(board.string(forType: .string) == "newer copy" && board.changeCount == newer, "degraded pixels and delayed names cannot replace a newer copy")
        request?.finish(.image(image, final: true))
        viewer.copy(nil)
        let pixels = board.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:))
        check(pixels?.pixelsWide == image.width && pixels?.pixelsHigh == image.height && board.string(forType: .fileURL) == nil,
              "standard Copy writes current full-size pixels")
        if TextRecognition.isAvailable {
            var deliver: (([String]) -> Void)?
            viewer.clipboard.recognize = { rendition, finish in
                check(rendition === image, "OCR uses the final current rendition")
                deliver = finish
            }
            let previousBinding = Shortcuts.combo(for: .copyText)
            Shortcuts.set(KeyCombo(keyCode: 109, chars: ""), for: .copyText)
            defer { Shortcuts.set(previousBinding, for: .copyText) }
            let canvas = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? ZoomableImageView }.first
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: "",
                                             charactersIgnoringModifiers: "", isARepeat: false, keyCode: 109) {
                canvas?.keyDown(with: event)
            }
            deliver?(["First line", "Second line"])
            check(board.string(forType: .string) == "First line\nSecond line", "copy all recognized lines in order")
            viewer.copyAllText(nil)
            let pending = deliver, previous = board.changeCount
            source.changed?()
            viewer.copyImage(nil)
            check(board.changeCount == previous, "pixels cannot be copied while Photos validates the selection")
            pending?(["revision awaiting validation"])
            check(board.changeCount == previous, "a Photos change invalidates delayed OCR before the new snapshot arrives")
            source.loads.last?.finish([], updated)
            pending?(["old revision"])
            check(board.changeCount == previous, "OCR from a previous revision of the same asset is ignored")
        }
        if #available(macOS 14, *), let liveText = viewer.clipboard.liveText {
            let sign = NSImage(size: NSSize(width: 500, height: 120), flipped: false) { bounds in
                NSColor.white.setFill()
                bounds.fill()
                ("Library Fixture" as NSString).draw(at: NSPoint(x: 24, y: 26), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 50), .foregroundColor: NSColor.black])
                return true
            }
            if let signImage = sign.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                window.orderFront(nil)
                source.mainRequest?.finish(.image(signImage, final: true))
                let overlay = liveText.debugOverlay
                let deadline = Date(timeIntervalSinceNow: 8)
                while overlay.text.isEmpty && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
                if let word = overlay.text.range(of: "Fixture") { overlay.selectedRanges = [word] }
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, characters: "c",
                                                 charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8) {
                    // Verify routing before dispatch: an unexpected field editor would write to the system pasteboard.
                    if NSApp.target(forAction: #selector(NSText.copy(_:))) as? SystemPhotoLibraryViewController === viewer {
                        check(NSApp.mainMenu?.performKeyEquivalent(with: event) == true, "Command-C dispatches from the Edit menu")
                    } else { check(false, "Command-C does not target the active library") }
                }
                check(board.string(forType: .string) == "Fixture", "standard Copy prefers the selected Live Text substring")
                viewer.copyImage(nil)
                check(board.data(forType: .tiff) != nil && overlay.selectedText == "Fixture", "explicit image copy preserves the text selection")
                if let selectionView = liveText.selectionView {
                    check(window.makeFirstResponder(selectionView), "focus VisionKit’s native text responder")
                    source.changed?()
                    check(window.firstResponder !== selectionView && !liveText.debugVisible,
                          "a refresh suspends native selection copy until Photos validates the asset")
                    check(NSApp.target(forAction: #selector(NSText.copy(_:))) as? NSView !== selectionView,
                          "native text responder cannot bypass suspended copy commands")
                    source.loads.last?.finish([], updated)
                    check(liveText.debugVisible && overlay.selectedText == "Fixture",
                          "validating the same revision restores the text selection")
                } else { check(false, "missing native text selection responder") }
            } else { check(false, "could not render synthetic Live Text sign") }
        }
        viewer.copyFileNames(nil)
        let closing = details.info.last, previous = board.changeCount
        viewer.stop()
        closing?.finish(info("closed.heic"))
        check(board.changeCount == previous, "closing the library drops pending copy")
    }

    private static func nativeShareLifecycle(in directory: URL, check: (Bool, String) -> Void) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 160), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let anchor = NSButton(title: "Share fixture", target: nil, action: nil)
        window.contentView = anchor
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let cancelled = try ShareFixture(in: directory)
        let dismiss = LibrarySharePresentation.present(cancelled.url, from: anchor, completion: cancelled.finish)
        check(window.isVisible && cancelled.exists && cancelled.completions == 0,
              "native picker keeps the file while awaiting a choice")
        dismiss()
        dismiss()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        check(!cancelled.exists && cancelled.completions == 1, "closing the unchosen native picker cleans up exactly once")

        var serviceInvocations = 0
        let service = NSSharingService(title: "Local fixture", image: NSImage(size: NSSize(width: 16, height: 16)),
                                       alternateImage: nil) { serviceInvocations += 1 }
        for succeeds in [true, false] {
            let export = try ShareFixture(in: directory)
            let picker = NSSharingServicePicker(items: [export.url])
            var owner: LibrarySharePresentation? = LibrarySharePresentation(picker: picker, completion: export.finish)
            weak var delegate = owner
            check(picker.delegate === owner, "native picker is connected to the presentation delegate")
            if succeeds {
                check(picker.delegate?.sharingServicePicker?(picker, delegateFor: service) === owner, "service requests its completion delegate")
                owner?.dismissIfUnchosen()
                check(export.exists && export.completions == 0, "delegate handoff protects the file before didChoose")
            }
            picker.delegate?.sharingServicePicker?(picker, didChoose: service)
            owner?.dismissIfUnchosen()
            owner = nil
            check(delegate != nil && export.exists && export.completions == 0,
                  "selected service retains its delegate and file after viewer dismissal")
            autoreleasepool {
                guard let callbacks = picker.delegate?.sharingServicePicker?(picker, delegateFor: service) else {
                    check(false, "selected service has no completion delegate"); return
                }
                let error = CocoaError(.userCancelled)
                if succeeds {
                    callbacks.sharingService?(service, didShareItems: [export.url])
                } else {
                    callbacks.sharingService?(service, didFailToShareItems: [export.url], error: error)
                }
                check(!export.exists && export.completions == 1, "service terminal callback releases its file")
                callbacks.sharingService?(service, didShareItems: [export.url])
                callbacks.sharingService?(service, didFailToShareItems: [export.url], error: error)
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            check(delegate == nil && export.completions == 1, "duplicate callbacks and deinit cannot repeat cleanup")
        }
        check(serviceInvocations == 0, "no sharing service was performed")
    }

    static func run() -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result { failures += 1; NSLog("LIBRARYTOOLSTEST FAIL %@", description) }
        }
        guard let image = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { return 1 }
        clipboardActions(image: image, check: check)
        let source = FakeLibrary(), details = Details(), editor = Editor(image: image)
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editor, details: details)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentViewController = viewer
        window.setContentSize(NSSize(width: 640, height: 420))
        let root = viewer.view
        defer { viewer.stop(); window.orderOut(nil) }
        func control<T: NSView>(_ type: T.Type, _ key: String, in view: NSView) -> T? {
            guard !view.isHidden else { return nil }
            if let match = view as? T, match.identifier?.rawValue == key { return match }
            for child in view.subviews { if let match = control(type, key, in: child) { return match } }
            return nil
        }
        func press(_ key: String) {
            guard let button = control(NSButton.self, key, in: root), button.isEnabled else {
                check(false, "missing enabled control " + key); return
            }
            check(button.sendAction(button.action, to: button.target), "toolbar or editor action dispatched: " + key)
        }
        func sort(_ key: Int) {
            let action = #selector(ViewerViewController.setSortKey(_:))
            let menu = viewer.buildSortMenu()
            guard let item = menu.items.first(where: { $0.action == action && $0.tag == key }) else {
                check(false, "sort choice missing from the toolbar menu"); return
            }
            check(item.target === viewer && NSApp.sendAction(action, to: item.target, from: item), "dispatch toolbar sort choice")
        }
        let initial = SortedAssets(ids: ["0", "4", "2", "1", "3"])
        source.loads.last?.finish([], initial)
        viewer.navigateForward(nil)
        viewer.navigateForward(nil)
        check(source.mainRequest?.asset == "2", "selection fixture starts at ID 2")
        sort(SortKey.name.rawValue)
        check(source.loads.last?.sort == LibrarySortOrder(key: .name), "name sort passed to the source")
        let oldSort = source.loads.last
        sort(SortKey.captureDate.rawValue)
        check(source.loads.last?.sort == LibrarySortOrder(key: .captureDate), "capture date sort passed to the source")
        let shifted = SortedAssets(ids: ["2", "3", "4", "0", "1"])
        source.loads.last?.finish([], shifted)
        let selectedAfterSort = source.mainRequest?.token
        oldSort?.finish([], initial)
        check(source.mainRequest?.token == selectedAfterSort && source.mainRequest?.asset == "2",
              "late sorted load cannot replace the selected asset")
        viewer.navigateForward(nil)
        check(source.mainRequest?.asset == "3", "sort preserved ID 2 at its new index before advancing")
        let reverse = #selector(ViewerViewController.toggleSortReversed(_:))
        check(NSApp.sendAction(reverse, to: viewer, from: nil), "reverse sort dispatch")
        check(source.loads.last?.sort == LibrarySortOrder(key: .captureDate, reversed: true), "reverse passed to source")
        source.loads.last?.finish([], shifted)
        sort(-1)
        check(source.loads.last?.sort.key == .libraryOrder, "default sort dispatches library order")
        source.loads.last?.finish([], shifted)
        source.mainRequest?.finish(.image(image, final: true))
        root.layoutSubtreeIfNeeded()

        let copyActions = [#selector(NSText.copy(_:)), #selector(ViewerViewController.copyFileNames(_:)),
                           #selector(ViewerViewController.copyImage(_:)), #selector(ViewerViewController.copyAllText(_:))]
        for action in copyActions {
            check(viewer.responds(to: action), "library viewer handles \(NSStringFromSelector(action))")
        }

        let keys = ["menu.sort", "menu.info", "menu.pin", "menu.share"]
        let controls = keys.compactMap { control(NSButton.self, $0, in: root) }
        check(controls.first?.action == #selector(viewer.showSortMenu(_:)) && controls.first?.target === viewer,
              "sort toolbar button opens this viewer’s sort menu")
        // AppKit lays out the bezel using its alignment rectangle. The outer
        // frame also includes focus-ring margins on the classic button style.
        let frames = controls.compactMap { button in
            button.superview?.convert(button.alignmentRect(forFrame: button.frame), to: root)
        }
        let hittable = controls.allSatisfy { button in
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            return root.hitTest(button.convert(center, to: root.superview)) === button
        }
        let ordered = zip(frames, frames.dropFirst()).allSatisfy { left, right in
            root.userInterfaceLayoutDirection == .rightToLeft ? right.maxX <= left.minX : left.maxX <= right.minX
        }
        check(root.bounds.width == 640 && hittable && frames.count == keys.count && frames.allSatisfy { !$0.isEmpty && root.bounds.contains($0) } && ordered,
              "four visible tools fit in order without overlap at 640 points: root=\(root.bounds), frames=\(frames)")
        press("menu.info")
        let obsolete = details.info.last
        viewer.navigateForward(nil)
        guard let current = details.info.last, current.item.id == "4", obsolete?.item.id == "3" else {
            check(false, "info requests track the selected asset"); return failures
        }
        func info(_ name: String) -> LibraryPhotoDetails {
            LibraryPhotoDetails(filename: name, pixelSize: CGSize(width: 24, height: 16),
                                captureDate: nil, modificationDate: nil)
        }
        func text() -> String {
            control(NSTextField.self, "photoLibrary.details", in: root)?.stringValue ?? ""
        }
        current.finish(info("Current-fixture.png"))
        obsolete?.finish(info("Obsolete-fixture.png"))
        check(text().contains("Current-fixture.png") && !text().contains("Obsolete-fixture.png") && !details.cancelledInfo.isEmpty,
              "late info cannot replace current metadata")
        viewer.navigateBackward(nil)
        let closing = details.info.last
        press("menu.info")
        closing?.finish(info("Closed-fixture.png"))
        check(closing?.item.id == "3" && text().isEmpty, "late metadata cannot reopen dismissed info")
        viewer.navigateForward(nil)

        var presentations: [URL] = []
        var finishPresentation: (() -> Void)?
        viewer.presentShare = { url, _, finish in presentations.append(url); finishPresentation = finish; return {} }
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("epicz-toolstest-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: scratch) }
        func export() throws -> URL {
            let parent = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let url = parent.appendingPathComponent("fixture.png")
            try Data([1, 2, 3]).write(to: url)
            return url
        }
        do {
            press("menu.share")
            let stale = details.shares.last
            viewer.navigateBackward(nil)
            let abandoned = try export()
            stale?.finish(.success(abandoned))
            check(stale?.item.id == "4" && !details.cancelledShares.isEmpty && presentations.isEmpty &&
                  !manager.fileExists(atPath: abandoned.deletingLastPathComponent().path),
                  "navigation cancels share and deletes a stale successful export")
            source.mainRequest?.finish(.image(image, final: true))
            press("menu.edit")
            press("menu.rotateCW")
            let shareAction = #selector(ViewerViewController.shareCurrent(_:))
            let shareMenu = NSMenuItem(title: "", action: shareAction, keyEquivalent: "")
            let beforeSave = details.shares.count
            check(!viewer.validateMenuItem(shareMenu), "unsaved draft disables Share")
            _ = NSApp.sendAction(shareAction, to: viewer, from: shareMenu)
            check(details.shares.count == beforeSave, "direct share action cannot export an unsaved draft")
            press("exp.preset.saveName")
            guard let saved = editor.finishSave else { check(false, "edit must reach explicit save"); return failures }
            saved(.success(()))
            let version = Date(timeIntervalSinceReferenceDate: 3000)
            source.loads.last?.finish([], SortedAssets(ids: shifted.ids, revision: version))
            source.mainRequest?.finish(.image(image, final: true))
            press("menu.share")
            guard let share = details.shares.last else { check(false, "missing share after save"); return failures }
            check(editor.preparedID == "3" && share.item.id == editor.preparedID && share.item.modificationDate == version,
                  "sharing after save requests the active asset and refreshed revision")
            let currentURL = try export()
            share.finish(.success(currentURL))
            check(presentations == [currentURL] && manager.fileExists(atPath: currentURL.path),
                  "picker receives the current saved export and retains it during presentation")
            share.finish(.success(currentURL))
            check(presentations == [currentURL] && manager.fileExists(atPath: currentURL.path),
                  "a duplicate completion cannot remove the export while the service still owns it")
            finishPresentation?()
            check(!manager.fileExists(atPath: currentURL.deletingLastPathComponent().path),
                  "picker completion removes the exported file and its private directory")
            try nativeShareLifecycle(in: scratch, check: check)
        } catch { check(false, "could not prepare the synthetic share file") }
        NSLog("LIBRARYTOOLSTEST summary %d checks, %d failures", checks, failures)
        return failures
    }
}
#endif
