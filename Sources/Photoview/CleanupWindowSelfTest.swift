#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

@MainActor enum CleanupWindowSelfTest {
    private final class FocusButton: NSButton {
        override var acceptsFirstResponder: Bool { true }
        var keys = [UInt16]()
        override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
    }

    static func run(in fixtures: URL) async -> Int32 {
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            if !condition { failures += 1; NSLog("CLEANUP FAIL %@", label) }
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.makeKeyAndOrderFront(nil)
        let folder = FolderModel()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for i in 0..<bitmap.bytesPerPlane { bitmap.bitmapData?[i] = UInt8(truncatingIfNeeded: i * 17) }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do {
            for i in 0..<3 { try data.write(to: fixtures.appendingPathComponent("image-\(i).png")) }
            try Data().write(to: fixtures.appendingPathComponent("video.mp4"))
        } catch { return 1 }
        guard folder.open(url: fixtures) else { return 1 }
        let original = folder.current?.url
        var closed = 0
        let review = CleanupWindowController(parent: parent, source: .folder(folder)) { _ in closed += 1 }
        review.present()
        let start = review.run
        review.present()
        check(review.run === start, "repeat preserves session")
        let source = FakeLibrary()
        let photos = CleanupWindowController(parent: parent, source: .photos(source, FakeAssets(count: 2), "Search", nil, true)) { _ in closed += 1 }
        photos.present()
        if let content = photos.window?.contentView {
            let views = descendants(content)
            let reviewed = views.compactMap { $0 as? NSButton }.first { $0.title == CleanupSection.done.title }
            reviewed?.performClick(nil)
            check(photos.section == .done && !photos.isScanFinished && photos.rows.isEmpty, "empty review during an active scan")
            check(views.compactMap { $0 as? NSTextField }.contains {
                !$0.isHidden && $0.stringValue.contains(cleanupText("seen")) && $0.stringValue.contains(cleanupText("complete"))
            }, "empty reviewed section explains how to review while scanning")
        }
        let deadline = Date().addingTimeInterval(35)
        while !review.isScanFinished && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        check(review.run?.session.checked == 3 && review.run?.session.skippedVideos == 1, "folder skips standalone video")
        check(review.rows.count == 1 && review.rows.first?.ids.count == 3, "all three resources grouped")
        check(!source.requests.isEmpty && source.requests.allSatisfy { !$0.network }, "Photos is local only")
        photos.restart()
        photos.restart()
        let updated = Date()
        source.loads.last?.finish([], FakeAssets(count: 2, offset: 1, modificationDate: updated))
        source.loads.first?.finish([], FakeAssets(count: 2))
        if case let .photos(_, fresh, _, _, _) = photos.run?.source {
            check(fresh.count == 1 && fresh.item(at: 0).id == "1" && fresh.item(at: 0).modificationDate == updated,
                  "retry refreshes surviving search members and rejects late loads")
        } else { check(false, "retry obtains a Photos snapshot") }
        photos.finish(nil)
        source.requests.first?.finish(.cloud)
        check(photos.run?.stopped == true && closed == 1, "closing cancels reads and rejects late results")
        let library = SearchFakeLibrary()
        library.cleanupNamespace = "fixture"
        library.identity = { _ in LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: SHA256.hash(data: data))]) }
        let snapshot = FakeAssets(count: 41_097, modificationDate: Date(timeIntervalSince1970: 42))
        let photoIndex = CleanupIndex(root: fixtures.appendingPathComponent("photo-index"), retention: .forever)
        let libraryReview = CleanupLibraryReview(source: .photos(library, snapshot, "Photos", nil, false), index: photoIndex)
        var initial: CleanupWindowController? = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        let released = { [weak initial] in initial == nil }
        initial?.present()
        let image = LibraryImageResult.image(bitmap.cgImage!, final: true)
        while library.requests.isEmpty && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        library.requests.first?.finish(image)
        while library.requests.count < 2 && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        initial?.finish(nil)
        initial = nil
        library.requests.last?.finish(image)
        await Task.yield()
        check(released() && library.requests.count == 2, "red close releases the controller and stops new requests")
        let reopened = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        reopened.present()
        check(reopened.run?.session.checked == 1 && reopened.debugProgressText.contains("41097") &&
              reopened.debugProgressText.contains(L10n.f("cleanup.ui.reused", "已复用 %d 张", 1)), "restore progress immediately")
        func analysisRequests() -> [String] { library.requests.filter { $0.size.width == CleanupScanner.analysisMaxPixel }.map(\.asset) }
        while analysisRequests().count < 3 && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(snapshot.reads == snapshot.count && analysisRequests() == ["0", "1", "2"],
              "a stable library continues without rereading its prefix")
        reopened.run?.paused = true
        reopened.finish(nil)
        let paused = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        paused.present()
        check(paused.run === reopened.run && paused.run?.paused == true && paused.debugProgressText.contains(cleanupText("paused")),
              "a user-paused scan remains paused when reopened")
        paused.finish(nil)
        CleanupStorage.indexRevision = UUID()
        check(libraryReview.take() == nil && paused.run?.stopped == true, "clearing the index rejects the suspended snapshot")
        let fresh = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        fresh.present()
        check(fresh.run !== paused.run && fresh.run?.session.checked == 0, "rebuild after clearing the index")
        fresh.finish(nil)
        libraryReview.discard()
        check(fresh.run?.stopped == true, "leaving the scope cancels the scan")
        library.analysisResult = image
        let rescan = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        rescan.present()
        rescan.performReviewAction("full")
        let refreshed = FakeAssets(count: 2, modificationDate: Date(timeIntervalSince1970: 99))
        library.loads.last?.finish([], refreshed)
        let rescanDeadline = Date().addingTimeInterval(15)
        while !rescan.isScanFinished && Date() < rescanDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(rescan.run?.verified == 2, "full rescan replaces the viewer snapshot")
        rescan.finish(nil)
        check(libraryReview.source.count == refreshed.count, "activation compares the browser with the refreshed scope")
        let restored = CleanupWindowController(parent: parent, library: libraryReview) { _ in }
        restored.present()
        check(restored.run === rescan.run && restored.full && restored.run?.total == 2 && refreshed.reads == 2,
              "reopening after Verify All keeps the new scope and verification mode")
        restored.finish(nil)
        libraryReview.discard()
        let album = LibraryAlbum(id: "selection", title: "Selection")
        let albumReview = CleanupLibraryReview(source: .photos(library, refreshed, album.title, album, false), index: photoIndex)
        let scoped = CleanupWindowController(parent: parent, library: albumReview) { _ in }
        scoped.present()
        func scopePicker(_ controller: CleanupWindowController) -> NSPopUpButton? {
            guard let content = controller.window?.contentView else { return nil }
            return descendants(content).compactMap { $0 as? NSPopUpButton }.first { $0.action == #selector(CleanupWindowController.restart) }
        }
        scopePicker(scoped)?.selectItem(at: 1)
        scoped.restart()
        library.loads.last?.finish([album], FakeAssets(count: 4, modificationDate: updated))
        let scopeDeadline = Date().addingTimeInterval(15)
        while !scoped.isScanFinished && Date() < scopeDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        scoped.finish(nil)
        let expanded = CleanupWindowController(parent: parent, library: albumReview) { _ in }
        expanded.present()
        check(expanded.run === scoped.run && expanded.run?.total == 4 && scopePicker(expanded)?.indexOfSelectedItem == 1,
              "reopening resumes the whole library while retaining the original album choice")
        scopePicker(expanded)?.selectItem(at: 0)
        expanded.restart()
        check(library.loads.last?.album == album.id, "switching back requests the original album")
        expanded.finish(nil)
        albumReview.discard()
        guard let window = review.window else { return 1 }
        func key(_ code: UInt16, _ characters: String) {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                window.sendEvent(event)
            }
        }
        window.makeKeyAndOrderFront(nil)
        review.debugFocusFirst()
        let button = FocusButton()
        window.contentView?.addSubview(button)
        window.makeFirstResponder(button)
        key(49, " ")
        key(36, "\r")
        check(button.keys == [49, 36] && review.focused == nil, "focused control receives Space and Return")
        window.makeFirstResponder(review.grid)
        button.removeFromSuperview()
        if let decisions = review.decisions, let first = review.run?.photos.values.first {
            do { try decisions.setSeen(true, for: first.key) } catch { return 1 }
            let undo = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
            do {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    let target = NSApp.target(forAction: undo.action!, to: nil, from: undo) as? NSMenuItemValidation
                    check(target?.validateMenuItem(undo) == true, "undo initially available")
                    check(NSApp.sendAction(undo.action!, to: nil, from: undo), "send Edit menu undo")
                    check(!decisions.isSeen(first.key) && target?.validateMenuItem(undo) == false, "undo reverts the active review once")
                }
            } catch { check(false, "focus cleanup for menu routing") }
        }
        for (name, size) in [(NSAppearance.Name.aqua, NSSize(width: 640, height: 420)), (.darkAqua, NSSize(width: 1280, height: 860))] {
            window.appearance = NSAppearance(named: name)
            window.setContentSize(size)
            for mode in ["grid", "compare"] {
                if mode == "compare" {
                    guard let first = review.rows.first?.ids.first else { return 1 }
                    review.selected = [first]
                    key(36, "\r")
                    check(review.focused != nil, "enter opens comparison")
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    let active = descendants(view).first { !$0.isHiddenOrHasHiddenAncestor &&
                        (mode == "compare" ? $0 is CleanupComparisonView : $0 is CleanupGridGroup.CleanupGridView) }
                    let inset: CGFloat = mode == "grid" && size.width >= 920 ? 244 : 32
                    check((active?.bounds.width ?? 0) >= view.bounds.width - inset - 1,
                          "\(mode) fills the available content width at \(size.width)")
                    check(view.bounds.width <= size.width + 1, "\(mode) fits the requested window width at \(size.width)")
                    for button in descendants(view).compactMap({ $0 as? NSButton }) where
                        button.identifier?.rawValue.hasPrefix("cleanup.") == true && !button.isHiddenOrHasHiddenAncestor {
                        let frame = button.convert(button.bounds, to: view)
                        check(view.bounds.contains(frame), "\(button.title) stays inside \(mode) at \(size.width)")
                    }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: fixtures.appendingPathComponent("\(mode)-\(Int(size.width)).png"))
                }
            }
            key(53, "\u{1b}")
            check(review.focused == nil && review.current == review.rows.first?.id, "Escape restores original group")
            window.contentView?.layoutSubtreeIfNeeded()
            if let view = window.contentView, let grid = descendants(view).first(where: { $0 is CleanupGridGroup.CleanupGridView }) {
                let frame = grid.convert(grid.bounds, to: view)
                check(view.bounds.contains(frame) && frame.height >= view.bounds.height - 160,
                      "returning to the grid keeps it below the toolbar and fills the window: \(frame) in \(view.bounds)")
            }
            review.selected.removeAll()
            review.refresh()
        }
        if let content = window.contentView, let group = review.rows.first {
            key(36, "\r")
            let views = descendants(content)
            let boxes = views.compactMap { $0 as? NSButton }.filter { $0.action == NSSelectorFromString("selectPhoto:") }
            check(boxes.count == 2 && boxes.allSatisfy { $0.title.contains(L10n.t("cleanup.compare.select", "选择照片")) },
                  "visible comparison checkboxes describe selection")
            boxes.first?.performClick(nil)
            // AppKit can deliver a final deselection after a double-click hides the grid.
            review.grid.selectionIndexPaths = []
            review.grid.delegate?.collectionView?(review.grid, didDeselectItemsAt: [IndexPath(item: 0, section: 0)])
            check(review.selected == [group.ids[0]] && review.decisions?.history.isEmpty == true,
                  "selection alone does not stage or review")
            check(review.actionKeys.contains("keep") && review.actionKeys.contains("stage"), "menu follows the visible checkmark")
            func action(_ name: String) -> NSButton? {
                views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.\(name)" && !$0.isHiddenOrHasHiddenAncestor }
            }
            check(action("keep")?.isEnabled == true && action("stage")?.isEnabled == true, "direct comparison actions")
            action("complete")?.performClick(nil)
            review.section = .done
            review.refresh()
            check(review.rows.count == 3 && review.decisions?.staged.isEmpty == true, "finish reviews all pairs without staging")
            review.undo()
            review.debugSelect(.duplicate)
            review.selected = [group.ids[2]]
            key(36, "\r")
            check(boxes.contains { $0.state == .on && $0.title.contains(review.run?.photos[group.ids[2]]?.name ?? "") },
                  "opening a later photo shows the selected photo as candidate B")
            key(53, "\u{1b}")
            review.selected = [group.ids[0]]
            review.debugFocusFirst()
            key(36, "\r")
            action("stage")?.performClick(nil)
            check(review.decisions?.staged.map(\.id) == [group.ids[0]], "stage moves only the selected photo to the draft")
            action("pending")?.performClick(nil)
            check(review.section == .pending && review.rows.count == 1, "direct access to pending deletion")
            review.selected = [group.ids[0]]
            key(36, "\r")
            check(action("unstage")?.isEnabled == true && !descendants(content).compactMap { $0 as? NSButton }.contains {
                !$0.isHiddenOrHasHiddenAncestor && $0.title.hasPrefix(L10n.t("cleanup.trash", "移到废纸篓"))
            }, "a single item can be unstaged without offering to trash the entire draft")
            action("unstage")?.performClick(nil)
            check(review.decisions?.staged.isEmpty == true && review.rows.isEmpty, "removing a draft restores the photo")
            review.debugSelect(.duplicate)
        }
        review.invalidate()
        check(!review.canDelete, "stale review cannot delete")
        let removed = fixtures.appendingPathComponent("image-2.png")
        do { try FileManager.default.removeItem(at: removed) } catch { return 1 }
        review.full = true
        review.restart()
        let retryDeadline = Date().addingTimeInterval(15)
        while !review.isScanFinished && Date() < retryDeadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        if case let .folder(fresh) = review.run?.source {
            check(!fresh.knownPhotoFiles.contains(removed) && fresh.items.contains { $0.url.lastPathComponent == "grid-640.png" },
                  "verify all refreshes directory membership without changing the viewer snapshot")
        } else { check(false, "retry obtains a folder snapshot") }
        do { try data.write(to: removed) } catch { return 1 }
        parent.close()
        check(closed == 2 && original == folder.current?.url, "parent closure restores source")
        let index = CleanupIndex(root: fixtures.appendingPathComponent("index"), retention: .forever)
        for pass in 0..<3 {
            if pass == 2 {
                do { try data.write(to: fixtures.appendingPathComponent("image-3.png")) } catch { return 1 }
                _ = folder.open(url: fixtures.appendingPathComponent("image-0.png"))
            }
            let run = CleanupRun(.folder(folder), full: false, index: index)
            run.start()
            let deadline = Date().addingTimeInterval(20)
            while !run.finished && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
            // Screenshot files live alongside the inputs but are absent from
            // the original snapshot. A fresh listing includes them on pass 3.
            let expected = pass == 0 ? 3 : pass == 1 ? 0 : run.total - 3
            check(run.finished && !run.indexFailed && run.analyzed == expected, "incremental analysis pass \(pass)")
            check(run.session.duplicates.values.contains { $0.count == (pass == 2 ? 4 : 3) }, "reuse still compares new entries")
        }
        let large = SearchFakeLibrary()
        large.analysisResult = .cloud
        let digest = SHA256.hash(data: data)
        large.identity = { item in
            ["0", "2000", "4500"].contains(item.id) ? LibraryResourceIdentity([
                LibraryResourceFingerprint(type: 1, format: "png", digest: digest)]) : nil
        }
        let assets = FakeAssets(count: 4501)
        let scan = CleanupRun(.photos(large, assets, "All", nil, false), full: false)
        var batches = [Int]()
        scan.update = { [weak scan] batch in
            guard let scan, batch else { return }
            batches.append(scan.session.checked)
            if batches.count == 1 { scan.paused = true }
        }
        scan.start()
        let limit = Date().addingTimeInterval(45)
        while !scan.paused && Date() < limit { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Task.sleep(nanoseconds: 80_000_000)
        check(large.requests.count == 2000, "pause stops new rendition requests")
        scan.paused = false
        while !scan.finished && Date() < limit { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(batches == [2000, 4000, 4501], "actual scan publishes each completed batch")
        check(assets.reads == 4501 && large.requests.count == 4501 && Set(large.requests.map(\.asset)).count == 4501,
              "read the entire ordered photo scope once")
        check(scan.session.duplicates.values.first == ["session:0", "session:2000", "session:4500"], "exact group spans first and last page")
        NSLog("CLEANUP summary failures=%d", failures)
        return failures == 0 ? 0 : 1
    }
}
#endif
