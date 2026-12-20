#if DEBUG
import AppKit
import ImageIO
import os
import UniformTypeIdentifiers

@MainActor
enum SystemPhotoLibraryToolsSelfTest {
    static func runHostedTranslationCancellation() async -> Int32 {
        #if canImport(Translation)
        if #available(macOS 15, *) {
            // A detached host cannot supply a system session. Cancellation must still release it immediately.
            let anchor = NSView()
            let host = TranslationHost.host(in: anchor)
            var cancelled: Set<Int> = []
            func start(_ index: Int) -> Task<Void, Never> {
                Task { @MainActor in
                    do {
                        let _: Void = try await host.run(source: .init(identifier: "fr"), target: .init(identifier: "en")) { _ in }
                    } catch is CancellationError { cancelled.insert(index) }
                    catch { }
                }
            }
            let active = start(1)
            try? await Task.sleep(nanoseconds: 20_000_000)
            let queued = start(2)
            try? await Task.sleep(nanoseconds: 20_000_000)
            queued.cancel()
            try? await Task.sleep(nanoseconds: 100_000_000)
            let queuedReleased = cancelled == [2]
            active.cancel()
            let next = start(3)
            try? await Task.sleep(nanoseconds: 20_000_000)
            next.cancel()
            let deadline = Date(timeIntervalSinceNow: 1)
            while cancelled.count < 3 && Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let passed = queuedReleased && cancelled == [1, 2, 3]
            NSLog("LIBRARYTRANSLATIONHOSTTEST %@", passed ? "passed" : "FAIL: canceled work blocked the host")
            return passed ? 0 : 1
        }
        #endif
        return 0
    }

    private struct SortedAssets: LibraryAssets {
        let ids: [String]
        var revision: Date? = nil
        var videoIndex: Int? = nil
        var count: Int { ids.count }
        func item(at index: Int) -> LibraryImageItem {
            LibraryImageItem(id: ids[index], pixelSize: CGSize(width: 24, height: 16), modificationDate: revision,
                             media: index == videoIndex ? .video(duration: 3) : .photo)
        }
        func index(of id: String) -> Int? { ids.firstIndex(of: id) }
    }

    final class Details: LibraryDetailsProviding {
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
        var focus: [(item: LibraryImageItem, finish: (LibraryFocusFile?) -> Void)] = []
        var cancelledFocus: Set<Int> = []

        func prepareFocusFile(item: LibraryImageItem, completion: @escaping (LibraryFocusFile?) -> Void) -> () -> Void {
            let index = focus.count
            focus.append((item, completion))
            return { self.cancelledFocus.insert(index) }
        }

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
        func prepare(item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void {
            preparedID = item.id
            completion(.success(LibraryEditingInput(image: image)))
            return {}
        }
        func saveAsNew(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<String, Error>) -> Void) {
            completion(.failure(LibraryEditingError.notEditable))
        }
        func revert(item: LibraryImageItem, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
            completion(.failure(LibraryEditingError.notEditable))
        }
        func save(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
            finishSave = completion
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
        func waitForCopy(_ condition: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            return condition()
        }
        let batchStrip = viewer.strip
        let images = #selector(viewer.copySelectedImages(_:))
        func selectedImages(_ menu: NSMenu?) -> NSMenuItem? {
            menu?.items.first { LibraryContextTarget.command(images, in: $0) }
        }
        source.loads.last?.finish([], SortedAssets(ids: ["first", "middle", "last"], videoIndex: 1))
        check(selectedImages(viewer.canvas.menu) == nil, "single photo has no batch copy")
        viewer.selectAll(nil)
        check(selectedImages(batchStrip.collectionView.onContextMenu?(0)) == nil,
              "mixed selection cannot silently omit a video")
        source.changed?()
        source.loads.last?.finish([], SortedAssets(ids: ["first", "middle", "last"]))
        batchStrip.collectionView.onClick?(2, [])
        batchStrip.collectionView.onClick?(0, .command)
        func start(_ command: NSMenuItem) -> FakeLibrary.Request? {
            let count = source.requests.count
            viewer.performLibraryContextCommand(command)
            guard waitForCopy({ source.requests.count > count && source.mainRequest?.asset == "first" }),
                  let request = source.mainRequest, request.network, request.version == .current else {
                check(false, "multi-copy starts with the first selected saved rendition and allows cloud download")
                return nil
            }
            return request
        }
        let stripMenu = batchStrip.collectionView.onContextMenu?(2)
        guard let canvasCopy = selectedImages(viewer.canvas.menu), let stripCopy = selectedImages(stripMenu),
              let small = image.cropping(to: CGRect(x: 0, y: 0, width: 7, height: 5)) else {
            check(false, "missing selected image commands or fixture"); return
        }
        for command in [canvasCopy, stripCopy] {
            let index = command.menu?.index(of: command) ?? -1
            check(index > 0 && command.menu?.item(at: index - 1).map {
                LibraryContextTarget.command(#selector(viewer.copyImage(_:)), in: $0)
            } == true && viewer.validateMenuItem(command) && command.keyEquivalent.isEmpty &&
                  command.title == L10n.f("menu.copySelectedImages", "复制所选图片（共 %d 张）", 2),
                  "counted multi-copy follows Copy Image without taking its shortcut")
        }
        board.setString("untouched", forType: .string)
        let before = board.changeCount
        for failure in [LibraryImageResult.cloud, .failure] {
            start(canvasCopy)?.finish(.image(image, final: true))
            check(waitForCopy { source.mainRequest?.asset == "last" }, "batch advances to last selected photo")
            source.mainRequest?.finish(failure)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            check(board.changeCount == before, "cloud or failure leaves the previous board intact")
        }
        start(canvasCopy)?.finish(.image(image, final: true))
        check(waitForCopy { source.mainRequest?.asset == "last" }, "last photo pending during an earlier asset change")
        source.staleAssetIDs.insert("first")
        source.mainRequest?.finish(.image(small, final: true))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        check(board.changeCount == before, "a changed earlier rendition prevents publication of the entire batch")
        source.staleAssetIDs.removeAll()
        let cancelled = start(canvasCopy)
        let first = start(stripCopy)
        cancelled?.finish(.image(image, final: true))
        check(cancelled.map { source.cancelled.contains($0.token) } == true, "new copy cancels the pending image request")
        first?.finish(.image(image, final: false))
        check(source.mainRequest?.token == first?.token && board.changeCount == before, "degraded photo is not published")
        first?.finish(.image(small, final: true))
        check(waitForCopy { source.mainRequest?.asset == "last" }, "filmstrip copy follows display order")
        source.mainRequest?.finish(.image(image, final: true))
        check(waitForCopy { board.changeCount != before }, "complete selection published")
        let pasted = board.readObjects(forClasses: [NSImage.self]) as? [NSImage]
        check(pasted?.compactMap { $0.representations.first?.pixelsWide } == [7, image.width],
              "pasting returns both selected images in display order")
        let superseded = start(canvasCopy)
        board.clearContents()
        board.setString("external", forType: .string)
        superseded?.finish(.image(image, final: true))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        check(source.mainRequest?.token == superseded?.token && board.string(forType: .string) == "external",
              "a newer external copy stops the batch")
        let stale = start(canvasCopy)
        batchStrip.collectionView.onClick?(0, [])
        stale?.finish(.image(image, final: true))
        check(!viewer.validateMenuItem(canvasCopy) && board.string(forType: .string) == "external",
              "changing membership invalidates the retained canvas command")
        // A strict subset needs only metadata, in visible order, regardless of click order.
        batchStrip.collectionView.onClick?(2, .command)
        let firstRequest = details.info.count
        viewer.copyFileNames(nil)
        check(waitForCopy { details.info.count == firstRequest + 1 && details.info.last?.item.id == "first" },
              "selection names start with the first visible member")
        details.info.last?.finish(info("first.jpg"))
        check(waitForCopy { details.info.count == firstRequest + 2 && details.info.last?.item.id == "last" },
              "selection names fetch the next selected member only")
        details.info.last?.finish(info("last.jpg"))
        let orderedNames = "first.jpg\nlast.jpg"
        check(waitForCopy { board.string(forType: .string) == orderedNames },
              "selected names reach the private board in display order")
        let nextBatch = details.info.count
        viewer.copyFileNames(nil)
        check(waitForCopy { details.info.count == nextBatch + 1 && details.info.last?.item.id == "first" },
              "the second batch begins with the same ordered selection")
        details.info.last?.finish(info("revoked.jpg"))
        let staleRequest = nextBatch + 1
        check(waitForCopy { details.info.count == staleRequest + 1 && details.info.last?.item.id == "last" },
              "the second batch has a pending request to supersede")
        let finalName = details.info.last
        batchStrip.collectionView.onClick?(2, [])
        viewer.copyFileNames(nil)
        finalName?.finish(info("old request.jpg"))
        check(details.cancelledInfo.contains(staleRequest) && board.string(forType: .string) == orderedNames,
              "older batch cannot publish after a newer copy starts")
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
        batchStrip.collectionView.onClick?(0, [])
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
        let strip = viewer.strip
        strip.collectionView.onClick?(1, .command)
        let inside = strip.collectionView.onContextMenu?(0)
        let group = strip.collectionView.selectionIndexPaths.map(\.item).sorted()
        check(group == [0, 1] && source.mainRequest?.asset == "two" && viewer.contextAsset?.id == "one"
              && viewer.orderedSelectionIDs == ["one", "two"], "right-click inside preserves group and displayed asset")
        // Filmstrip commands are routed through the context dispatcher; the wrapped action identifies them.
        if let name = inside?.items.first(where: { LibraryContextTarget.command(#selector(viewer.copyFileNames(_:)), in: $0) }),
           inside?.items.contains(where: { LibraryContextTarget.command(#selector(viewer.copyImage(_:)), in: $0) }) == true {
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
            _ = strip.collectionView.onContextMenu?(0)
            canvasName?.finish(info("canvas.heic"))
            check(board.string(forType: .string) == "canvas.heic", "reopening context does not cancel a pending canvas copy")
            guard let currentCommand = strip.collectionView.onContextMenu?(0)?.items.first(where: {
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
        check(strip.collectionView.selectionIndexPaths.isEmpty == true && viewer.orderedSelectionIDs.isEmpty
              && viewer.displayedAsset == nil && viewer.contextAsset == nil, "scope refresh hides the old selection before validation")
        source.loads.last?.finish([], SortedAssets(ids: ["new", "one"]))
        check(strip.collectionView.selectionIndexPaths.map(\.item) == [1] && source.mainRequest?.asset == "one",
              "narrowed permission restores a surviving selected ID before an unrelated neighbor")
        source.changed?()
        source.loads.last?.finish([], initial)
        strip.collectionView.onClick?(0, [])
        board.clearContents()
        board.setString("keep", forType: .string)
        let baselineCount = details.info.count
        let contextStart = board.changeCount
        let oldMenu = strip.collectionView.onContextMenu?(0)
        let newMenu = strip.collectionView.onContextMenu?(1)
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
                let strip = viewer.strip
                guard let menu = strip.collectionView.onContextMenu?(0), let command = menu.items.first(where: {
                    ($0.representedObject as? LibraryContextTarget)?.action == action
                }), let dispatch = command.action else {
                    check(false, "missing thumbnail export command \(action)"); continue
                }
                check(viewer.validateMenuItem(command), "current thumbnail command enables \(action)")
                if action == #selector(ViewerViewController.exportAs(_:)) {
                    let main = NSMenuItem(title: "", action: action, keyEquivalent: "")
                    let button = viewer.canvas.superview?.subviews.compactMap { $0 as? ViewerActionBar }
                        .flatMap(\.browseButtons).first { $0.action == action }
                    check(viewer.validateMenuItem(main) && button?.isEnabled == true &&
                          button?.accessibilityLabel() == main.title && main.title == command.title,
                          "Photos thumbnail context, File menu and toolbar agree on the single-photo copy")
                    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                                         backing: .buffered, defer: false)
                    func waitForButton(enabled: Bool) {
                        let deadline = Date().addingTimeInterval(2)
                        while button?.isEnabled != enabled, Date() < deadline {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                        }
                    }
                    window.beginSheet(sheet)
                    waitForButton(enabled: false)
                    viewer.exportAs(nil)
                    check(window.attachedSheet === sheet && !viewer.validateMenuItem(main) && button?.isEnabled == false &&
                          viewer.photoExport == nil && details.shares.isEmpty,
                          "a Photos sheet blocks export from the menu, toolbar and command handler")
                    window.endSheet(sheet)
                    waitForButton(enabled: true)
                    check(window.attachedSheet == nil && viewer.validateMenuItem(main) && button?.isEnabled == true,
                          "closing a Photos sheet restores export in the menu and toolbar")
                }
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

    static func runShareTest(in directory: URL) -> Int32 {
        var checks = 0, failures: Int32 = 0
        do {
            try nativeShareLifecycle(in: directory) { passed, message in
                checks += 1
                if !passed { failures += 1; NSLog("SHARETEST FAIL %@", message) }
            }
        } catch { failures += 1; NSLog("SHARETEST FAIL %@", error.localizedDescription) }
        NSLog("SHARETEST summary %d checks, %d failures", checks, failures)
        return failures
    }

    private static func nativeShareLifecycle(in directory: URL, check: (Bool, String) -> Void) throws {
        let board = NSPasteboard.withUniqueName(), manager = FileManager.default
        defer { board.releaseGlobally() }
        func fixture(count: Int = 1) throws -> LibraryShareFiles {
            let stage = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            let urls = (1...count).map { stage.appendingPathComponent("Test photo \($0).jpg") }
            for url in urls { ExportSelfTest.makeSource(url) }
            if count == 1 { return LibraryShareFiles(urls: urls, owner: PreparedLibraryFile(urls[0])) }
            let batch = try LibraryBatchShareFiles()
            defer { try? manager.removeItem(at: stage) }
            return LibraryShareFiles(urls: try urls.map(batch.collect), owner: batch)
        }
        func exists(_ url: URL) -> Bool { manager.fileExists(atPath: url.path) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 140, height: 60),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var copied: [URL] = []
        for count in [1, 2] {
            var files: LibraryShareFiles? = try fixture(count: count)
            let urls = files!.urls
            var completions = 0
            var presentation: LibrarySharePresentation? = LibrarySharePresentation(files: files!, anchor: window.contentView!, pasteboard: board) { completions += 1 }
            files = nil
            presentation?.menu.performActionForItem(at: 0)
            presentation?.dismissIfUnchosen()
            presentation = nil
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
            check(completions == 1, "Copy completes immediately and exactly once")
            let types = board.pasteboardItems?.map(\.types) ?? []
            check(types.count == count && types.allSatisfy { $0.contains(.fileURL) && !$0.contains(.URL) }, "one file URL per photo")
            let read = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            check(read.map(\.standardizedFileURL) == urls.map(\.standardizedFileURL), "file-only reader sees names and selection order")
            for url in read {
                let output = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
                try manager.copyItem(at: url, to: output)
                check(ExportSelfTest.size(output).0 > 0, "consumer copies a decodable JPEG after closing the menu")
            }
            copied += urls
        }
        board.clearContents()
        board.setString("replacement", forType: .string)
        let change = board.changeCount, deadline = Date(timeIntervalSinceNow: 4)
        while copied.contains(where: exists), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        check(copied.allSatisfy { !exists($0) }, "replacing the clipboard releases all staged files")

        var cancelled: LibraryShareFiles? = try fixture()
        let cancelledURL = cancelled!.urls[0]
        var cancellations = 0
        let unchosen = LibrarySharePresentation(files: cancelled!, anchor: window.contentView!, pasteboard: board) { cancellations += 1 }
        cancelled = nil
        unchosen.dismissIfUnchosen(); unchosen.dismissIfUnchosen()
        unchosen.menu.performActionForItem(at: 0)
        check(cancellations == 1 && !exists(cancelledURL) && board.changeCount == change,
              "dismissal cleans up once and prevents a retained menu from copying")
        for succeeds in [true, false] {
            let service = NSSharingService(title: "Fixture", image: NSImage(size: .zero), alternateImage: nil) {}
            var files: LibraryShareFiles? = try fixture()
            let urls = files!.urls
            var completions = 0
            var presentation: LibrarySharePresentation? = LibrarySharePresentation(files: files!, anchor: window.contentView!, pasteboard: board) { completions += 1 }
            files = nil
            presentation?.menu.performActionForItem(at: 1)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            guard let picker = presentation?.picker,
                  let callbacks = picker.delegate?.sharingServicePicker?(picker, delegateFor: service) else {
                check(false, "Share opens the native picker with a service delegate"); continue
            }
            picker.delegate?.sharingServicePicker?(picker, didChoose: service)
            presentation?.dismissIfUnchosen()
            presentation = nil
            check(urls.allSatisfy(exists) && completions == 0, "selected service owns its files after menu dismissal")
            if succeeds { callbacks.sharingService?(service, didShareItems: urls) }
            else { callbacks.sharingService?(service, didFailToShareItems: urls, error: CocoaError(.userCancelled)) }
            callbacks.sharingService?(service, didShareItems: urls)
            picker.close()
            let deadline = Date(timeIntervalSinceNow: 3)
            while exists(urls[0]), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
            check(completions == 1 && !exists(urls[0]) && board.changeCount == change, "terminal callback cleans up once and preserves pasteboard")
        }

        for count in [1, 2] {
            var files: LibraryShareFiles? = try fixture(count: count)
            let urls = files!.urls
            let presentation = LibrarySharePresentation(files: files!, anchor: window.contentView!, pasteboard: board) {}
            files = nil
            presentation.menu.performActionForItem(at: 1)
            guard presentation.picker != nil else { check(false, "missing native picker"); continue }
            // Simulate the picker's URL-only clipboard payload on a private pasteboard, including a late publication.
            func publish() {
                let items = urls.map { url in
                    let item = NSPasteboardItem()
                    item.setString(url.absoluteString, forType: .URL)
                    return item
                }
                board.clearContents()
                board.writeObjects(items)
            }
            if count == 1 { publish() }
            else {
                presentation.dismissIfUnchosen()
                publish()
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            let read = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            check(read == urls && read.allSatisfy { ExportSelfTest.size($0).0 > 0 }, "native Copy's URL payload becomes readable Finder files")
            check(board.pasteboardItems?.allSatisfy { $0.types.contains(.fileURL) && !$0.types.contains(.URL) } == true,
                  "native clipboard handoff removes the bookmark representation")
            board.clearContents()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
            check(urls.allSatisfy { !exists($0) }, "native clipboard backing files cleaned after replacement")
        }

        var abandoned: LibraryShareFiles? = try fixture()
        let source = abandoned!.urls[0]
        let pickerOwner = LibrarySharePresentation(files: abandoned!, anchor: window.contentView!, pasteboard: board) {}
        abandoned = nil
        pickerOwner.menu.performActionForItem(at: 1)
        board.clearContents()
        let other = directory.appendingPathComponent("unrelated.jpg").absoluteString
        board.setString(other, forType: .URL)
        let otherChange = board.changeCount
        pickerOwner.dismissIfUnchosen()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.3))
        check(board.changeCount == otherChange && board.string(forType: .URL) == other && !exists(source),
              "native picker cancellation preserves an unrelated URL and releases the staged export")
    }

    private static func exerciseInfoWindows(_ check: (Bool, String) -> Void) {
        let saved = InfoLevel.current, auto = CaptionTranslation.autoTranslate
        defer { InfoLevel.current = saved; CaptionTranslation.autoTranslate = auto }
        InfoLevel.current = .common
        CaptionTranslation.autoTranslate = false
        let a = ViewerViewController(), b = ViewerViewController()
        let first = NSWindow(contentViewController: a), second = NSWindow(contentViewController: b)
        defer { a.stopFolderSession(); b.stopFolderSession(); first.orderOut(nil); second.orderOut(nil) }
        let local = a.exifPanel, follower = b.exifPanel
        local.isHidden = false
        follower.isHidden = false
        var info = PhotoInfo()
        info.caption = CaptionTranslation.sameLanguage("fr", CaptionTranslation.targetLanguage)
            ? "The harbor wakes just before the sun rises over the water." : "Le port se réveille au lever du soleil sur la mer."
        info.common = (1...30).map { ExifEntry(label: "Field", value: String($0)) }
        var requests: [(CaptionTranslation.Outcome) -> Void] = []
        var cancelled = 0
        for panel in [local, follower] {
            panel.captionReadiness = { _, _, ready in ready(.installed) }
            panel.requestCaptionTranslation = { _, _, _, _, _, finish in
                requests.append(finish)
                return { cancelled += 1 }
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-info.jpg")
        local.show(info, url: url, rating: 0, isVideo: false)
        follower.showLibraryInfo(info, isVideo: false, item: FakeAssets(count: 1).item(at: 0))
        let text = follower.debugFirstText
        second.makeFirstResponder(text)
        let range = NSRange(location: 2, length: 5)
        text?.setSelectedRange(range)
        a.toggleInfoLevel(nil)
        check(local.level == .all && follower.level == .common && InfoLevel.current == .common && follower.debugFirstText === text
              && text?.selectedRange() == range && second.firstResponder === text,
              "changing a window's Info level leaves the default and other caption intact")
        InfoLevel.current = .all
        check(follower.level == .all && InfoPanelView(frame: .zero).level == .all, "new and following panels use the saved default")
        InfoLevel.current = .common
        check(follower.level == .common && local.level == .all, "an explicit level survives subsequent Settings changes")
        guard CaptionTranslation.isAvailable else { return }
        let original = follower.debugFirstText
        second.makeFirstResponder(original)
        original?.setSelectedRange(range)
        follower.debugScrollToBottom()
        let offset = follower.debugScrollOffset
        follower.debugClickTranslate()
        requests.last?(.success(["Local translation"]))
        check(follower.debugFirstText === original && original?.selectedRange() == range && second.firstResponder === original
              && follower.debugScrollOffset == offset && follower.debugText.contains("Local translation"),
              "translation updates only its fields, preserving the original text, selection, scroll and responder")
        follower.debugClickTranslate()
        CaptionTranslation.autoTranslate = true
        check(local.debugTranslationState == "running" && follower.debugTranslationState == "idle",
              "identical captions do not share a manual hide override")
        let stale = requests.last
        let stamp = FolderWatcher.Stamp(modified: Date(timeIntervalSince1970: 300), size: 20, fileID: 2)
        local.show(info, url: url, rating: 0, isVideo: false, stamp: stamp)
        stale?(.success(["Old item"]))
        check(cancelled == 1 && local.debugTranslationState == "running" && !local.debugText.contains("Old item"),
              "a new version at the same URL with an identical caption starts a new generation")
        let ticket = local.debugHistogramTicket
        local.isHidden = true
        requests.last?(.success(["Hidden item"]))
        check(cancelled == 2 && ticket?.isCancelled == true && local.debugHistogramTicket == nil && local.debugTranslation == nil,
              "hiding folder Info cancels histogram and translation work")
        local.isHidden = false
        check(local.debugHistogramTicket != nil && local.debugTranslationState == "running", "unhiding restarts visible work")
        CaptionTranslation.autoTranslate = false
        check(cancelled == 3 && local.debugTranslationState == "idle", "opting out cancels automatic translation")
        let field = NSSearchField(frame: NSRect(x: 4, y: 4, width: 200, height: 24))
        field.stringValue = "current query"
        a.view.addSubview(field)
        first.makeFirstResponder(field)
        let editor = field.currentEditor()
        editor?.selectedRange = range
        local.debugClickTranslate()
        requests.last?(.success(["Current result"]))
        check(editor != nil && first.firstResponder === editor && editor?.selectedRange == range && local.debugText.contains("Current result"),
              "translation preserves the active search editor and its selection")
        var current = true
        local.show(info, url: url.appendingPathExtension("new"), rating: 0, isVideo: false) { current }
        local.debugClickTranslate()
        current = false
        requests.last?(.success(["Outdated result"]))
        check(!local.debugText.contains("Outdated result"), "stale translation cannot land while replacement metadata is pending")
        info.captionIsBoilerplate = true
        local.show(info, url: url.appendingPathExtension("camera"), rating: 0, isVideo: false)
        local.debugClickTranslate()
        requests.last?(.success(["Camera caption"]))
        check(local.debugText.contains("Camera caption"), "All shows the translation of a visible camera caption")
        local.setLevel(.common)
        check(local.debugTranslation == nil && !local.debugText.contains("Camera caption"),
              "Common excludes hidden camera captions from translation")
    }

    static func run() -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result { failures += 1; NSLog("LIBRARYTOOLSTEST FAIL %@", description) }
        }
        for (seconds, expected) in [(0.8, "0.8 s"), (0.6, "0.6 s"), (0.5, "1/2 s"), (1.0 / 125, "1/125 s"),
                                    (1.0, "1.0 s"), (1.3, "1.3 s"), (0.999, "0.999 s")] {
            check(ExifReader.shutterText(seconds, locale: Locale(identifier: "en_US")) == expected,
                  "shared folder and library shutter time for \(seconds)")
        }
        for invalid in [0, -1, Double.infinity, -.infinity, .nan] {
            check(ExifReader.shutterText(invalid) == nil, "invalid shutter time omitted")
        }
        check(ExifReader.shutterText(0.8, locale: Locale(identifier: "fr_FR")) == "0,8 s", "decimal seconds follow locale")
        guard let image = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { return 1 }
        exerciseInfoWindows(check)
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
            if key.hasPrefix("photoLibrary.browse.") { SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer) }
            else if !viewer.isEditingLibraryPhoto { SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer) }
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
        sort(SortKey.modified.rawValue)
        check(source.loads.last?.sort == LibrarySortOrder(key: .modificationDate), "modification date sort passed to the source")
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

        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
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
            control(InfoPanelView.self, "photoLibrary.details", in: root)?.debugText ?? ""
        }
        let previousMapProvider = LocationMap.provider
        let previousMapAuto = LocationMap.autoShow
        let previousAutoTranslate = CaptionTranslation.autoTranslate
        CaptionTranslation.autoTranslate = true
        LocationMap.autoShow = false
        var mapRequests: [(LocationMap.Request, (NSImage?) -> Void)] = []
        var mapCancellations = 0
        LocationMap.provider = { request, finish in
            mapRequests.append((request, finish))
            return { mapCancellations += 1 }
        }
        defer {
            CaptionTranslation.autoTranslate = previousAutoTranslate
            LocationMap.provider = previousMapProvider
            LocationMap.autoShow = previousMapAuto
        }
        func descendants(in view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            return [view] + view.subviews.flatMap { descendants(in: $0) }
        }
        func visibleMap() -> LocationMapView? {
            descendants(in: root).compactMap { $0 as? LocationMapView }.first
        }
        func visibleButton(_ title: String) -> NSButton? {
            descendants(in: root).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        var readiness: [(CaptionTranslation.Readiness) -> Void] = []
        var translationRequests: [(installed: Bool, finish: (CaptionTranslation.Outcome) -> Void)] = []
        var translationCancellations = 0
        if let panel = control(InfoPanelView.self, "photoLibrary.details", in: root) {
            panel.captionReadiness = { _, _, finish in readiness.append(finish) }
            panel.requestCaptionTranslation = { _, _, installed, _, _, finish in
                translationRequests.append((installed, finish))
                return { translationCancellations += 1 }
            }
        }
        let translateTitle = L10n.t("info.translate", "翻译")
        func clickTranslate() { visibleButton(translateTitle)?.performClick(nil) }
        check(visibleMap() == nil && mapRequests.isEmpty, "pending details do not add or request a map")
        var located = info("Current-fixture.png")
        located.location = (27.3471, -82.4975)
        let frenchTarget = CaptionTranslation.sameLanguage("fr", CaptionTranslation.targetLanguage)
        let captionSentence = frenchTarget ? "The harbor wakes just before the sun rises. " : "Le port se réveille au lever du soleil. "
        located.caption = String(repeating: captionSentence, count: 18)
        current.finish(located)
        obsolete?.finish(info("Obsolete-fixture.png"))
        let sourcePanel = InfoPanelView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        var sourced = PhotoInfo()
        sourced.title = "Embedded headline"
        sourced.titleLabel = L10n.t("exif.fileTitle", "文件标题")
        sourced.caption = "Photos library caption"
        sourced.captionLabel = L10n.t("exif.photosCaption", "Photos 说明")
        sourcePanel.showLibraryInfo(sourced, isVideo: false, item: current.item)
        let sourceLabels = descendants(in: sourcePanel).compactMap { $0.accessibilityLabel() }
        check(sourceLabels.contains(L10n.t("exif.fileTitle", "文件标题")) &&
              sourceLabels.contains(L10n.t("exif.photosCaption", "Photos 说明")),
                  "Photos and embedded title sources have distinct Info labels")
        check(sourcePanel.debugText.contains("Embedded headline") &&
              sourcePanel.debugText.contains("Photos library caption"),
              "Info keeps distinct embedded and Photos values")
        check(visibleMap()?.state == .placeholder && mapRequests.isEmpty,
              "a located photo shows the folder map placeholder without starting a request")
        source.mainRequest?.finish(.cloud)
        source.mainRequest?.progress(0.4)
        let progressText = L10n.f("photoLibrary.downloading", "正在下载… %d%%", 40)
        let previousAppearance = window.appearance
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            root.layoutSubtreeIfNeeded()
            if let panel = control(InfoPanelView.self, "photoLibrary.details", in: root),
               let map = visibleMap(), let caption = panel.debugFirstText {
                let frame = panel.convert(panel.bounds, to: root)
                let overflow = panel.debugOverflow
                let noticeFrame = descendants(in: root).compactMap { $0 as? NSTextField }
                    .first { $0.stringValue == progressText }?.superview.map { $0.convert($0.bounds, to: root) }
                check(noticeFrame.map { !frame.intersects($0) } == true,
                      "the download notice leaves the \(name.rawValue) info panel unobstructed")
                panel.debugScrollToBottom()
                let scroll = descendants(in: panel).compactMap { $0 as? NSScrollView }.first
                let mapFits = scroll.map { scroll in
                    let clip = scroll.contentView
                    return clip.bounds.contains(map.convert(map.bounds, to: clip))
                } ?? false
                check(root.bounds.width == 640 && root.bounds.contains(frame) && !frame.isEmpty
                      && overflow.visible > 0 && overflow.content > overflow.visible
                      && caption.bounds.width > 0 && caption.bounds.width <= panel.bounds.width
                      && mapFits
                      && map.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name,
                      "at 640 points the caption and map fit a scrollable \(name.rawValue) panel")
            } else { check(false, "missing caption or map in \(name.rawValue)") }
        }
        window.appearance = previousAppearance
        if let show = visibleButton(L10n.t("info.map.show", "显示地图")) {
            show.performClick(nil)
        }
        check(visibleMap()?.sessionAuto == false && mapRequests.count == 1 && mapRequests.first?.0.latitude == located.location?.latitude,
              "the Show Map button requests the selected photo’s coordinates")
        if CaptionTranslation.isAvailable {
            readiness.first?(.needsDownload)
            check(visibleButton(translateTitle)?.toolTip != nil && translationRequests.isEmpty,
                  "the Photos caption offers Translate with download disclosure and waits for a click")
            clickTranslate()
            check(translationRequests.count == 1 && translationRequests.first?.installed == false,
                  "the manual Translate action allows a language download")
        }
        check(text().contains("Current-fixture.png") && !text().contains("Obsolete-fixture.png") && !details.cancelledInfo.isEmpty,
              "late info cannot replace current metadata")
        viewer.navigateBackward(nil)
        let closing = details.info.last
        closing?.finish(info("No-location.png"))
        mapRequests.first?.1(NSImage(size: NSSize(width: 16, height: 16)))
        check(visibleMap() == nil && mapRequests.count <= 1 && mapCancellations == 1,
              "a photo without coordinates removes the map and rejects the previous map result")
        if CaptionTranslation.isAvailable {
            translationRequests.first?.finish(.success(["Obsolete translation"]))
            check(translationCancellations == 1 && !text().contains("Obsolete translation") && visibleButton(translateTitle) == nil,
                  "navigation cancels manual translation and ignores its late result")
        }
        viewer.navigateForward(nil)
        CaptionTranslation.autoTranslate = false
        if CaptionTranslation.isAvailable {
            var next = located
            next.location = nil
            next.caption = captionSentence + "42"
            details.info.last?.finish(next)
            readiness.last?(.installed)
            clickTranslate()
            check(translationRequests.count == 2 && translationRequests.last?.installed == true,
                  "manual translation of an installed language bypasses download")
            translationRequests.last?.finish(.interrupted)
            check(visibleButton(translateTitle) != nil, "a system-interrupted translation can be retried")
            clickTranslate()
            translationRequests.last?.finish(.success(["Current translation"]))
            check(text().contains("Current translation") && text().contains(captionSentence.trimmingCharacters(in: .whitespaces)),
                  "translation renders below the original caption")
            visibleButton(L10n.t("info.hideTranslation", "隐藏译文"))?.performClick(nil)
            check(!text().contains("Current translation") && visibleButton(translateTitle) != nil,
                  "Hide Translation restores the original caption and Translate action")
            viewer.navigateBackward(nil)
            next.caption = captionSentence + "2026"
            details.info.last?.finish(next)
            readiness.last?(.needsDownload)
            clickTranslate()
        }
        let detailCount = details.info.count
        press("menu.info")
        if CaptionTranslation.isAvailable {
            translationRequests.last?.finish(.success(["Dismissed translation"]))
            check(translationCancellations == 2 && translationRequests.count == 4 && text().isEmpty,
                  "dismissing the panel cancels a running manual translation and ignores its late result")
        }
        viewer.navigateForward(nil)
        press("menu.info")
        let pendingDismissal = details.info.last
        press("menu.info")
        pendingDismissal?.finish(located)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: LocationMap.debounce + 0.05))
        check(pendingDismissal?.item.id == "4" && text().isEmpty && visibleMap() == nil && mapRequests.count == 1,
              "a first metadata callback after dismissal cannot reopen info or request a map")
        viewer.navigateBackward(nil)
        viewer.navigateForward(nil)
        check(details.info.count == detailCount + 1 && mapRequests.count == 1,
              "navigation with a hidden info panel makes no metadata or map requests")
        press("menu.info")
        let beforeDisappearing = details.info.count
        source.changed?()
        viewer.viewWillDisappear()
        source.loads.last?.finish([], shifted)
        check(details.info.count == beforeDisappearing && visibleMap() == nil,
              "an in-flight library refresh cannot reopen or read details while the viewer disappears")
        viewer.viewDidAppear()
        check(details.info.count == beforeDisappearing + 1, "the reopened viewer refreshes details once")
        details.info.last?.finish(info("Peek-details.png"))
        source.mainRequest?.finish(.image(image, final: true))
        let beforePeek = details.info.count
        check(viewer.beginPeek() && text().isEmpty, "temporary preview hides the open details panel")
        viewer.endPeek()
        check(text().contains("Peek-details.png") && details.info.count == beforePeek,
              "leaving temporary preview restores the current details without another request")
        press("menu.info")

        if CaptionTranslation.isAvailable {
            CaptionTranslation.autoTranslate = true
            press("menu.info")
            var peekInfo = located
            peekInfo.caption = captionSentence + "2759"
            details.info.last?.finish(peekInfo)
            let pendingReadiness = readiness.last
            let beforeTranslation = translationRequests.count
            let beforeReadiness = readiness.count
            check(viewer.beginPeek(), "preview hides Info while translation readiness is pending")
            pendingReadiness?(.installed)
            check(translationRequests.count == beforeTranslation, "a hidden Photos Info panel cannot start automatic translation")
            viewer.endPeek()
            check(readiness.count == beforeReadiness + 1 && text().contains("2759"),
                  "returning from preview restores translation eligibility for the visible caption")
            press("menu.info")
            CaptionTranslation.autoTranslate = false
        }

        do {
            let requests = mapRequests.count
            LocationMap.autoShow = true
            press("menu.info")
            var newLocation = located
            newLocation.location = (51.1523, -73.8376)
            details.info.last?.finish(newLocation)
            check(visibleMap()?.state == .loading, "automatic Maps waits before sending the new coordinates")
            LocationMap.autoShow = false
            RunLoop.main.run(until: Date(timeIntervalSinceNow: LocationMap.debounce + 0.05))
            check(mapRequests.count == requests && visibleMap()?.state == .placeholder,
                  "turning off automatic Maps cancels a queued Photos coordinate request")
            press("menu.info")
        }

        let af = #selector(viewer.toggleAFPoint(_:))
        let afCommand = viewer.canvas.menu?.items.first { LibraryContextTarget.command(af, in: $0) }
        if let afCommand {
            viewer.toggleHistogram(nil)
            do {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) { viewer.performLibraryContextCommand(afCommand) }
            } catch { check(false, "could not activate the focus command fixture") }
            let obsolete = details.focus.last
            let token = details.focus.count - 1
            source.changed?()
            check(obsolete?.item.id == "4" && details.cancelledFocus.contains(token) && !viewer.validateMenuItem(afCommand),
                  "Photos scope revalidation cancels the pending AF read and disables its retained command")
            let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: fixture) }
            func focusFile(in directory: URL) throws -> URL {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent("synthetic.jpg")
                guard let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw CocoaError(.fileWriteUnknown) }
                let props = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifSubjectArea: [6, 4, 4, 4]]] as CFDictionary
                CGImageDestinationAddImage(writer, image, props)
                guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
                return file
            }
            do {
                let stale = try focusFile(in: fixture.appendingPathComponent("stale", isDirectory: true))
                obsolete?.finish(LibraryFocusFile(url: stale, orientation: .up))
                check(!FileManager.default.fileExists(atPath: stale.path) && !viewer.canvas.debugAFVisible,
                      "a staged AF result arriving while scope is unknown is discarded")
                source.loads.last?.finish([], shifted)
                let current = try focusFile(in: fixture.appendingPathComponent("current", isDirectory: true))
                details.focus.last?.finish(LibraryFocusFile(url: current, orientation: .right))
                let histogram = descendants(in: root).compactMap { $0 as? ViewerHistogramView }.first
                let deadline = Date(timeIntervalSinceNow: 2)
                while (!viewer.canvas.debugAFVisible || histogram?.histogram == nil) && Date() < deadline {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                }
                let afBounds = viewer.canvas.debugAFBounds
                let imageBounds = viewer.canvas.debugImageFrame
                let appliesOrientation = abs(afBounds.midX - imageBounds.width * 0.75) < 1
                    && abs(afBounds.midY - imageBounds.height * 0.25) < 1
                check(details.focus.count == token + 2 && viewer.canvas.debugAFVisible && histogram?.histogram != nil && appliesOrientation,
                      "a matching revision resumes oriented AF alongside the visible rendition histogram")
                if let original = viewer.canvas.unfilteredDisplayImage, let tinted = image.copy() {
                    let boxes = viewer.canvas.debugAFBounds
                    viewer.canvas.setLUTPreview(tinted, for: original)
                    check(details.focus.count == token + 2 && viewer.canvas.debugAFVisible && viewer.canvas.debugAFBounds == boxes,
                          "a changed LUT keeps the same AF boxes without rereading photo data")
                    viewer.canvas.setLUTPreview(nil, for: original)
                } else { check(false, "missing canvas source for the LUT and AF regression") }
                viewer.toggleAFPoint(nil)
                viewer.toggleHistogram(nil)
                let focusCount = details.focus.count
                viewer.requestImage(network: false)
                source.mainRequest?.finish(.image(image, final: false))
                viewer.toggleAFPoint(nil)
                check(details.focus.count == focusCount, "AF waits while Photos displays a degraded preview")
                source.mainRequest?.finish(.image(image, final: true))
                check(details.focus.count == focusCount + 1, "final rendition requests local focus data for the same asset")
                viewer.toggleAFPoint(nil)
            } catch { check(false, "stage synthetic AF source: \(error)") }
        } else { check(false, "missing revision-scoped AF command") }

        var presentations: [URL] = []
        var finishPresentation: (() -> Void)?
        viewer.presentShare = { files, _, finish in
            presentations.append(contentsOf: files.urls)
            finishPresentation = { withExtendedLifetime(files) { finish() } }
            return {}
        }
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
            press("photoLibrary.browse.edit")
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
            press("photoLibrary.edit.save")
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
            finishPresentation?(); finishPresentation = nil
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
            do {
                try sheet.accessory.panel(sheet.panel, validate: output)
                check(false, "a pending scope refresh cannot confirm a saved-rendition export")
            } catch { check(true, "a pending scope refresh blocks saved-rendition confirmation") }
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
