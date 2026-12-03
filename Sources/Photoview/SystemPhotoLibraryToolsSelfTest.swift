#if DEBUG
import AppKit
import os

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
        let rejectedValidations = OSAllocatedUnfairLock(initialState: [LibraryImageItem]?.none)
        nonisolated func validateCurrent(_ item: LibraryImageItem) throws {
            try rejectedValidations.withLock { calls in
                guard calls != nil else { return }
                calls?.append(item)
                throw CocoaError(.fileReadNoPermission)
            }
        }
        var cancelledInfo: Set<Int> = []
        var cancelledShares: Set<Int> = []

        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void {
            let index = info.count
            info.append((item, completion))
            return { self.cancelledInfo.insert(index) }
        }

        func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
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
        // A strict subset needs only metadata, in visible order, regardless of click order.
        source.loads.last?.finish([], SortedAssets(ids: ["first", "middle", "last"]))
        let batchStrip = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? FilmstripView }.first
        batchStrip?.collectionView.onClick?(2, .command)
        viewer.copyFileNames(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        check(details.info.last?.item.id == "first", "selection names start with the first visible member")
        details.info.last?.finish(info("first.jpg"))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        check(details.info.last?.item.id == "last", "selection names fetch the next selected member only")
        details.info.last?.finish(info("last.jpg"))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        check(board.string(forType: .string) == "first.jpg\nlast.jpg", "selected names reach the private board in display order")
        viewer.copyFileNames(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        details.info.last?.finish(info("revoked.jpg"))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let finalName = details.info.last
        batchStrip?.collectionView.onClick?(2, [])
        viewer.copyFileNames(nil)
        finalName?.finish(info("old request.jpg"))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        check(board.string(forType: .string) == "first.jpg\nlast.jpg", "older batch cannot publish after a newer copy starts")
        details.info.last?.finish(info("new.jpg"))
        check(board.string(forType: .string) == "new.jpg", "new single-photo copy publishes after superseding the batch")
        viewer.selectAll(nil)
        for action in [viewer.shareCurrent, viewer.exportAs] {
            let count = details.shares.count
            action(nil)
            check(window.attachedSheet != nil && details.shares.count == count,
                  "whole-library commands confirm scope and count before requesting resources")
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        }
        batchStrip?.collectionView.onClick?(0, [])
        details.info.removeAll()
        details.cancelledInfo.removeAll()
        source.changed?()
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
        // Filmstrip commands are routed through the context dispatcher; the wrapped action identifies them.
        if let name = inside?.items.first(where: { LibraryContextTarget.command(#selector(viewer.copyFileNames(_:)), in: $0) }),
           let copyImage = inside?.items.first(where: { LibraryContextTarget.command(#selector(viewer.copyImage(_:)), in: $0) }) {
            viewer.copyFileNames(name)
            check(details.info.last?.item.id == "one", "context filename uses the clicked asset")
            details.info.last?.finish(info("inside.heic"))
            check(board.string(forType: .string) == "inside.heic", "context filename reaches the private pasteboard")
            let canvasCommand = NSMenuItem()
            canvasCommand.representedObject = viewer.displayedAsset
            viewer.copyFileNames(canvasCommand)
            let canvasName = details.info.last
            viewer.copyAllText(nil)
            viewer.copyImage(nil)
            _ = strip?.collectionView.onContextMenu?(0)
            canvasName?.finish(info("canvas.heic"))
            check(board.string(forType: .string) == "canvas.heic", "reopening context does not cancel a pending canvas copy")
            guard let currentCommand = strip?.collectionView.onContextMenu?(0)?.items.first(where: {
                LibraryContextTarget.command(#selector(viewer.copyImage(_:)), in: $0)
            }) else {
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
        // Filmstrip commands are routed through the context dispatcher; the wrapped action identifies them.
        if let oldCommand = oldMenu?.items.first(where: { LibraryContextTarget.command(nameAction, in: $0) }),
           let newCommand = newMenu?.items.first(where: { LibraryContextTarget.command(nameAction, in: $0) }) {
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

    private static func retainedExportMenus(check: (Bool, String) -> Void) {
        let initial = SortedAssets(ids: ["A", "B"], revision: Date(timeIntervalSinceReferenceDate: 1))
        let replacements = [SortedAssets(ids: ["B"], revision: initial.revision),
                            SortedAssets(ids: initial.ids, revision: Date(timeIntervalSinceReferenceDate: 2))]
        for replacement in replacements {
            for action in [#selector(ViewerViewController.exportAs(_:)), #selector(ViewerViewController.showExportPresets(_:))] {
                let source = FakeLibrary(), details = Details()
                let viewer = SystemPhotoLibraryViewController(source: source, details: details)
                let window = NSWindow(contentViewController: viewer)
                defer { viewer.stop(); window.orderOut(nil) }
                source.loads.last?.finish([], initial)
                let strip = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? FilmstripView }.first
                guard let menu = strip?.collectionView.onContextMenu?(0), let command = menu.items.first(where: {
                    ($0.representedObject as? LibraryContextTarget)?.action == action
                }), let dispatch = command.action else {
                    check(false, "missing thumbnail export command \(action)"); continue
                }
                check(viewer.validateMenuItem(command), "current thumbnail command enables \(action)")
                source.changed?()
                check(!viewer.validateMenuItem(command), "thumbnail \(action) disabled during revision refresh")
                _ = NSApp.sendAction(dispatch, to: command.target, from: command)
                check(details.shares.isEmpty && viewer.photoExport == nil, "unvalidated thumbnail \(action) issued a provider request")
                source.loads.last?.finish([], initial)
                check(viewer.validateMenuItem(command), "matching snapshot restores thumbnail \(action)")
                source.changed?()
                source.loads.last?.finish([], replacement)
                check(!viewer.validateMenuItem(command), "obsolete thumbnail command disables \(action) for \(replacement.ids)")
                _ = NSApp.sendAction(dispatch, to: command.target, from: command)
                check(details.shares.isEmpty && viewer.photoExport == nil, "obsolete thumbnail \(action) issued a provider request")
                let main = NSMenuItem(title: "", action: action, keyEquivalent: "")
                check(viewer.validateMenuItem(main), "main menu enables \(action) for the new selection")
                _ = NSApp.sendAction(action, to: viewer, from: main)
                check(details.shares.map(\.item) == [replacement.item(at: 0)], "main menu requests the current revision")
            }
        }
    }

    private static func nativeShareLifecycle(in directory: URL, check: (Bool, String) -> Void) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 160), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let anchor = NSButton(title: "Share fixture", target: nil, action: nil)
        window.contentView = anchor
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let cancelled = try ShareFixture(in: directory)
        let dismiss = LibrarySharePresentation.present([cancelled.url], from: anchor, completion: cancelled.finish)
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
        retainedExportMenus(check: check)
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
        let exportAction = #selector(ViewerViewController.exportAs(_:))
        check(viewer.responds(to: exportAction), "active library viewer handles File > Export As")
        let menu = viewer.contextMenu(for: shifted.item(at: 1))
        for action in [#selector(ViewerViewController.revealInFinder(_:)), #selector(ViewerViewController.openInEditor(_:)),
                       #selector(ViewerViewController.setWallpaper(_:))] {
            check(viewer.responds(to: action), "library handles \(action) in the active window")
            check(menu.items.contains { ($0.representedObject as? LibraryContextTarget)?.action == action && $0.target === viewer },
                  "context menu offers \(action) on the library copy")
        }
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
        viewer.presentShare = { url, _, finish in presentations.append(contentsOf: url); finishPresentation = finish; return {} }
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
            let exportMenu = NSMenuItem(title: "", action: exportAction, keyEquivalent: "")
            check(!viewer.validateMenuItem(exportMenu), "draft disables Export As")
            _ = NSApp.sendAction(exportAction, to: viewer, from: exportMenu)
            check(viewer.photoExport == nil && details.shares.count == beforeSave, "Export As preserves the unsaved draft")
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
            func wait(_ condition: () -> Bool) -> Bool {
                let deadline = Date(timeIntervalSinceNow: 5)
                while !condition() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
                return condition()
            }
            viewer.exportAs(nil)
            let cloud = details.shares.last
            viewer.navigateForward(nil)
            let late = try export()
            cloud?.finish(.success(late))
            check(viewer.photoExport == nil && !manager.fileExists(atPath: late.path), "navigation cancels cloud export and cleans late data")
            viewer.navigateBackward(nil)
            let parent = scratch.appendingPathComponent("prepared")
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let prepared = parent.appendingPathComponent("Camera.jpg")
            ExportSelfTest.makeSource(prepared)
            let corners = ExportSelfTest.corners(prepared, transform: true)
            let output = scratch.appendingPathComponent("Camera-resized.jpg")
            viewer.exportDirectory = scratch
            viewer.resizeAs(nil)
            guard let pending = details.shares.last, pending.item.modificationDate == version else {
                check(false, "resize requests the saved edit revision"); return failures
            }
            pending.finish(.success(prepared))
            guard let sheet = viewer.photoExport?.sheet else { check(false, "missing library resize sheet"); return failures }
            check(sheet.panel.directoryURL?.standardizedFileURL != parent.standardizedFileURL && sheet.accessory.options.options.maxLongEdge != nil,
                  "resize opens a destination separate from the staged rendition with resize enabled")
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            source.loads.last?.finish([], SortedAssets(ids: shifted.ids, revision: version))
            check(viewer.photoExport?.sheet === sheet, "reactivation preserves the sheet for the same revision")
            let library = scratch.appendingPathComponent("Synthetic.photoslibrary")
            let alias = scratch.appendingPathComponent("folder-link")
            try manager.createDirectory(at: library, withIntermediateDirectories: false)
            try manager.createSymbolicLink(at: alias, withDestinationURL: library)
            for forbidden in [parent, library, alias] {
                do {
                    try sheet.accessory.panel(sheet.panel, validate: forbidden.appendingPathComponent("output.jpg"))
                    check(false, "private staging and Photos package paths are refused")
                } catch { check(true, "forbidden destination is rejected") }
            }
            let conflict = scratch.appendingPathComponent("conflict.jpg")
            let occupant = Data("competing output".utf8)
            try sheet.accessory.panel(sheet.panel, validate: conflict)
            try occupant.write(to: conflict)
            let rejected = ImageExporter.exportCopy(from: prepared, to: conflict, uti: "public.jpeg", quality: 80,
                                                    options: ExportOptions(), confirmed: sheet.accessory.confirmedDestination) { $0 }
            check(rejected == nil && (try? Data(contentsOf: conflict)) == occupant, "a file appearing after panel approval survives")
            do {
                try sheet.accessory.panel(sheet.panel, validate: conflict)
                check(false, "library save requires an unused filename")
            } catch { check((try? Data(contentsOf: conflict)) == occupant, "existing library export remains intact") }
            let staleOutput = ImageExporter.exportCopy(from: prepared, to: conflict, uti: "public.jpeg", quality: 80,
                                                 options: ExportOptions(maxLongEdge: 64), validateBeforePublishing: {
                throw CocoaError(.fileNoSuchFile)
            }, render: { $0 })
            check(staleOutput == nil && (try? Data(contentsOf: conflict)) == occupant, "failed version validation preserves the existing output")
            sheet.accessory.options.apply(ExportOptions(stripGPS: true, maxLongEdge: 300))
            guard wait({ sheet.panel.url?.resolvingSymlinksInPath().path == output.resolvingSymlinksInPath().path }) else {
                check(false, "save panel selected fixture directory"); return failures
            }
            try sheet.accessory.panel(sheet.panel, validate: output)
            window.endSheet(sheet.panel, returnCode: .OK)
            check(wait { viewer.photoExport == nil }, "confirmed export completes")
            let props = ExportSelfTest.props(output)
            check(ExportSelfTest.size(output) == (200, 300) && ExportSelfTest.close(corners, ExportSelfTest.corners(output, transform: false)),
                  "saved rotated rendition exports upright with resized dimensions and all four corners")
            check((props[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1 && props[kCGImagePropertyGPSDictionary as String] == nil &&
                  ExportSelfTest.sub(props, kCGImagePropertyTIFFDictionary)[kCGImagePropertyTIFFMake as String] as? String == "TESTCAM" &&
                  (props[kCGImagePropertyProfileName as String] as? String)?.contains("P3") == true &&
                  (try? Data(contentsOf: output))?.range(of: Data("ICC_PROFILE".utf8)) != nil, "embedded P3, camera metadata and GPS removal on export")
            check(wait { !manager.fileExists(atPath: prepared.path) }, "confirmed export releases staged source")
            let preserved = try Data(contentsOf: output)
            viewer.exportAs(nil)
            let cancelled = try export()
            details.shares.last?.finish(.success(cancelled))
            viewer.photoExport?.sheet?.cancel()
            check(wait { viewer.photoExport == nil && !manager.fileExists(atPath: cancelled.path) } && (try? Data(contentsOf: output)) == preserved,
                  "cancel dismisses the panel, releases the stage and preserves existing output")
            let deniedDirectory = scratch.appendingPathComponent("denied-export", isDirectory: true)
            try manager.createDirectory(at: deniedDirectory, withIntermediateDirectories: false)
            let deniedStage = scratch.appendingPathComponent("denied-source", isDirectory: true)
            try manager.createDirectory(at: deniedStage, withIntermediateDirectories: false)
            let deniedSource = deniedStage.appendingPathComponent("Camera.jpg")
            ExportSelfTest.makeSource(deniedSource)
            viewer.exportDirectory = deniedDirectory
            viewer.exportAs(nil)
            guard let deniedRequest = details.shares.last else { check(false, "missing export request"); return failures }
            deniedRequest.finish(.success(deniedSource))
            guard let deniedSheet = viewer.photoExport?.sheet else { check(false, "missing rejection fixture sheet"); return failures }
            let ready = wait {
                let directory = deniedSheet.panel.url?.deletingLastPathComponent().resolvingSymlinksInPath()
                return window.attachedSheet === deniedSheet.panel && directory?.path == deniedDirectory.resolvingSymlinksInPath().path
            }
            guard ready, let deniedOutput = deniedSheet.panel.url else { check(false, "missing isolated save destination"); return failures }
            // Simulate loss of access after the rendition was staged and the save panel opened.
            details.rejectedValidations.withLock { $0 = [] }
            try deniedSheet.accessory.panel(deniedSheet.panel, validate: deniedOutput)
            window.endSheet(deniedSheet.panel, returnCode: .OK)
            check(wait { viewer.photoExport == nil }, "rejected export completes")
            check(deniedRequest.item.id == "3" && deniedRequest.item.modificationDate == version &&
                  details.rejectedValidations.withLock { $0 == [deniedRequest.item] }, "final validation receives the originating revision")
            let remainingFiles = try manager.contentsOfDirectory(atPath: deniedDirectory.path)
            check(!manager.fileExists(atPath: deniedOutput.path) && remainingFiles.isEmpty, "rejected export leaves no destination or publication stage")
            check(wait { !manager.fileExists(atPath: deniedStage.path) }, "rejected export releases prepared rendition directory")
            try nativeShareLifecycle(in: scratch, check: check)
        } catch { check(false, "could not prepare the synthetic share file") }
        NSLog("LIBRARYTOOLSTEST summary %d checks, %d failures", checks, failures)
        return failures
    }
}
#endif
