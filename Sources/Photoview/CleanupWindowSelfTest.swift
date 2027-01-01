#if DEBUG
import AppKit
import CleanupCore
import CryptoKit
#if canImport(PhotoKitProtocolCore)
import PhotoKitProtocolCore
#endif

@MainActor enum CleanupWindowSelfTest {
    private final class PendingDeletionProbe: LibraryDeletionProviding {
        var calls = 0
        var simulateSuccess = false
        var beforeFailure: (() -> Void)?
        func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
            calls += 1
            if let beforeFailure { beforeFailure(); completion(.failure(.failed)); return }
            completion(simulateSuccess ? .success(()) : .failure(.cancelled))
        }
    }

    /// The changed positions are inconsistent with the ordered assets. A restored
    /// preview must be dropped after processing the first two matching positions.
    private struct InconsistentPositions: LibraryAssets {
        let assets: FakeAssets
        var count: Int { assets.count }
        var cleanupHistory: CleanupHistory? { assets.cleanupHistory }
        func item(at index: Int) -> LibraryImageItem { assets.item(at: index) }
        func index(of id: String) -> Int? {
            assets.index(of: id == "3" ? "4" : id == "4" ? "3" : id)
        }
    }

    private final class AlbumRemovalProbe: LibraryMembershipAccess {
        var removed = Set<String>()
        func inspect(_ intent: LibraryMembershipIntent) throws -> LibraryMembershipState {
            guard intent.target.id == "scope", intent.action == .remove else { throw LibraryMembershipError.stale }
            return LibraryMembershipState(targetPath: "Scope", capabilities: .remove, assets: intent.selection,
                                          targetMembers: Set(intent.selection.map(\.id)), sourceContainsSelection: true)
        }
        func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool) throws -> (() -> Bool)? {
            guard whileCurrent() else { throw LibraryMembershipError.stale }
            removed = Set(plan.delta.map(\.id))
            return nil
        }
    }

    private static func checkPendingScope(_ controller: CleanupWindowController, check: @escaping (Bool, String) -> Void) async {
        guard let run = controller.run, let store = controller.decisions, let window = controller.window,
              let root = window.contentView, run.order.count == 5 else { check(false, "five pending fixtures"); return }
        let keys = Set(run.order.compactMap { run.photos[$0]?.key })
        do { try store.setStaged(true, for: keys) } catch { check(false, "stage five fixtures"); return }
        controller.section = .pending
        controller.leave()
        window.setContentSize(NSSize(width: 640, height: 480))
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func button(_ id: String) -> NSButton? {
            views(root).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup." + id }
        }
        let album = run.source.album != nil
        let scope = L10n.f("cleanup.ui.pendingScope", "已勾选 %1$d / %2$d，操作范围为全部 %2$d 张", 2, 5)
        let title = L10n.f("cleanup.ui.reviewAll", "审核全部 %d 张…", 5)
        for count in [0, 5, 2] {
            controller.selected = Set(run.order.prefix(count))
            controller.refresh()
            root.layoutSubtreeIfNeeded()
            let primary = button("primary")
            check(primary?.isEnabled == true && primary?.title.contains("5") == true, "pending scope always covers five")
            if count == 2 {
                check(views(root).compactMap { $0 as? NSTextField }.contains {
                    !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == scope && $0.bounds.width >= $0.intrinsicContentSize.width - 1
                }, "two of five has a visible full-list warning at minimum width")
                check(primary?.title.contains(title) == true && primary?.accessibilityLabel()?.contains(scope) == true,
                      "review all names the full action and both counts")
                if album { check(button("remove")?.accessibilityLabel()?.contains(scope) == true, "album removal announces full scope") }
                check(controller.reviewMenu(ids: controller.selected)?.items.map(\.title) == [controller.actionTitle("unstage", ids: controller.selected)],
                      "selection menu only removes the selected marks")
            }
        }
        func confirm(_ action: String, _ response: String) {
            var shown = false
            let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let sheet = NSApp.modalWindow, let content = sheet.contentView else { return }
                    if shown { NSApp.abortModal(); return }
                    shown = true
                    let all = views(content)
                    check(all.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(scope) }, "confirmation repeats both counts")
                    check(all.compactMap { $0 as? NSTextView }.contains { $0.string.split(separator: "\n").count == 5 }, "all five names are listed")
                    if response == "Return", let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: sheet.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
                        sheet.sendEvent(event)
                        return
                    }
                    if response == "change" { controller.rows.removeLast() }
                    NSApp.stopModal(withCode: .alertFirstButtonReturn)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            button(action)?.performClick(nil)
            timer.invalidate()
            check(shown, "pending confirmation presented")
        }
        confirm("primary", "Return")
        check(store.staged == keys && !controller.checking, "Return does not submit any deletion")
        confirm("primary", "change")
        check(store.staged == keys && !controller.checking, "changed list cannot be submitted")
        controller.refresh()
        window.makeFirstResponder(controller.grid)
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) {
            window.sendEvent(event)
        }
        check(store.staged == keys.filter { !run.order.prefix(2).contains($0.id) }, "Delete only clears the two marks")
        controller.undoReview()
        if album {
            controller.selected = Set(run.order.prefix(2))
            controller.refresh()
            confirm("remove", "accept")
            let deadline = Date().addingTimeInterval(5)
            while controller.checking && Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            check(store.staged.isEmpty && !controller.checking, "album removal completes all five marks")
        } else {
            controller.undoReview()
            controller.debugSelect(.duplicate)
            check(store.staged.isEmpty && !controller.changed, "folder test only touched review marks")
        }
    }

    private static func checkGroupDuringScan(_ review: CleanupWindowController, source: SearchFakeLibrary,
                                             image: LibraryImageResult, check: @escaping (Bool, String) -> Void) async {
        review.present()
        defer { review.finish(nil) }
        func analysisRequest(_ id: String) async -> SearchFakeLibrary.Request? {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if let request = source.requests.first(where: { $0.asset == id }) { return request }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
        await analysisRequest("0")?.finish(image)
        await analysisRequest("1")?.finish(image)
        guard let scan = review.run, let decisions = review.decisions, let third = await analysisRequest("2") else {
            return check(false, "third photo waiting for analysis")
        }
        source.analysisResult = image
        review.debugSelect(.duplicate)
        review.debugFocusFirst()
        review.debugTogglePreview()
        review.debugTogglePreview()
        let pair = Set(scan.order.compactMap { scan.photos[$0]?.key })
        check(pair.count == 2 && review.focused?.ids == scan.order, "only the reviewed pair has been scanned")

        let deadline = Date().addingTimeInterval(10)
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if scan.finished { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                else if Date() >= deadline { NSApp.abortModal() }
            }
        }
        // Enter the modal loop from an AppKit event so the scan can keep running on the main actor.
        await withCheckedContinuation { done in
            RunLoop.main.add(timer, forMode: .modalPanel)
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    RunLoop.main.perform(inModes: [.modalPanel]) { third.finish(.cloud) }
                    review.performReviewAction("deleteAll")
                    done.resume()
                }
            }
        }
        timer.invalidate()
        check(scan.order.count == 3 && scan.finished, "unrelated result arrived during group confirmation")
        let pending = CleanupReviewState.rows(.pending, run: scan, decisions: decisions)
        check(decisions.staged == pair && pending.count == 2 && !review.checking,
              "Delete all queues only the confirmed pair as the scan advances")
        review.undoReview()
        check(decisions.staged.isEmpty && !review.changed, "one undo clears the pair without deleting originals")
    }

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
        let screenshots = fixtures.appendingPathComponent("screenshots")
        func capturePanel(_ panel: NSWindow, _ name: String) {
            // Capture only this test window. AppKit's view cache omits the alert's
            // material and the system button labels on recent macOS releases.
            guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(panel.windowNumber),
                                                      [.bestResolution, .boundsIgnoreFraming]),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
            try? data.write(to: screenshots.appendingPathComponent(name + ".png"))
        }
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for i in 0..<bitmap.bytesPerPlane { bitmap.bitmapData?[i] = UInt8(truncatingIfNeeded: i * 17) }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return 1 }
        do {
            try FileManager.default.createDirectory(at: screenshots, withIntermediateDirectories: true)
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
            check(CleanupSection.allCases == [.duplicate, .visual, .similar, .quality, .kept, .pending],
                  "Cleanup exposes only matching, quality, kept and pending sections")
            let keptButton = views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.section.kept" }
            keptButton?.performClick(nil)
            check(photos.section == .kept && !photos.isScanFinished && photos.rows.isEmpty, "empty Kept list during an active scan")
            let pendingButton = views.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "cleanup.pending" && !$0.isHiddenOrHasHiddenAncestor
            }
            pendingButton?.performClick(nil)
            let primary = views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.primary" }
            let readOnly = L10n.t("photoLibrary.review.readOnly", "Read-only review")
            check(photos.section == .pending && primary?.isEnabled == false && primary?.toolTip == readOnly &&
                  views.compactMap { $0 as? NSTextField }.contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == readOnly },
                  "read-only pending view explains the restriction instead of directing users to a missing action")
        }
        let deadline = Date().addingTimeInterval(35)
        while !review.isScanFinished && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        check(review.run?.session.checked == 3 && review.run?.session.skippedVideos == 1, "folder skips standalone video")
        check(review.rows.count == 1 && review.rows.first?.ids.count == 3, "all three resources grouped")
        if let run = review.run, let decisions = review.decisions {
            let keys = run.order.compactMap { run.photos[$0]?.key }
            guard keys.count == 3 else { return 1 }
            do {
                try decisions.setDecision(.later, between: keys[0], and: keys[1])
                try decisions.setDecision(.completed, between: keys[1], and: keys[2], exact: true)
            } catch { return 1 }
            review.refresh()
            check(review.rows.count == 1 && Set(review.rows.flatMap(\.ids)) == Set(keys.map(\.id)) &&
                  decisions.history.count == 2, "legacy Later and Finished records leave the exact group intact")
            do { try decisions.undo(); try decisions.undo() } catch { return 1 }
            review.refresh()
        }
        check(!source.requests.isEmpty && source.requests.allSatisfy { !$0.network }, "Photos is local only")
        photos.restart()
        photos.restart()
        check(photos.actionKeys.isEmpty, "a loading scope does not offer commands that need an active scan")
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
        let readOnlyLibrary = SearchFakeLibrary()
        readOnlyLibrary.identity = library.identity
        readOnlyLibrary.analysisResult = image
        let readOnly = CleanupWindowController(parent: parent, source: .photos(readOnlyLibrary, FakeAssets(count: 2), "Read only", nil, false)) { _ in }
        readOnly.present()
        let readOnlyDeadline = Date().addingTimeInterval(10)
        while !readOnly.isScanFinished && Date() < readOnlyDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        readOnly.debugFocusFirst()
        readOnly.debugTogglePreview()
        readOnly.debugTogglePreview()
        guard let readOnlyRoot = readOnly.window?.contentView else { return 1 }
        let readOnlyActions = descendants(readOnlyRoot).compactMap { $0 as? NSButton }.filter {
            ["cleanup.keep.0", "cleanup.keep.1"].contains($0.identifier?.rawValue ?? "")
        }
        check(!readOnly.actionKeys.contains("deleteAll"), "read-only comparisons cannot queue the group")
        check(readOnlyActions.count == 2 && readOnlyActions.allSatisfy {
            !$0.isHiddenOrHasHiddenAncestor && !$0.isEnabled && $0.accessibilityHelp() == cleanupText("readOnly")
        }, "read-only comparisons explain disabled actions")
        check(!readOnly.helpContext.lines.contains { $0.hasPrefix("1 ") || $0.hasPrefix("2 ") || $0.hasPrefix("⌫") },
              "read-only help offers no queueing shortcuts")
        readOnly.finish(nil)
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
              reopened.debugProgressText.contains(L10n.f("cleanup.ui.resumed", "从第 %d 张续扫", 1)) &&
              !reopened.debugProgressText.contains(L10n.f("cleanup.ui.analyzed", "新分析 %d 张", 1)), "resume without double-counting analyses")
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
        let probe = PendingDeletionProbe()
        let advancing = SearchFakeLibrary()
        advancing.cleanupNamespace = "advancing"
        advancing.identity = { $0.id == "2" ? nil : library.identity($0) }
        advancing.deletionProvider = probe
        let trio = FakeAssets(count: 3, modificationDate: updated)
        let comparing = CleanupWindowController(parent: parent, source: .photos(advancing, trio, "All", nil, false)) { _ in }
        await checkGroupDuringScan(comparing, source: advancing, image: image, check: check)
        check(probe.calls == 0, "group staging never calls Photos deletion")
        // A saved draft near the end of All Photos must not wait for the scan
        // cursor. Exercise the actual window, including decision notifications.
        let queue = FakeAssets(count: 41_097, modificationDate: updated)
        queue.cleanupHistory = .init(scope: "all:libraryOrder:forward", libraryIdentifier: "fixture", token: Data([1]),
                                     changes: { _ in [] }, isCurrent: { true })
        library.deletionProvider = probe
        let pending = CleanupWindowController(parent: parent, source: .photos(library, queue, "All", nil, false)) { _ in }
        pending.present()
        guard let queueRun = pending.run, let queueDecisions = pending.decisions,
              let queueRoot = pending.window?.contentView else { return 1 }
        queueRun.paused = true
        pending.section = .pending
        var drafts = Set<CleanupKey>()
        for i in (queue.count - 58)..<queue.count {
            guard let (photo, _) = await queueRun.readAsset(queue.item(at: i), respectPause: false) else { return 1 }
            drafts.insert(photo.key)
        }
        let before = queue.reads
        do { try queueDecisions.setStaged(true, for: drafts) } catch { return 1 }
        pending.refresh()
        let primary = descendants(queueRoot).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.primary" }
        check(primary?.isEnabled == false, "pending queue cannot delete during verification")
        let queueDeadline = Date().addingTimeInterval(12)
        while !pending.canDelete && Date() < queueDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(pending.rows.count == 58 && primary?.isEnabled == true && primary?.title.contains("58") == true,
              "all 58 verified drafts enable the delete button")
        check(queueRun.paused && queueRun.completed == 0 && queue.reads - before == 58,
              "pending verification only looks up the queued photos in a paused scan")
        let readyText = L10n.f("cleanup.ui.pendingVerified", "已核对 %d 张待删除照片", 58)
        check(pending.debugProgressText.hasPrefix(readyText), "distinguish pending verification from the paused scan")
        for (theme, width) in [(NSAppearance.Name.aqua, 1040), (.darkAqua, 640)] {
            pending.window?.appearance = NSAppearance(named: theme)
            pending.window?.setContentSize(NSSize(width: width, height: width == 640 ? 420 : 720))
            try? await Task.sleep(for: .milliseconds(150))
            queueRoot.layoutSubtreeIfNeeded()
            check(pending.grid.visibleRect.minY < 1, "a queue opened at the top stays there when resized to \(width)")
            guard let primary, let rep = queueRoot.bitmapImageRepForCachingDisplay(in: queueRoot.bounds) else { return 1 }
            check(primary.isEnabled && queueRoot.bounds.contains(primary.convert(primary.bounds, to: queueRoot)),
                  "the verified pending action remains accessible at width \(width)")
            let status = descendants(queueRoot).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix(readyText) }
            check(status.map { !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width >= (readyText as NSString).size(withAttributes: [.font: $0.font ?? NSFont.systemFont(ofSize: 12)]).width } == true,
                  "the pending verification count fits at width \(width)")
            queueRoot.cacheDisplay(in: queueRoot.bounds, to: rep)
            do { try rep.representation(using: .png, properties: [:])?.write(to: screenshots.appendingPathComponent("verified-queue-\(width).png")) }
            catch { return 1 }
        }
        let firstPending = IndexPath(item: 0, section: 0)
        pending.grid.selectionIndexPaths = [firstPending]
        pending.grid.delegate?.collectionView?(pending.grid, didSelectItemsAt: [firstPending])
        queueRoot.layoutSubtreeIfNeeded()
        check(pending.grid.visibleRect.minY < 1, "revealing selection actions keeps the first thumbnail in place")
        if let panel = pending.window {
            try? await Task.sleep(for: .milliseconds(100))
            capturePanel(panel, "verified-queue-one-selected")
        }
        check(pending.selected.count == 1 && primary?.title.contains(L10n.f("cleanup.ui.reviewAll", "审核全部 %d 张…", 58)) == true,
              "with one selection the destructive button still names the whole list")
        var sawWarning = false
        var samples = 0
        let dismiss = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = NSApp.modalWindow, let content = panel.contentView else { return }
                sawWarning = descendants(content).compactMap { $0 as? NSTextField }.contains {
                    $0.stringValue.contains(cleanupText("pendingLast")) &&
                        $0.stringValue.contains(L10n.f("photoLibrary.batch.all", "All %2$d photos in %1$@", cleanupText("pending"), 58))
                }
                let names = descendants(content).compactMap { $0 as? NSTextView }.first { $0.string.contains("IMG_") }
                let expected = (41_039..<41_097).map { "IMG_00\($0).JPG" }.joined(separator: "\n")
                check((names?.visibleRect.minY ?? 100) < 1, "the confirmation stays at the top while opening")
                samples += 1
                if samples < 4 { return }
                check(names?.string == expected, "the confirmation lists all 58 filenames in grid order")
                capturePanel(panel, "pending-confirmation")
                NSApp.abortModal()
            }
        }
        RunLoop.main.add(dismiss, forMode: .modalPanel)
        primary?.performClick(nil)
        dismiss.invalidate()
        check(sawWarning && !pending.checking && probe.calls == 0 && queueDecisions.staged == drafts,
              "cancel the last-copy warning for the entire fixed list without submitting a request")
        func previewFromList(_ name: String, operation: () -> Void) {
            let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let panel = NSApp.modalWindow, let content = panel.contentView else { return }
                    for text in descendants(content).compactMap({ $0 as? NSTextView }) {
                        let range = (text.string as NSString).range(of: name)
                        guard range.location != NSNotFound,
                              let link = text.textStorage?.attribute(.link, at: range.location, effectiveRange: nil) else { continue }
                        text.scrollRangeToVisible(range)
                        text.clicked(onLink: link, at: range.location)
                        return
                    }
                    check(false, "the confirmation offers a preview link for \(name)")
                    NSApp.abortModal()
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            operation()
            timer.invalidate()
        }
        previewFromList("IMG_0041087.JPG") { primary?.performClick(nil) }
        check(pending.focused?.id == "photos:fixture:41087" && !pending.checking && probe.calls == 0 &&
              queueDecisions.staged == drafts, "opening row 49 exits confirmation and previews only that photo")
        check((pending.window?.firstResponder as? ZoomableImageView)?.isHiddenOrHasHiddenAncestor == false,
              "a confirmation link focuses the visible pending photo")
        if pending.focused != nil {
            let hints = pending.helpContext.lines
            check(hints.contains("⌫   " + cleanupText("unstage")) && !hints.contains { $0.hasPrefix("␣") || $0.hasPrefix("L ") } &&
                  hints.contains("←   " + L10n.t("menu.prev", "上一项")) && hints.contains("→   " + L10n.t("menu.next", "下一项")),
                  "pending preview navigates between items and only removes the active draft")
            try? await Task.sleep(for: .milliseconds(150))
            if let panel = pending.window { capturePanel(panel, "pending-preview-49") }
            pending.leave()
            queueRoot.layoutSubtreeIfNeeded()
            check(pending.grid.indexPathsForVisibleItems().contains(IndexPath(item: 48, section: 0)) &&
                  pending.grid.selectionIndexPaths == [firstPending] && pending.canDelete,
                  "returning reveals row 49 and restores the original checks for a new confirmation")
        }
        let missing = CleanupKey(id: "photos:fixture:absent", version: "gone")
        do { try queueDecisions.setStaged(true, for: [missing]) } catch { return 1 }
        let staleDraftsButton = descendants(queueRoot).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "cleanup.staleDrafts"
        }
        while (queueRun.pendingReview.isChecking || staleDraftsButton?.isHidden != false) && Date() < queueDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        check(!pending.canDelete && pending.obsoleteDrafts == [missing] && pending.actionKeys.contains("staleDrafts") &&
              staleDraftsButton?.isHiddenOrHasHiddenAncestor == false && staleDraftsButton?.isEnabled == true &&
              staleDraftsButton?.title == pending.actionTitle("staleDrafts", ids: []),
              "missing drafts block partial deletion and expose a direct toolbar removal button")
        staleDraftsButton?.performClick(nil)
        while !pending.canDelete && Date() < queueDeadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        check(queueDecisions.staged == drafts && pending.canDelete && staleDraftsButton?.isHidden == true,
              "clicking the toolbar stale-drafts button removes unmatched marks and restores the verified queue")
        pending.grid.selectionIndexPaths = [firstPending]
        pending.grid.delegate?.collectionView?(pending.grid, didSelectItemsAt: [firstPending])
        guard let queueWindow = pending.window, let id = pending.rows.first?.id,
              let delete = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: queueWindow.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
                  isARepeat: false, keyCode: 51) else { return 1 }
        queueWindow.makeFirstResponder(pending.grid)
        queueWindow.sendEvent(delete)
        check(queueDecisions.staged == drafts.filter { $0.id != id } && !pending.canDelete && probe.calls == 0,
              "Delete removes only the checked pending mark and requires verification again")
        guard let undo = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: queueWindow.windowNumber, context: nil, characters: "z", charactersIgnoringModifiers: "z",
                  isARepeat: false, keyCode: 6) else { return 1 }
        queueWindow.sendEvent(undo)
        while queueRun.pendingReview.isChecking && Date() < queueDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        check(queueDecisions.staged == drafts && pending.rows.count == drafts.count && pending.canDelete && probe.calls == 0,
              "Command-Z restores the exact pending list and rechecks it without deleting anything")
        // Undo brings back multiple unavailable originals while the main scan stays paused.
        let unavailable = Set([1, 48, 57].map { IndexPath(item: $0, section: 0) })
        pending.grid.selectionIndexPaths = unavailable
        pending.grid.delegate?.collectionView?(pending.grid, didSelectItemsAt: unavailable)
        queueWindow.sendEvent(delete)
        let identity = library.identity
        library.identity = { ["41040", "41087", "41096"].contains($0.id) ? nil : identity($0) }
        queueWindow.sendEvent(undo)
        let pendingDeadline = Date().addingTimeInterval(12)
        while queueRun.pendingReview.isChecking && Date() < pendingDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        let retryCheck = descendants(queueRoot).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.retryPending" }
        let details = descendants(queueRoot).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.unavailable" }
        check(details?.isHiddenOrHasHiddenAncestor == false && details?.title.contains("3") == true &&
              !pending.canDelete && queueDecisions.staged == drafts, "one check reports all three blocked originals")
        let showFailures = Timer(timeInterval: 0.35, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let panel = NSApp.modalWindow, let content = panel.contentView else { return }
                let names = descendants(content).compactMap { $0 as? NSTextView }.first { $0.string.contains("IMG_") }
                check(names?.string == "IMG_0041040.JPG\nIMG_0041087.JPG\nIMG_0041096.JPG",
                      "the list contains every unavailable photo exactly once in grid order")
                capturePanel(panel, "pending-unavailable-list")
                NSApp.abortModal()
            }
        }
        RunLoop.main.add(showFailures, forMode: .modalPanel)
        details?.performClick(nil)
        showFailures.invalidate()
        library.identity = { $0.id == "41087" ? nil : identity($0) }
        retryCheck?.performClick(nil)
        while queueRun.pendingReview.isChecking && Date() < pendingDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        check(pending.debugProgressText.contains("IMG_0041087.JPG") && primary?.toolTip?.contains("IMG_0041087.JPG") == true &&
              !pending.canDelete && pending.obsoleteDrafts.isEmpty && queueDecisions.staged == drafts && pending.rows.count == 58,
              "the blocked queue names the unavailable photo and preserves every mark")
        check(retryCheck?.isHiddenOrHasHiddenAncestor == false && retryCheck?.isEnabled == true,
              "the blocked queue offers a retry without starting a new scan")
        try? await Task.sleep(for: .milliseconds(150))
        capturePanel(queueWindow, "pending-unavailable")
        library.identity = identity
        retryCheck?.performClick(nil)
        check(queueRun.pendingReview.isChecking && primary?.isEnabled == false, "retry cannot submit the previous queue")
        while queueRun.pendingReview.isChecking && Date() < pendingDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        check(pending.run === queueRun && queueRun.paused && queueRun.completed == 0 && pending.canDelete &&
              retryCheck?.isHidden == true && details?.isHidden == true && pending.debugProgressText.hasPrefix(readyText) &&
              queueDecisions.staged == drafts && probe.calls == 0, "retry verifies the same 58 drafts without resuming or deleting")
        pending.performReviewAction("stop")
        check(queueRun.stopped && !pending.canDelete && primary?.isEnabled == false && primary?.toolTip == cleanupText("retry") &&
              !pending.actionKeys.contains("stop") && pending.rows.count == 58, "stopping preserves the queue and explains how to restart")
        queueWindow.sendEvent(delete)
        check(queueDecisions.staged == drafts && probe.calls == 0, "Delete with no selection leaves every mark in place")
        let retry = descendants(queueRoot).compactMap { $0 as? NSButton }.first { $0.title == cleanupText("retry") }
        retry?.performClick(nil)
        library.loads.last?.finish([], queue)
        check(pending.run !== queueRun && pending.run?.pendingReview.isChecking == true && !pending.canDelete &&
              pending.decisions?.staged == drafts, "restarting rechecks the saved queue before enabling deletion")
        library.permission = .denied
        pending.libraryChanged()
        pending.refresh()
        check(pending.run == nil && pending.rows.isEmpty && pending.decisions == nil && !pending.canDelete,
              "denying access clears the pending queue even while verification is running")
        library.permission = .allowed
        pending.finish(nil)
        library.deletionProvider = nil
        func liveAssets(_ count: Int, _ token: UInt8, _ changes: Set<String>, live: Set<String> = []) -> FakeAssets {
            let assets = FakeAssets(count: count, modificationDate: updated, liveIDs: live)
            assets.cleanupHistory = .init(scope: "all", libraryIdentifier: "fixture", token: Data([token]),
                                          changes: { _ in changes }, isCurrent: { true })
            return assets
        }
        // Interrupt an ordinary scan before it has a complete snapshot. The second
        // request stays pending until the first feature is available for reuse.
        let changing = SearchFakeLibrary()
        changing.cleanupNamespace = "fixture"
        changing.identity = library.identity
        let changingIndex = CleanupIndex(root: fixtures.appendingPathComponent("changing-index"), retention: .forever)
        let partial = CleanupLibraryReview(source: .photos(changing, liveAssets(4, 1, []), "All", nil, false), index: changingIndex)
        let interrupted = CleanupWindowController(parent: parent, library: partial) { _ in }
        func waitForChange(timeout: Duration = .seconds(4), _ condition: () -> Bool) async {
            let end = ContinuousClock.now.advanced(by: timeout)
            while !condition() && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
        }
        for enabled in [false, true] {
            let probe = SoakScanner(root: fixtures.appendingPathComponent("soak-\(enabled)"), items: 3, enabled: enabled)
            var sawWork = false
            probe.event = { [weak probe] event in
                guard event == "firstItem", let metrics = probe?.metrics else { return }
                sawWork = metrics["runs"] as? Int == 1 && metrics["tickets"] as? Int == 1 &&
                    metrics["completed"] as? Int == 1 && metrics["analyzed"] as? Int == 1
            }
            probe.start()
            // Unlike the stubbed library callbacks, this probe renders pixels
            // and runs Vision under the background memory-pressure budget.
            if enabled { await waitForChange(timeout: .seconds(30)) { probe.metrics["snapshot"] as? Bool == true } }
            else { try? await Task.sleep(for: .milliseconds(100)) }
            let metrics = probe.metrics
            check(enabled ? sawWork && metrics["analyzed"] as? Int == 3 && metrics["snapshot"] as? Bool == true :
                    !sawWork && metrics["starts"] as? Int == 0 && metrics["tickets"] as? Int == 0,
                  "isolated pixel scanner follows the background setting (enabled=\(enabled), firstItem=\(sawWork), metrics=\(metrics))")
            await probe.stop()
        }
        let backgroundLibrary = SearchFakeLibrary()
        backgroundLibrary.cleanupNamespace = "fixture"
        let backgroundIndex = CleanupIndex(root: fixtures.appendingPathComponent("background-index"), retention: .forever)
        let background = CleanupBackgroundScanner(provider: backgroundLibrary, index: backgroundIndex, enabled: { true },
                                                  retention: { .forever }, sort: { LibrarySortOrder() }, debounce: .zero)
        background.start(after: .zero)
        await waitForChange { !backgroundLibrary.loads.isEmpty }
        let backgroundAssets = liveAssets(3, 1, [])
        backgroundLibrary.loads.last?.finish([], backgroundAssets)
        await waitForChange { !backgroundLibrary.requests.isEmpty }
        let backgroundRun = background.run
        let backgroundReview = CleanupLibraryReview(source: .photos(backgroundLibrary, backgroundAssets, "All", nil, false),
                                                    index: backgroundIndex)
        let managed = CleanupWindowController(parent: parent, library: backgroundReview) { _ in }
        managed.backgroundScanner = background
        managed.present()
        await waitForChange { managed.run != nil }
        check(backgroundRun != nil && managed.run === backgroundRun && background.run == nil, "matching window takes the active background run")
        let duplicate = CleanupWindowController(parent: parent, library: backgroundReview) { _ in }
        duplicate.backgroundScanner = background
        duplicate.present()
        await waitForChange { duplicate.stale || duplicate.run != nil }
        check(duplicate.run == nil && duplicate.debugProgressText == cleanupText("backgroundWindowBusy"),
              "a second All Photos window cannot start a concurrent run")
        duplicate.finish(nil)
        managed.run?.paused = true
        managed.parentClosed()
        check(background.run === backgroundRun && backgroundRun?.paused == false && !backgroundReview.canResume,
              "parent close resumes the background run without suspending it in the viewer")
        let independent = CleanupWindowController(parent: parent, source: .folder(folder)) { _ in }
        independent.backgroundScanner = background
        independent.present()
        await waitForChange { independent.run != nil }
        check(independent.run != nil && background.run == nil && backgroundRun?.isExecuting == false && backgroundRun?.stopped == true,
              "folder window starts only after the background scan drains")
        independent.finish(nil)
        let closedWhileOpening = CleanupWindowController(parent: parent, library: backgroundReview) { _ in }
        closedWhileOpening.backgroundScanner = background
        closedWhileOpening.present()
        closedWhileOpening.finish(nil)
        await waitForChange { backgroundLibrary.loads.count > 1 }
        check(closedWhileOpening.run == nil && backgroundLibrary.loads.count > 1,
              "closing an opening window leaves no claim that prevents background scanning")
        _ = background.finishBeforeTermination {}

        interrupted.present()
        await waitForChange { !changing.requests.isEmpty }
        changing.requests.first?.finish(image)
        await waitForChange { changing.requests.count == 2 }
        let interruptedRun = interrupted.run
        check(interruptedRun?.completed == 1, "ordinary scan has a cached prefix")
        interrupted.libraryChanged()
        interrupted.libraryChanged()
        check(interrupted.stale && !interrupted.canDelete && interruptedRun?.stopped == true,
              "immediately revoke the interrupted review")
        await waitForChange { !changing.loads.isEmpty }
        check(changing.loads.count == 1, "coalesce changes during ordinary scans without requiring a manual rescan")
        if let load = changing.loads.last {
            changing.analysisResult = image
            load.finish([], liveAssets(2, 2, ["2", "3"]))
            await waitForChange { interrupted.run?.finished == true }
            changing.requests.dropFirst().first?.finish(.cloud)
            await Task.yield()
            check(interrupted.run !== interruptedRun && !interrupted.stale && interrupted.run?.completed == 2 &&
                  interrupted.run?.reused == 1 && interrupted.run?.analyzed == 1 && interrupted.rows.first?.ids.count == 2,
                  "rebuild from current assets and reuse the unchanged analysis")
            check(interrupted.debugProgressText.contains(L10n.f("cleanup.ui.reused", "已复用 %d 张", 1)),
                  "make actual cache hits visible after recovery")
            let token = await changingIndex.begin(namespace: "photos:fixture")
            let snapshot = try? await changingIndex.snapshot(ticket: token)
            await changingIndex.end(token)
            check(snapshot?.token == Data([2]), "only the recovered scope can publish its snapshot")
            if let panel = interrupted.window, let root = panel.contentView {
                panel.setContentSize(NSSize(width: 640, height: 420))
                interrupted.notice.stringValue = cleanupText("updates")
                interrupted.controls()
                await Task.yield()
                root.layoutSubtreeIfNeeded()
                let buttons = descendants(root).filter {
                    !$0.isHiddenOrHasHiddenAncestor && ["cleanup.primary", "cleanup.suggested"].contains($0.identifier?.rawValue ?? "")
                }
                check(root.bounds.width <= 641 && buttons.count == 2 && buttons.allSatisfy { root.bounds.contains($0.convert($0.bounds, to: root)) },
                      "narrow grid keeps both review buttons within reach")
                let status = descendants(root).first { $0.identifier?.rawValue == "cleanup.scanProgress" } as? NSTextField
                let hits = L10n.f("cleanup.ui.reused", "已复用 %d 张", 1)
                if let status, let end = status.stringValue.range(of: hits)?.upperBound {
                    let visible = String(status.stringValue[..<end]) as NSString
                    let width = visible.size(withAttributes: [.font: status.font ?? NSFont.systemFont(ofSize: 12)]).width
                    check(!status.isHiddenOrHasHiddenAncestor && status.bounds.width >= width,
                          "narrow status exposes reuse with a notice (\(width) in \(status.bounds.width))")
                } else { check(false, "missing reuse status") }
                if let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                    root.cacheDisplay(in: root.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: screenshots.appendingPathComponent("reused-640.png"))
                }
            }
        }
        interrupted.finish(nil)
        partial.discard()
        let mismatched = InconsistentPositions(assets: liveAssets(5, 3, ["1", "2", "3", "4"]))
        let restore = CleanupLibraryReview(source: .photos(changing, mismatched, "All", nil, false), index: changingIndex)
        let preview = CleanupWindowController(parent: parent, library: restore) { _ in }
        changing.analysisResult = nil
        preview.present()
        await waitForChange { changing.requests.last?.asset == "2" }
        guard let restoring = preview.run, restoring.restoring, restoring.completed == 1, restoring.reused == 1,
              let request = changing.requests.last, request.asset == "2" else { check(false, "restored prefix before fallback"); return 1 }
        preview.finish(nil)
        let fallback = CleanupWindowController(parent: parent, library: restore) { _ in }
        fallback.present()
        let resumed = L10n.f("cleanup.ui.resumed", "从第 %d 张续扫", 1)
        check(fallback.run === restoring && fallback.debugProgressText.contains(resumed), "resume a restoring scan")
        changing.analysisResult = image
        request.finish(image)
        await waitForChange { restoring.finished }
        check(restoring.enumerating && restoring.completed == 5 && restoring.reused >= 2 &&
              !fallback.debugProgressText.contains(resumed) &&
              fallback.debugProgressText.contains(L10n.f("cleanup.ui.reused", "已复用 %d 张", restoring.reused)),
              "a fallback walk counts every hit and discards the resumed prefix")
        fallback.finish(nil)
        restore.discard()
        let pausedChange = CleanupWindowController(parent: parent, library: partial) { _ in }
        pausedChange.present()
        await waitForChange { pausedChange.run?.indexDisabled == false }
        pausedChange.run?.paused = true
        let beforePause = changing.loads.count
        pausedChange.libraryChanged()
        check(pausedChange.stale && pausedChange.notice.stringValue.contains(cleanupText("paused")) &&
              changing.loads.count == beforePause, "changing a paused library keeps it paused and offers a manual continuation")
        let pausedRun = pausedChange.run
        if let root = pausedChange.window?.contentView {
            descendants(root).compactMap { $0 as? NSButton }.first { $0.title == cleanupText("resume") }?.performClick(nil)
        }
        check(changing.loads.count == beforePause + 1 && pausedRun?.stopped == true, "Resume requests a new scope after a change")
        pausedChange.finish(nil)
        changing.loads.last?.finish([], liveAssets(4, 3, []))
        check(pausedChange.run == nil, "a closed window ignores a late rescan")
        let removing = SearchFakeLibrary()
        removing.cleanupNamespace = "fixture"
        removing.analysisResult = image
        removing.identity = library.identity
        let successful = PendingDeletionProbe()
        successful.simulateSuccess = true
        removing.deletionProvider = successful
        var reportedChange = false
        let deletion = CleanupWindowController(parent: parent, source: .photos(removing, liveAssets(3, 1, []), "All", nil, false)) { reportedChange = $0 }
        deletion.present()
        await waitForChange { deletion.run?.finished == true }
        guard let deletionKey = deletion.run?.photos["photos:fixture:2"]?.key, let store = deletion.decisions else { return 1 }
        do { try store.setStaged(true, for: [deletionKey]) } catch { return 1 }
        deletion.section = .pending
        deletion.refresh()
        func acceptFakeDeletion() {
            let acceptFake = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if NSApp.modalWindow != nil { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                }
            }
            RunLoop.main.add(acceptFake, forMode: .modalPanel)
            deletion.debugTrash()
            acceptFake.invalidate()
        }
        let priorReads = removing.requests.count
        removing.analysisResult = nil
        acceptFakeDeletion()
        await waitForChange {
            removing.requests.dropFirst(priorReads).contains { $0.size.width == CleanupScanner.analysisMaxPixel }
        }
        let suspendedReads = removing.requests.dropFirst(priorReads).filter {
            $0.size.width == CleanupScanner.analysisMaxPixel
        }
        guard let deletionContent = deletion.window?.contentView else { return 1 }
        let deletionButtons = descendants(deletionContent).compactMap { $0 as? NSButton }
        let cancelCheck = deletionButtons.first { $0.identifier?.rawValue == "cleanup.cancelVerification" }
        check(cancelCheck?.isEnabled == true && deletion.debugProgressText.contains("0 / 1"),
              "confirmation immediately shows cancellable verification")
        if let panel = deletion.window {
            for (theme, width) in [(NSAppearance.Name.aqua, 1120), (.darkAqua, 640)] {
                panel.appearance = NSAppearance(named: theme)
                panel.setContentSize(NSSize(width: width, height: 520))
                deletionContent.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                try? await Task.sleep(for: .milliseconds(150))
                check(cancelCheck?.isHiddenOrHasHiddenAncestor == false && deletion.debugProgressText.contains("0 / 1"),
                      "verification remains visible during a suspended read at width \(width)")
                capturePanel(panel, "deletion-progress-\(width)")
            }
        }
        cancelCheck?.performClick(nil)
        await waitForChange { !deletion.checking }
        removing.analysisResult = image
        check(suspendedReads.contains { removing.cancelled.contains($0.token) }, "cancel the in-flight PhotoKit request")
        for request in suspendedReads { request.finish(image) }
        check(successful.calls == 0 && store.staged == [deletionKey] && deletion.canDelete,
              "cancelling verification preserves the queue without submitting")
        successful.beforeFailure = {
            check(deletion.debugProgressText == cleanupText("deletionWaiting") && cancelCheck?.isEnabled == false,
                  "Photos submission disables verification cancellation")
        }
        acceptFakeDeletion()
        await waitForChange { !removing.loads.isEmpty }
        check(successful.calls == 1 && deletion.changed && deletion.stale && !deletion.canDelete && store.staged == [deletionKey],
              "an unknown transaction failure refreshes Cleanup and marks the parent for reload without a notification")
        removing.loads.last?.finish([], liveAssets(3, 1, []))
        await waitForChange { !deletion.stale && deletion.run?.finished == true }
        removing.loads.removeAll()
        successful.beforeFailure = { deletion.libraryChanged() }
        acceptFakeDeletion()
        await waitForChange { !removing.loads.isEmpty }
        successful.beforeFailure = nil
        check(successful.calls == 2 && store.staged == [deletionKey] && removing.loads.count == 1, "a failed write keeps the draft and processes the deferred change")
        removing.loads.last?.finish([], liveAssets(3, 2, []))
        await waitForChange { !deletion.stale && deletion.run?.finished == true }
        check(deletion.notice.stringValue.contains(LibraryDeletionError.failed.errorDescription!) && deletion.canDelete,
              "the failure remains visible after synchronization and the draft can be retried")
        removing.loads.removeAll()
        acceptFakeDeletion()
        await waitForChange { !removing.loads.isEmpty }
        check(successful.calls == 3 && store.staged.isEmpty && removing.loads.count == 1, "confirmed fake deletion refreshes All Photos once")
        check(deletion.rows.isEmpty, "confirmed deletions leave the pending list before reload returns")
        removing.loads.last?.finish([], liveAssets(2, 3, ["2"]))
        await waitForChange { deletion.run?.completed == 2 && deletion.run?.finished == true }
        deletion.debugSelect(.duplicate)
        check(deletion.changed && !deletion.stale && deletion.rows.first?.ids.count == 2 && deletion.notice.stringValue.isEmpty,
              "successful retry clears the failure and remaining groups support further review")
        deletion.finish(nil)
        check(reportedChange, "closing still refreshes the viewer")
        do {
            let scopedSource = SearchFakeLibrary()
            scopedSource.cleanupNamespace = "fixture"
            scopedSource.analysisResult = image
            scopedSource.identity = library.identity
            let scopedDeletion = PendingDeletionProbe()
            scopedDeletion.simulateSuccess = true
            scopedSource.deletionProvider = scopedDeletion
            let scopedAlbum = LibraryAlbum(id: "album-1", title: "Trip", membership: [.remove])
            let scopedWindow = CleanupWindowController(parent: parent, source: .photos(scopedSource, liveAssets(2, 1, []), scopedAlbum.title, scopedAlbum, false)) { _ in }
            scopedWindow.present()
            await waitForChange { scopedWindow.run?.finished == true }
            guard let scopedKey = scopedWindow.run?.photos["photos:fixture:1"]?.key, let scopedStore = scopedWindow.decisions else { return 1 }
            do { try scopedStore.setStaged(true, for: [scopedKey]) } catch { return 1 }
            scopedWindow.section = .pending
            scopedWindow.refresh()
            var sawAlbumWaiting = false
            scopedDeletion.beforeFailure = {
                sawAlbumWaiting = scopedWindow.debugProgressText == cleanupText("deletionWaiting")
            }
            let acceptScopedDeletion = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if NSApp.modalWindow != nil { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                }
            }
            RunLoop.main.add(acceptScopedDeletion, forMode: .modalPanel)
            scopedWindow.debugTrash()
            acceptScopedDeletion.invalidate()
            await waitForChange { !scopedWindow.checking }
            check(scopedDeletion.calls == 1 && sawAlbumWaiting && scopedWindow.debugProgressText != cleanupText("deletionWaiting"),
                  "album-scoped Photos deletion shows and clears the waiting status without local verification")
            scopedWindow.finish(nil)
        }
        let expiring = SearchFakeLibrary()
        expiring.cleanupNamespace = "fixture"
        let expired = liveAssets(1, 1, [])
        expired.cleanupHistory = .init(scope: "all", libraryIdentifier: "fixture", token: Data([1]),
                                       changes: { _ in nil }, isCurrent: { false })
        let retrying = CleanupWindowController(parent: parent, source: .photos(expiring, expired, "All", nil, false)) { _ in }
        retrying.present()
        for attempt in 1...3 {
            await waitForChange { expiring.loads.count == attempt }
            check(expiring.loads.count == attempt, "expired token automatically retries without a notification")
            expiring.loads.last?.finish([], expired)
        }
        check(retrying.stale && retrying.notice.stringValue == cleanupText("changing"), "retry limit leaves a manual recovery path")
        retrying.finish(nil)
        do {
            let syncing = SearchFakeLibrary()
            syncing.cleanupNamespace = "fixture"
            syncing.analysisResult = image
            let index = CleanupIndex(root: fixtures.appendingPathComponent("sync-retry-index"), retention: .forever)
            let scanner = CleanupBackgroundScanner(provider: syncing, index: index, enabled: { true },
                retention: { .forever }, sort: { LibrarySortOrder() }, debounce: .seconds(30))
            scanner.start(after: .seconds(30))
            let waiting = CleanupWindowController(parent: parent, source: .photos(syncing, expired, "All", nil, false)) { _ in }
            waiting.backgroundScanner = scanner
            waiting.present()
            for attempt in 1...3 {
                await waitForChange { syncing.loads.count == attempt }
                syncing.loads.last?.finish([], expired)
            }
            check(waiting.stale && waiting.refreshingLibrary && !waiting.canDelete &&
                  waiting.notice.stringValue == cleanupText("retryingChanges"), "an expired opening snapshot schedules automatic recovery")
            if let panel = waiting.window, let content = panel.contentView {
                for (theme, width) in [(NSAppearance.Name.aqua, 1120), (.darkAqua, 640)] {
                    panel.appearance = NSAppearance(named: theme)
                    panel.setContentSize(NSSize(width: width, height: 520))
                    content.layoutSubtreeIfNeeded()
                    panel.displayIfNeeded()
                    try? await Task.sleep(for: .milliseconds(150))
                    capturePanel(panel, "automatic-retry-\(width)")
                }
                let rescan = descendants(content).compactMap { $0 as? NSButton }.first { $0.title == cleanupText("retry") }
                check(rescan?.isEnabled == true, "manual rescan stays available during automatic retry delay")
                rescan?.performClick(nil)
                check(syncing.loads.count == 4, "manual rescan bypasses the delay")
                syncing.loads.last?.finish([], liveAssets(1, 2, ["0"]))
                await waitForChange { waiting.run?.finished == true }
                check(!waiting.stale && waiting.run?.snapshotPersisted == true, "manual rescan restores a current window")
            }
            waiting.finish(nil)
            _ = scanner.finishBeforeTermination {}
        }
        let stopSource = SearchFakeLibrary()
        stopSource.cleanupNamespace = "fixture"
        let stopped = CleanupWindowController(parent: parent, source: .photos(stopSource, liveAssets(1, 1, []), "All", nil, false)) { _ in }
        stopped.present()
        stopped.performReviewAction("stop")
        stopped.libraryChanged()
        check(stopped.run?.stopped == true && stopped.notice.stringValue != cleanupText("syncing"), "manual stop forbids automatic reload")
        stopped.finish(nil)
        let liveLibrary = SearchFakeLibrary()
        liveLibrary.analysisResult = image
        liveLibrary.cleanupNamespace = "fixture"
        liveLibrary.identity = { asset in
            let digest = SHA256.hash(data: Data((asset.id == "3" ? "other" : "group").utf8))
            return LibraryResourceIdentity([LibraryResourceFingerprint(type: 1, format: "png", digest: digest)])
        }
        let liveIndex = CleanupIndex(root: fixtures.appendingPathComponent("live-index"), retention: .forever)
        let liveReview = CleanupLibraryReview(source: .photos(liveLibrary, liveAssets(3, 1, []), "All", nil, false), index: liveIndex)
        let liveWindow = CleanupWindowController(parent: parent, library: liveReview) { _ in }
        liveWindow.present()
        func waitForSync() async {
            let liveDeadline = Date().addingTimeInterval(10)
            while (liveWindow.run?.finished != true || liveWindow.stale) && Date() < liveDeadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        await waitForSync()
        liveWindow.debugSelect(.duplicate)
        liveWindow.debugFocusFirst()
        liveWindow.debugTogglePreview()
        guard let content = liveWindow.window?.contentView,
              let pair = descendants(content).compactMap({ $0 as? CleanupComparisonView }).first else { return 1 }
        pair.togglePreview()
        content.layoutSubtreeIfNeeded()
        await waitForChange { liveLibrary.requests.contains { $0.asset == "2" && $0.size.width > CleanupScanner.analysisMaxPixel && $0.size.width < 2048 } }
        let candidateView = pair.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }.last?.imageView
        pair.moveCandidate(by: 1)
        check(candidateView?.currentImage != nil, "a prepared B appears before the next run loop turn")
        pair.moveCandidate(by: -1)
        let pinned = pair.photoID(side: 0), other = pair.photoID(side: 1)
        let frame = pair.convert(pair.bounds, to: nil)
        let pairActions = descendants(pair).compactMap { $0 as? NSButton }.filter {
            let id = $0.identifier?.rawValue ?? ""
            return id.hasPrefix("cleanup.keep.") || id.hasPrefix("cleanup.stage.")
        }
        liveWindow.libraryChanged()
        check(liveWindow.helpContext.lines.isEmpty, "sync blocks review shortcuts")
        check(liveWindow.stale && !liveWindow.canDelete && !liveWindow.actionKeys.contains("keep"), "refresh revokes actions immediately")
        check(pairActions.count == 4 && pairActions.allSatisfy { !$0.isHiddenOrHasHiddenAncestor && !$0.isEnabled },
              "library refresh disables card actions in place")
        await waitForChange { liveLibrary.loads.count == 1 }
        let late = liveLibrary.loads.last
        liveWindow.libraryChanged()
        await waitForChange { liveLibrary.loads.count == 2 }
        liveLibrary.loads.last?.finish([], liveAssets(4, 2, ["3"]))
        late?.finish([], liveAssets(0, 3, ["0", "1", "2"]))
        await waitForSync()
        content.layoutSubtreeIfNeeded()
        check(liveWindow.run?.session.duplicates.values.first?.count == 3, "the inserted photo is outside the original group")
        check(liveWindow.run?.refreshedCount == 1, "the newest delta adds one photo")
        check(liveWindow.run?.refreshedCount == 1 && liveWindow.focused?.ids.count == 3 && pinned != nil && other != nil &&
              pair.photoID(side: 0) == pinned && pair.photoID(side: 1) == other && pair.convert(pair.bounds, to: nil) == frame,
              "live delta retains both panes, their frame and the newest generation")
        check(pairActions.allSatisfy { !$0.isHiddenOrHasHiddenAncestor && $0.isEnabled }, "a current comparison regains its actions")
        let readCount = liveLibrary.requests.count
        pair.moveCandidate(by: 1)
        let liveDeadline = Date().addingTimeInterval(3)
        while !liveLibrary.requests.dropFirst(readCount).contains(where: { $0.asset == "2" && $0.size.width >= 2048 }) && Date() < liveDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        check(liveLibrary.requests.dropFirst(readCount).contains { $0.asset == "2" && $0.size.width >= 2048 },
              "the retained comparison loads its next candidate from the current run")
        liveWindow.libraryChanged()
        await waitForChange { liveLibrary.loads.count == 3 }
        liveLibrary.loads.last?.finish([], liveAssets(4, 4, ["2"], live: ["2"]))
        await waitForSync()
        check(liveWindow.focused == nil && liveWindow.selected.isEmpty && liveWindow.notice.stringValue == cleanupText("updates"),
              "a changed candidate returns to the list without retargeting")
        liveWindow.selected = ["photos:fixture:0", "photos:fixture:1"]
        liveWindow.libraryChanged()
        await waitForChange { liveLibrary.loads.count == 4 }
        liveLibrary.loads.last?.finish([], liveAssets(4, 5, ["1"], live: ["1", "2"]))
        await waitForSync()
        check(liveWindow.selected == ["photos:fixture:0"], "grid selection follows unchanged versions only")
        // Two different originals have the same synthetic preview and quality.
        liveWindow.section = liveWindow.run?.matches.first?.evidence == nil ? .similar : .visual
        liveWindow.refresh()
        content.layoutSubtreeIfNeeded()
        let tie = cleanupText("reason.tie")
        check(liveWindow.grid.visibleItems().contains {
            $0.view.toolTip?.contains(tie) == true && $0.view.accessibilityLabel()?.contains(tie) == true
        }, "grid and accessibility explain the actual tie breaker after incremental restore")
        liveWindow.debugFocusFirst()
        liveWindow.debugTogglePreview()
        check(descendants(content).compactMap { $0 as? CleanupComparisonBadges }.contains {
            $0.toolTip?.contains(tie) == true && $0.accessibilityLabel()?.contains(tie) == true
        }, "the comparison star exposes the same deciding metric")
        if let target = liveWindow.focused, let panel = liveWindow.window, let store = liveWindow.decisions,
           target.ids.count >= 2, let first = liveWindow.run?.photos[target.ids[0]], let second = liveWindow.run?.photos[target.ids[1]],
           let x = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7) {
            check(!liveWindow.helpContext.lines.contains { $0.hasPrefix("X ") } && !liveWindow.actionKeys.contains("ignore"),
                  "similar comparisons omit the old dismissal command")
            panel.appearance = NSAppearance(named: .darkAqua)
            try? await Task.sleep(for: .milliseconds(150))
            capturePanel(panel, "similar-comparison")
            let before = store.history
            panel.sendEvent(x)
            check(store.history == before && liveWindow.focused?.id == target.id, "X leaves the current comparison and decisions intact")
            do { try store.setDecision(.notSimilar, between: first.key, and: second.key) } catch { return 1 }
            liveWindow.refresh()
            check(liveWindow.rows.contains { $0.id == target.id } && store.decision(first.key, second.key) == .notSimilar,
                  "a stored Not similar decision leaves the matching result available")
        } else { check(false, "two current candidates for legacy dismissal compatibility") }
        liveLibrary.cleanupNamespace = "another-library"
        liveWindow.libraryChanged()
        liveWindow.refresh()
        liveWindow.debugSelect(.duplicate)
        check(liveWindow.stale && liveWindow.run == nil && liveWindow.rows.isEmpty && !liveWindow.canDelete,
              "a later section change cannot redisplay the previous library")
        liveWindow.finish(nil)
        liveReview.discard()
        guard let window = review.window else { return 1 }
        func cancelConfirmation(_ label: String, destructive: Bool, expected: String? = nil,
                                controller: CleanupWindowController? = nil, operation: () -> Void) {
            let controller = controller ?? review
            var presented = false
            let before = controller.decisions?.staged
            // Capture the dialog after the opening animation finishes.
            let timer = Timer(timeInterval: expected == nil ? 0.1 : 0.45, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let panel = NSApp.modalWindow, let content = panel.contentView else { return }
                    presented = true
                    let buttons = descendants(content).compactMap { $0 as? NSButton }
                    if let expected {
                        let labels = descendants(content).compactMap { ($0 as? NSTextField)?.stringValue }
                        check(labels.contains { $0.contains(expected) }, "\(label) explains the affected photos")
                        if expected == cleanupText("deleteAllHint") {
                            check(labels.contains { $0.contains(cleanupText("stageLast")) && !$0.contains(cleanupText("last")) },
                                  "the last-copy warning distinguishes queuing from final deletion")
                        }
                        let capture = expected == cleanupText("deleteAllHint") ? "delete-all" : "keep-conflict"
                        capturePanel(panel, controller !== review ? "album-removal" : destructive && expected != cleanupText("deleteAllHint") ? "pending-files" : capture)
                        if controller !== review {
                            let names = descendants(content).compactMap { $0 as? NSTextView }.first { $0.string.contains("IMG_") }
                            check(names?.string == "#1 · IMG_0003.JPG\n#2 · IMG_0003.JPG", "the confirmation identifies the two same-name photos in grid order")
                            check(!labels.contains { $0.contains(cleanupText("last")) || $0.contains(cleanupText("warning")) },
                                  "album removal does not warn of deleting the last copy")
                        }
                    }
                    let accept = buttons.first(where: \.hasDestructiveAction)
                    check((accept != nil) == destructive, "\(label) destructive style")
                    if destructive {
                        check(accept?.keyEquivalent == "" && buttons.contains { $0.keyEquivalent == "\u{1b}" },
                              "final deletion is not bound to Return and supports Escape")
                    }
                    NSApp.abortModal()
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            operation()
            timer.invalidate()
            check(presented && controller.decisions?.staged == before && !controller.checking, "\(label) can be cancelled without changing the draft")
        }
        func confirmKeepOverride(accept: Bool, operation: () -> Void) {
            var presented = false
            let warning = L10n.f("cleanup.ui.overrideKeep", "%d 张照片已保留。将它们加入待删除会覆盖之前的保留决定。", 1)
            let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let root = NSApp.modalWindow?.contentView else { return }
                    presented = true
                    check(descendants(root).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(warning) },
                          "manually queuing a protected photo warns that its keep decision will be replaced")
                    if accept { NSApp.stopModal(withCode: .alertFirstButtonReturn) } else { NSApp.abortModal() }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            operation()
            timer.invalidate()
            check(presented, "manual staging asks before overriding protection")
        }
        let albumSource = SearchFakeLibrary()
        albumSource.cleanupNamespace = "fixture"
        albumSource.identity = library.identity
        albumSource.analysisResult = image
        albumSource.deletionProvider = probe
        albumSource.canEditAlbumMembership = true
        let editable = LibraryAlbum(id: "favorites", title: "Summer", membership: .remove)
        // Assets 3 and 5 share a filename, dimensions and modification date.
        let members = FakeAssets(count: 3, offset: 3, modificationDate: updated)
        let albumPanel = CleanupWindowController(parent: parent, source: .photos(albumSource, members, editable.title, editable, false)) { _ in }
        albumPanel.present()
        guard let albumRun = albumPanel.run, let albumRoot = albumPanel.window?.contentView else { return 1 }
        albumRun.paused = true
        albumPanel.section = .pending
        do { try albumPanel.decisions?.setStaged(true, for: Set(drafts.prefix(1))) } catch { return 1 }
        var albumKeys = Set<CleanupKey>()
        for i in [0, 2] {
            guard let (photo, _) = await albumRun.readAsset(members.item(at: i), respectPause: false) else { return 1 }
            albumKeys.insert(photo.key)
        }
        do { try albumPanel.decisions?.setStaged(true, for: albumKeys) } catch { return 1 }
        let end = Date().addingTimeInterval(12)
        while albumRun.pendingReview.isChecking && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        albumPanel.refresh()
        check(albumPanel.rows.count == 2 && !albumPanel.canDelete && albumPanel.debugProgressText.contains(cleanupText("waitForScan")),
              "a paused album explains that verification alone does not enable deletion")
        albumRun.paused = false
        while !albumRun.finished && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        albumRoot.layoutSubtreeIfNeeded()
        let titles = albumPanel.grid.visibleItems().compactMap { $0.view.toolTip }
        check(titles.contains { $0.hasPrefix("#1 · IMG_0003.JPG") } && titles.contains { $0.hasPrefix("#2 · IMG_0003.JPG") },
              "same-name photos in the pending grid can be matched to the confirmation")
        do {
            // Completing the scan can reload the grid before its thumbnail tasks run.
            func thumbnailsReady() -> Bool {
                let cells = albumPanel.grid.visibleItems()
                return cells.count == 2 && cells.allSatisfy { cell in
                    cell.view.subviews.contains { ($0 as? NSImageView)?.image != nil }
                }
            }
            let deadline = Date().addingTimeInterval(3)
            while !thumbnailsReady() && Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            check(thumbnailsReady(), "both same-name photos have visible thumbnails before preview")
            albumRoot.layoutSubtreeIfNeeded()
            guard let rep = albumRoot.bitmapImageRepForCachingDisplay(in: albumRoot.bounds) else { return 1 }
            albumRoot.cacheDisplay(in: albumRoot.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: screenshots.appendingPathComponent("pending-same-name.png"))
            let second = IndexPath(item: 1, section: 0)
            albumPanel.grid.selectionIndexPaths = [second]
            albumPanel.grid.delegate?.collectionView?(albumPanel.grid, didSelectItemsAt: [second])
            albumPanel.debugTogglePreview()
            check(descendants(albumRoot).compactMap { $0 as? NSTextField }.contains {
                !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == "#2 · IMG_0003.JPG"
            }, "preview identifies the selected second copy with the same number as the grid")
            albumPanel.leave()
        } catch { return 1 }
        let remove = descendants(albumRoot).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.remove" }
        let explanation = L10n.f("membership.confirmRemove", "Remove %1$d from %2$@", 2, editable.title)
        cancelConfirmation("album removal", destructive: true, expected: explanation, controller: albumPanel) { remove?.performClick(nil) }
        check(probe.calls == 0 && albumPanel.decisions?.staged.count == 3, "album cancellation preserves out-of-scope marks too")
        previewFromList("#2 · IMG_0003.JPG") { remove?.performClick(nil) }
        check(albumPanel.focused?.id == "photos:fixture:5" && !albumPanel.checking && probe.calls == 0 &&
              albumPanel.decisions?.staged.count == 3, "a same-name link opens the second asset without removing it from the album")
        if let failure = LibraryDeletionError.failed.errorDescription {
            albumPanel.finishLibraryCheck(deleted: true, failure: failure)
            check(albumPanel.stale && albumPanel.notice.stringValue.contains(failure) &&
                  albumPanel.notice.toolTip?.contains(cleanupText("changed")) == true, "a rescan warning preserves the write failure in an album")
        }
        albumPanel.finish(nil)
        let membership = AlbumRemovalProbe()
        albumSource.membershipProvider = SystemPhotoLibraryMembership(access: membership)
        let scopeAlbum = LibraryAlbum(id: "scope", title: "Scope", membership: .remove)
        let scopeAssets = FakeAssets(count: 5, offset: 2, modificationDate: updated)
        let scopePanel = CleanupWindowController(parent: parent, source: .photos(albumSource, scopeAssets, "Scope", scopeAlbum, false)) { _ in }
        scopePanel.present()
        await waitForChange { scopePanel.isScanFinished }
        await checkPendingScope(scopePanel, check: check)
        check(membership.removed == Set((2...6).map(String.init)) && probe.calls == 0,
              "album removal writes exactly the five confirmed keys without deleting originals")
        scopePanel.finish(nil)
        func key(_ code: UInt16, _ characters: String) {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                window.sendEvent(event)
            }
        }
        window.makeKeyAndOrderFront(nil)
        review.debugFocusFirst()
        check(review.helpContext.lines.contains { $0.hasPrefix("↩") } && !review.helpContext.lines.contains { $0.hasPrefix("1 ") } &&
              review.helpContext.lines.filter { $0.hasPrefix("Esc") } == [ContextHelp.closeCleanup], "grid help has one exit and no keep commands")
        let button = FocusButton()
        window.contentView?.addSubview(button)
        window.makeFirstResponder(button)
        check(!review.helpContext.lines.contains { $0.hasPrefix("↩") }, "control focus hides grid-only commands")
        key(49, " ")
        key(36, "\r")
        check(button.keys == [49, 36] && review.focused == nil, "focused control receives Space and Return")
        window.makeFirstResponder(review.grid)
        button.removeFromSuperview()
        if let decisions = review.decisions, let first = review.run?.photos.values.first {
            do { try decisions.retain([first.key]) } catch { return 1 }
            let undo = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
            do {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    let target = NSApp.target(forAction: undo.action!, to: nil, from: undo) as? NSMenuItemValidation
                    check(target?.validateMenuItem(undo) == true, "undo initially available")
                    check(NSApp.sendAction(undo.action!, to: nil, from: undo), "send Edit menu undo")
                    check(!decisions.isProtected(first.key) && target?.validateMenuItem(undo) == false, "undo reverts the active review once")
                }
            } catch { check(false, "focus cleanup for menu routing") }
        }
        let layouts: [(NSAppearance.Name, NSSize)] = [(.aqua, NSSize(width: 640, height: 420)), (.darkAqua, NSSize(width: 640, height: 420)),
            (.aqua, NSSize(width: 1040, height: 720)), (.darkAqua, NSSize(width: 1040, height: 720)),
            (.aqua, NSSize(width: 1440, height: 900)), (.darkAqua, NSSize(width: 1440, height: 900))]
        func batchHint(in view: NSView) -> NSTextField? {
            descendants(view).compactMap { $0 as? NSTextField }.first {
                !$0.isHiddenOrHasHiddenAncestor && $0.stringValue == cleanupText("batchHint")
            }
        }
        // AppKit can accept a tint without drawing it on a bordered button.
        func hasRedSymbol(_ button: NSButton, in view: NSView, bitmap: NSBitmapImageRep) -> Bool {
            let frame = button.convert(button.bounds, to: view).intersection(view.bounds)
            guard !frame.isEmpty else { return false }
            let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
            let y = view.isFlipped ? frame.minY : view.bounds.height - frame.maxY
            var red = 0
            for py in Int(y * scale)..<Int((y + frame.height) * scale) {
                for px in Int(frame.minX * scale)..<Int(frame.maxX * scale) {
                    if let c = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                       c.redComponent - max(c.greenComponent, c.blueComponent) > 0.15 {
                        red += 1
                        if red > 4 { return true }
                    }
                }
            }
            return false
        }
        func capture(_ mode: String, _ name: NSAppearance.Name, _ size: NSSize) async {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                check(false, "cannot capture \(mode)"); return
            }
            let active = descendants(view).first { !$0.isHiddenOrHasHiddenAncestor &&
                (review.focused != nil ? $0 is CleanupComparisonView : $0 is CleanupGridView) }
            let inset: CGFloat = review.focused == nil && size.width >= 920 ? 244 : 32
            check((active?.bounds.width ?? 0) >= view.bounds.width - inset - 1,
                  "\(mode) fills the available content width at \(size.width)")
            check(view.bounds.width <= size.width + 1, "\(mode) fits the requested window width at \(size.width)")
            if let hint = batchHint(in: view) {
                check((mode == "compare" || mode == "keep-locked") && hint.bounds.width + 1 >= hint.intrinsicContentSize.width,
                      "the single-selection hint fits the comparison footer at \(size.width)")
            } else if mode == "compare" {
                check(false, "missing single-selection hint at \(size.width)")
            }
            for button in descendants(view).compactMap({ $0 as? NSButton }) where
                button.identifier?.rawValue.hasPrefix("cleanup.") == true && !button.isHiddenOrHasHiddenAncestor {
                let frame = button.convert(button.bounds, to: view)
                check(view.bounds.contains(frame), "\(button.title) stays inside \(mode) at \(size.width)")
                if button.identifier?.rawValue.hasPrefix("cleanup.keep.") == true, let cell = button.cell {
                    check(button.superview?.bounds.contains(button.frame) == true,
                          "\(button.title) stays within its own card at \(size.width)")
                    let title = cell.titleRect(forBounds: button.bounds)
                    check(title.height <= button.bounds.height && title.width + 1 >= button.attributedTitle.size().width,
                          "\(button.title) fits on one line at \(size.width) in \(title)")
                }
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            if ["pair", "compare", "batch"].contains(mode) {
                let button = descendants(view).first { $0.identifier?.rawValue == "cleanup.deleteAll" } as? NSButton
                check(button.map { !$0.isHiddenOrHasHiddenAncestor && $0.isEnabled && $0.imagePosition != .imageOnly &&
                    $0.title == cleanupText("deleteAll") && hasRedSymbol($0, in: view, bitmap: rep) } == true,
                    "Delete all has visible red text in \(mode) at \(size.width) in \(name.rawValue)")
            }
            if size.width == 640 && (mode == "compare" || mode == "pair") {
                let pending = descendants(view).compactMap { $0 as? NSButton }.first {
                    $0.identifier?.rawValue == "cleanup.pending" && !$0.isHiddenOrHasHiddenAncestor
                }
                if let pending {
                    check(hasRedSymbol(pending, in: view, bitmap: rep) == (mode == "pair"),
                          "compact trash icon is red only with pending photos in \(name.rawValue)")
                } else { check(false, "missing compact pending control") }
            }
            let suffix = name == .aqua ? "" : "-dark"
            guard let png = rep.representation(using: .png, properties: [:]) else { check(false, "PNG capture"); return }
            do { try png.write(to: screenshots.appendingPathComponent("\(mode)-\(Int(size.width))\(suffix).png")) }
            catch { check(false, "saving \(mode) screenshot") }
        }
        for (name, size) in layouts {
            window.appearance = NSAppearance(named: name)
            window.setContentSize(size)
            for mode in ["grid", "compare"] {
                if mode == "compare" {
                    guard let first = review.rows.first?.ids.first else { return 1 }
                    review.selected = [first]
                    key(36, "\r")
                    check(review.focused != nil, "enter opens comparison")
                }
                await capture(mode, name, size)
                if mode == "compare", let group = review.focused {
                    guard let probe = CleanupComparisonLayoutSelfTest(review, directory: screenshots, check: check),
                          let root = window.contentView,
                          let box = descendants(root).compactMap({ $0 as? NSButton }).first(where: {
                              $0.action == NSSelectorFromString("selectPhoto:") && $0.tag == 1
                          }) else { return 1 }
                    await probe.exerciseModes("\(Int(size.width))-\(name.rawValue)")
                    let label = "multi-\(Int(size.width))-\(name == .aqua ? "light" : "dark")"
                    await probe.measure(label) {
                        box.performClick(nil)
                        check(review.selected == Set(group.ids.prefix(2)), "select two photos")
                        probe.checkpoint(label + "-two", capture: true)
                        box.performClick(nil)
                        review.feedback("sample.jpg", undoable: true)
                        probe.checkpoint("feedback")
                        probe.bar.dismiss()
                    }
                }
            }
            key(53, "\u{1b}")
            check(review.focused == nil && review.current == review.rows.first?.id, "Escape restores original group")
            window.contentView?.layoutSubtreeIfNeeded()
            if let view = window.contentView, let grid = descendants(view).first(where: { $0 is CleanupGridView }) {
                let frame = grid.convert(grid.bounds, to: view)
                check(view.bounds.contains(frame) && frame.height >= view.bounds.height - 160,
                      "returning to the grid keeps it below the toolbar and fills the window: \(frame) in \(view.bounds)")
            }
            review.selected.removeAll()
            review.refresh()
        }
        if let content = window.contentView, let group = review.rows.first {
            let firstCopy = cleanupText("firstCopy")
            check(review.grid.visibleItems().contains { $0.view.toolTip?.contains(firstCopy) == true },
                  "the grid explains that identical copies use the first photo by default")
            cancelConfirmation("all suggestions", destructive: false) { review.performReviewAction("suggested") }
            cancelConfirmation("last photo", destructive: false) { review.performReviewAction("stage", targets: Set(group.ids)) }
            key(36, "\r")
            let views = descendants(content)
            let badges = views.compactMap { $0 as? CleanupComparisonBadges }
            check(badges.contains { !$0.isHiddenOrHasHiddenAncestor && $0.toolTip?.contains(firstCopy) == true },
                  "the comparison explains why the first identical copy is suggested")
            let boxes = views.compactMap { $0 as? NSButton }.filter { $0.action == NSSelectorFromString("selectPhoto:") && !$0.isHiddenOrHasHiddenAncestor }
            check(boxes.count == 2 && boxes.allSatisfy { $0.title.contains(L10n.t("cleanup.compare.select", "选择照片")) },
                  "visible comparison checkboxes describe selection")
            boxes.first?.performClick(nil)
            // AppKit can deliver a final deselection after a double-click hides the grid.
            review.grid.selectionIndexPaths = []
            review.grid.delegate?.collectionView?(review.grid, didDeselectItemsAt: [IndexPath(item: 0, section: 0)])
            check(review.selected == [group.ids[0]] && review.decisions?.history.isEmpty == true,
                  "selection alone does not stage or review")
            check(review.actionKeys.contains("keep") && review.actionKeys.contains("stage"), "menu follows the visible checkmark")
            let commands = NSMenu()
            commands.addItem(withTitle: cleanupText("actions"), action: nil, keyEquivalent: "")
            review.menuNeedsUpdate(commands)
            check(commands.items.map(\.title) == [cleanupText("actions"), cleanupText("full")], "pull-down only lists maintenance actions")
            let menu = review.reviewMenu(ids: [group.ids[1]])
            check(menu?.items.contains(where: { $0.title.hasPrefix(cleanupText("stage")) }) == true,
                  "context menu exposes actions for the targeted photo")
            func action(_ name: String) -> NSButton? {
                descendants(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.\(name)" && !$0.isHiddenOrHasHiddenAncestor }
            }
            func hasFeedback(_ text: String) -> Bool {
                descendants(content).compactMap { $0 as? NSTextField }.contains {
                    $0.identifier?.rawValue == "cleanup.feedback" && !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains(text)
                }
            }
            check(action("keep.0")?.isEnabled == true && action("stage.1")?.isEnabled == true, "direct comparison actions")
            check(action("retain")?.accessibilityHelp() == cleanupText("retainHint"), "Keep explains where to find the retained photos")
            func queueGroup(_ ids: [String]) {
                let before = review.decisions?.staged ?? []
                let keys = Set(ids.compactMap { review.run?.photos[$0]?.key })
                let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                    MainActor.assumeIsolated {
                        guard let content = NSApp.modalWindow?.contentView else { return }
                        let buttons = descendants(content).compactMap { $0 as? NSButton }
                        let accept = buttons.first(where: \.hasDestructiveAction)
                        check(accept?.title == L10n.f("cleanup.ui.queueGroup", "将本组可删除的 %d 张加入待删除", keys.count),
                              "Delete all confirms the eligible count and staging only")
                        if let accept { accept.performClick(nil) } else { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                    }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                action("deleteAll")?.performClick(nil)
                timer.invalidate()
                check(review.decisions?.staged == before.union(keys), "queue only the eligible group including offscreen photos")
                if review.decisions?.staged != before { review.undoReview() }
                check(review.decisions?.staged == before && review.focused?.ids == group.ids, "one undo restores the group")
            }
            check(batchHint(in: content) != nil, "one check in a larger group explains how to keep multiple photos")
            check(action("keep") == nil && action("keep.0")?.title.contains("2") == true,
                  "one checked photo has no duplicate keep button and the card shows its impact")
            check(action("keep.0")?.toolTip?.hasSuffix("(1)") == true && action("keep.1")?.toolTip?.hasSuffix("(2)") == true &&
                  action("stage.1")?.toolTip?.hasSuffix("(⌫)") == true &&
                  action("retain")?.toolTip?.hasSuffix("(B)") == true && action("later")?.toolTip?.hasSuffix("(S)") == true,
                  "card and group tooltips show their shortcuts")
            boxes.last?.performClick(nil)
            check(batchHint(in: content) == nil && action("keep")?.title.contains("2") == true && review.selected.count == 2,
                  "two checks replace the hint with the batch action")
            check(action("keep")?.title.contains(L10n.f("cleanup.ui.pendingCount", "%d pending deletion", 1)) == true,
                  "the batch title distinguishes two selected photos from one queued photo")
            let conflict = L10n.f("cleanup.ui.keepConflict", "%d checked", 1)
            cancelConfirmation("keeping only A with two checks", destructive: false, expected: conflict) { key(18, "1") }
            cancelConfirmation("keeping only B with two checks", destructive: false, expected: conflict) { key(19, "2") }
            cancelConfirmation("the B card with two checks", destructive: false, expected: conflict) { action("keep.1")?.performClick(nil) }
            cancelConfirmation("the A menu with two checks", destructive: false, expected: conflict) {
                guard let menu = review.reviewMenu(ids: [group.ids[0]]),
                      let index = menu.items.firstIndex(where: { $0.title == cleanupKeepTitle(2, compact: false) }) else { return }
                menu.performActionForItem(at: index)
            }
            check(review.selected == Set(group.ids.prefix(2)) && review.focused?.id == group.id,
                  "cancelling the conflicting choice preserves both checks and the group")
            for (name, size) in layouts.prefix(4) {
                window.appearance = NSAppearance(named: name)
                window.setContentSize(size)
                await capture("batch", name, size)
            }
            boxes.last?.performClick(nil)
            check(batchHint(in: content) != nil, "returning to a single check restores the hint")
            boxes.last?.performClick(nil)
            action("keep")?.performClick(nil)
            check(review.decisions?.staged.map(\.id) == [group.ids[2]], "batch keep queues just the unchecked third photo")
            action("undo")?.performClick(nil)
            check(review.focused?.id == group.id && review.decisions?.staged.isEmpty == true,
                  "Undo returns to the three-photo comparison")
            check((window.firstResponder as? ZoomableImageView)?.isHiddenOrHasHiddenAncestor == false,
                  "undo restores focus to the reopened image")
            cancelConfirmation("Delete all", destructive: true, expected: cleanupText("deleteAllHint")) { action("deleteAll")?.performClick(nil) }
            guard let groupStore = review.decisions, let member = review.run?.photos[group.ids[0]] else { return 1 }
            let other = groupStore.makeSession()
            for change in ["Return", "Escape", "group", "order", "lock"] {
                let before = groupStore.staged
                var presented = false
                let timer = Timer(timeInterval: 0.15, repeats: true) { _ in
                    MainActor.assumeIsolated {
                        guard let alert = NSApp.modalWindow, let root = alert.contentView else { return }
                        if presented { NSApp.abortModal(); return }
                        presented = true
                        check(review.checking && !review.windowShouldClose(window) && action("deleteAll")?.isEnabled == false,
                              "group confirmation blocks reentry and close")
                        check((alert.initialFirstResponder as? NSButton)?.keyEquivalent == "\u{1b}", "Cancel has initial focus")
                        check(descendants(root).compactMap { $0 as? NSTextView }.allSatisfy {
                            $0.string.isEmpty || $0.textStorage?.attribute(.link, at: 0, effectiveRange: nil) == nil
                        }, "staging has no final-review links")
                        if review.checking { review.performReviewAction("deleteAll"); review.finish(nil) }
                        if change == "Return" || change == "Escape" {
                            let chars = change == "Return" ? "\r" : "\u{1b}"
                            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                windowNumber: alert.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                isARepeat: false, keyCode: change == "Return" ? 36 : 53) { alert.sendEvent(event) }
                            return
                        }
                        if change == "group" { review.focused = CleanupRow(id: "other", ids: group.ids, title: group.title) }
                        if change == "order" { review.focused?.ids.reverse() }
                        if change == "lock" { try? other.setLocked(true, for: member.key) }
                        NSApp.stopModal(withCode: .alertFirstButtonReturn)
                    }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                review.performReviewAction("deleteAll")
                timer.invalidate()
                check(presented && !review.checking && groupStore.staged == before && window.isVisible && !review.changed,
                      "\(change) leaves the queue and originals untouched and releases the lock")
                if groupStore.staged != before { review.undoReview() }
                if change == "lock" { try? other.undo() }
                review.focused = group
                review.refresh()
            }
            check(groupStore.history.isEmpty && probe.calls == 0 && group.ids.allSatisfy { id in
                guard let url = review.run?.photos[id]?.file?.urls.first else { return false }
                return (try? Data(contentsOf: url)) == data
            }, "cancelled and stale group staging make no file or library writes")
            queueGroup(group.ids)
            guard let retainRun = review.run, let retainComparison = views.compactMap({ $0 as? CleanupComparisonView }).first,
                  let aID = retainComparison.photoID(side: 0), let bID = retainComparison.photoID(side: 1),
                  let aKey = retainRun.photos[aID]?.key, let bKey = retainRun.photos[bID]?.key,
                  let remaining = group.ids.first(where: { $0 != aID && $0 != bID }) else { return 1 }
            check(review.helpContext.lines.contains { $0.hasPrefix("↑") } &&
                  !review.helpContext.lines.contains { $0.hasPrefix("X ") || $0.hasPrefix("L ") } &&
                  Set(review.actionKeys).isDisjoint(with: ["both", "complete", "ignore", "lock", "seen", "restore"]),
                   "three exact copies offer candidate navigation and the current review commands")
            key(49, " ")
            key(11, "b")
            check(action("retain") == nil && groupStore.history.isEmpty, "single-pane preview cannot keep a hidden photo")
            key(49, " ")
            key(11, "b")
            let keptRows = CleanupReviewState.rows(.kept, run: retainRun, decisions: groupStore)
            check(keptRows.allSatisfy { $0.ids.count == 1 } && keptRows.count == 2 &&
                  Set(keptRows.flatMap(\.ids)) == [aID, bID], "B keeps the two displayed photos and lists each once")
            check(groupStore.history.count == 1 && groupStore.decision(aKey, bKey) == .keepBoth && groupStore.staged.isEmpty,
                   "keeping A and B records just their pair decision without queuing any photos")
            let availableMatches = CleanupReviewState.rows(.duplicate, run: retainRun, decisions: groupStore).map { Set($0.ids) }
            check(Set(availableMatches) == Set([Set([aID, remaining]), Set([bID, remaining])]),
                   "each match with the third photo remains available")
            action("undo")?.performClick(nil)
            check(review.focused?.id == group.id && groupStore.history.isEmpty, "undo Keep returns to the same group")
            review.leave()
            review.debugSelect(.duplicate)
            review.selected = [group.ids[2]]
            key(36, "\r")
            check(boxes.contains { $0.state == .on && $0.title.contains(review.run?.photos[group.ids[2]]?.name ?? "") },
                  "opening a later photo shows the selected photo as candidate B")
            key(53, "\u{1b}")
            review.selected = [group.ids[0]]
            review.debugFocusFirst()
            key(36, "\r")
            let compare = views.compactMap { $0 as? CleanupComparisonView }.first
            let panes = views.compactMap { $0 as? ComparePane }
            panes.first?.imageView.onMouseDown?()
            check(compare?.activeID == group.ids[0], "clicking A moves the keyboard target to A")
            key(37, "l")
            check(review.focused?.id == group.id && groupStore.history.isEmpty, "L leaves the active comparison and decisions intact")
            let firstName = member.name
            do { try groupStore.setLocked(true, for: member.key) } catch { return 1 }
            review.refresh()
            check(groupStore.isProtected(member.key) && badges.contains {
                !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel()?.contains(cleanupText("kept")) == true
            }, "an old lock appears as Kept in comparison")
            let twoQueued = L10n.f("cleanup.ui.keepQueue", "保留这张（%d 张待删）", 2)
            check(action("keep.1")?.accessibilityLabel()?.contains(twoQueued) == true &&
                  review.reviewMenu(ids: [group.ids[1]])?.items.contains { $0.title == twoQueued } == true,
                   "the card and menu count both photos affected by an explicit comparison choice")
            for (name, size) in layouts.prefix(4) {
                window.appearance = NSAppearance(named: name)
                window.setContentSize(size)
                await capture("keep-locked", name, size)
            }
            let lockedSide = review.comparisonSide(member.id) ?? 0
            let keepSide = lockedSide == 0 ? 1 : 0
            confirmKeepOverride(accept: false) { key(keepSide == 0 ? 18 : 19, keepSide == 0 ? "1" : "2") }
            check(groupStore.staged.isEmpty && groupStore.isProtected(member.key), "cancelling the comparison choice preserves the old lock")
            guard let keptCopy = retainRun.photos[group.ids[1]]?.key, let candidate = retainRun.photos[group.ids[2]]?.key else { return 1 }
            do { try groupStore.retain([keptCopy]) } catch { return 1 }
            review.leave()
            let suggestions = Timer(timeInterval: 0.1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard NSApp.modalWindow != nil else { return }
                    NSApp.stopModal(withCode: .alertFirstButtonReturn)
                }
            }
            RunLoop.main.add(suggestions, forMode: .modalPanel)
            review.performReviewAction("suggested")
            suggestions.invalidate()
            guard groupStore.staged == [candidate] else {
                check(false, "automatic suggestions queue only the unprotected exact duplicate"); return 1
            }
            check(groupStore.isProtected(member.key) && groupStore.isProtected(keptCopy),
                   "automatic suggestions preserve both the old lock and the keep decision")
            do { try groupStore.undo(); try groupStore.undo(); try groupStore.undo() } catch { return 1 }
            review.refresh()
            review.selected = [member.id]
            review.debugFocusFirst()
            key(36, "\r")
            panes.first?.imageView.onMouseDown?()
            key(51, "\u{7f}")
            check(review.decisions?.staged.map(\.id) == [group.ids[0]], "stage moves only the selected photo to the draft")
            check(review.focused?.ids.count == 2, "continue comparing remaining candidates in place")
            check(boxes.allSatisfy(\.isHiddenOrHasHiddenAncestor) && action("keep") == nil && action("stage.1") == nil &&
                  action("keep.1")?.toolTip?.contains(cleanupPairChoice(side: 1, compact: false)) == true,
                  "two remaining photos have direct actions without checkboxes")
            for (name, size) in layouts {
                window.appearance = NSAppearance(named: name)
                window.setContentSize(size)
                await capture("pair", name, size)
            }
            guard let decisions = review.decisions, let pair = review.focused,
                  let a = review.run?.photos[pair.ids[0]], let b = review.run?.photos[pair.ids[1]] else { return 1 }
            let prior = decisions.staged
            let pairKeys = review.helpContext.lines
            let pairMenu = NSMenu()
            pairMenu.addItem(withTitle: cleanupText("actions"), action: nil, keyEquivalent: "")
            review.menuNeedsUpdate(pairMenu)
            for id in pair.ids {
                let title = review.actionTitle("stage", ids: [id])
                check(pairMenu.items.filter { $0.title == title && $0.isEnabled }.count == 1, "one explicit pending command per photo")
            }
            check(decisions.staged == prior, "opening the comparison menu cannot change drafts")
            check(pairKeys.contains { $0.hasPrefix("1 ") } && pairKeys.contains { $0.hasPrefix("2 ") } &&
                  !pairKeys.contains { $0.hasPrefix("↑") } && pairKeys.filter { $0.hasPrefix("Esc") } == ["Esc   " + cleanupText("back")],
                  "pair help distinguishes the grid from candidate navigation")
            for photo in [a, b] {
                review.menuNeedsUpdate(pairMenu)
                let title = review.actionTitle("stage", ids: [photo.id])
                guard let index = pairMenu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else { return 1 }
                pairMenu.performActionForItem(at: index)
                check(decisions.staged == prior.union([photo.key]), "the menu queues the named side, regardless of keyboard focus")
                review.undoReview()
                check(review.focused?.ids == pair.ids && decisions.staged == prior, "undo restores the pair after a menu choice")
            }
            do {
                try decisions.retain([a.key])
                try decisions.setLocked(true, for: b.key)
            } catch { return 1 }
            review.refresh()
            let keptBadges = badges.filter {
                !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel()?.contains(cleanupText("kept")) == true
            }
            check(keptBadges.count == 2 && keptBadges.allSatisfy { $0.accessibilityRole() == .staticText },
                   "both kept and legacy locked photos have static Kept badges")
            check(review.reviewMenu(ids: [a.id])?.items.contains {
                $0.title.contains(cleanupText("keptSources")) || $0.title.contains(cleanupText("removeKeep"))
            } != true, "the photo menu offers no history or keep-source commands")
            guard let protectedProbe = CleanupComparisonLayoutSelfTest(review, directory: screenshots, check: check) else { return 1 }
            for (name, size) in layouts {
                window.appearance = NSAppearance(named: name)
                window.setContentSize(size)
                await capture("protected", name, size)
                let label = "protected-feedback-\(Int(size.width))-\(name == .aqua ? "light" : "dark")"
                await protectedProbe.measure(label) {
                    review.feedback(cleanupText("retainHint"))
                    protectedProbe.checkpoint(label, capture: true)
                    review.feedback(String(repeating: cleanupText("retainHint") + " ", count: 6))
                    protectedProbe.checkpoint("long-hint")
                    check(content.bounds.size == size, "a long hint without Undo cannot grow the comparison window")
                    protectedProbe.bar.dismiss()
                }
            }
            review.menuNeedsUpdate(pairMenu)
            let title = review.actionTitle("stage", ids: [a.id])
            guard let stageA = pairMenu.items.firstIndex(where: { $0.title == title && $0.isEnabled }) else { return 1 }
            confirmKeepOverride(accept: false) { pairMenu.performActionForItem(at: stageA) }
            check(decisions.staged == prior && decisions.isProtected(a.key), "cancelling from the comparison preserves Kept")
            confirmKeepOverride(accept: true) { pairMenu.performActionForItem(at: stageA) }
            check(decisions.staged == prior.union([a.key]) && !decisions.isProtected(a.key) && decisions.isProtected(b.key),
                   "confirming from the comparison queues only the named photo")
            review.undoReview()
            check(decisions.staged == prior && decisions.isProtected(a.key), "undo restores protection and the comparison")
            review.section = .kept
            review.leave()
            check(review.rows.count == 2 && review.rows.allSatisfy { $0.ids.count == 1 },
                   "Kept presents retained and old locked photos as single rows")
            review.selected = [b.id]
            review.refresh()
            confirmKeepOverride(accept: true) { action("stage")?.performClick(nil) }
            check(decisions.staged == prior.union([b.key]) && !decisions.isProtected(b.key) &&
                  review.rows.flatMap(\.ids) == [a.id], "explicit staging from Kept overrides the legacy lock and refreshes the list")
            review.undoReview()
            check(decisions.staged == prior && decisions.isProtected(b.key), "undo restores the legacy lock to Kept")
            do { try decisions.undo(); try decisions.undo() } catch { return 1 }
            review.refresh()
            action("pending")?.performClick(nil)
            check(review.section == .pending && review.rows.count == 1, "direct access to pending deletion")
            review.selected = [group.ids[0]]
            key(36, "\r")
            check(action("unstage.0")?.isEnabled == true && !descendants(content).compactMap { $0 as? NSButton }.contains {
                !$0.isHiddenOrHasHiddenAncestor && $0.title.hasPrefix(L10n.t("cleanup.trash", "移到废纸篓"))
            }, "a single item can be unstaged without offering to trash the entire draft")
            action("unstage.0")?.performClick(nil)
            check(review.decisions?.staged.isEmpty == true && review.rows.isEmpty, "removing a draft restores the photo")
            check(hasFeedback(firstName), "removing a draft names its photo")
            let obsolete = CleanupKey(id: group.ids[0], version: "older")
            let outside = CleanupKey(id: "files:other-folder", version: "abc")
            do { try review.decisions?.setStaged(true, for: [obsolete, outside]) } catch { return 1 }
            review.refresh()
            check(review.obsoleteDrafts == [obsolete] && review.actionKeys.contains("staleDrafts") &&
                  action("staleDrafts")?.isHiddenOrHasHiddenAncestor == false && action("staleDrafts")?.isEnabled == true,
                  "offer a direct button to discard an obsolete draft")
            action("staleDrafts")?.performClick(nil)
            check(review.decisions?.staged == [outside] && action("staleDrafts") == nil,
                  "a partial scope cannot discard unrelated drafts")
            if let decisions = review.decisions, let run = review.run {
                let keys = group.ids.compactMap { run.photos[$0]?.key }
                guard keys.count == 3 else { return 1 }
                do {
                    try decisions.setSeen(true, for: keys[0])
                    try decisions.setLocked(true, for: keys[0])
                    try decisions.setStaged(true, for: Set(keys.dropFirst()))
                } catch { return 1 }
                for category in [CleanupSection.kept, .pending, .quality] {
                    if category == .quality {
                        do { try decisions.setLocked(false, for: keys[0]) } catch { return 1 }
                    }
                    review.section = category
                    review.leave()
                    if category == .quality {
                        check(decisions.isSeen(keys[0]) && review.rows.flatMap(\.ids) == [keys[0].id],
                               "a legacy seen record leaves a quality issue available")
                    }
                    check(!review.rows.isEmpty, "\(category) contains fixture photos")
                    if category == .quality || category == .kept {
                        check(action("primary")?.title == cleanupText("view") && action("primary")?.toolTip?.contains("↩") == true,
                               "single-photo grids offer View and its shortcut")
                    }
                    if category == .pending {
                        check(review.grid.numberOfSections == 1 && review.grid.numberOfItems(inSection: 0) == 2,
                               "two pending photos share a single grid")
                        review.selected = [keys[1].id]
                        review.refresh()
                        let trash = descendants(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.primary" }
                        check(trash?.hasDestructiveAction == true && trash?.isEnabled == true, "pending grid marks the final action as destructive")
                        let all = L10n.f("photoLibrary.batch.all", "All %2$d photos in %1$@", cleanupText("pending"), 2)
                        cancelConfirmation("final deletion", destructive: true, expected: all) { review.debugTrash() }
                    }
                    for (name, size) in layouts {
                        window.appearance = NSAppearance(named: name)
                        window.setContentSize(size)
                        await capture(category.rawValue, name, size)
                    }
                    if category == .quality {
                        review.debugFocusFirst()
                        key(36, "\r")
                        let hints = review.helpContext.lines
                        check(review.focused?.ids == [keys[0].id] && hints.contains { $0.hasPrefix("B ") } &&
                              !hints.contains { $0.hasPrefix("L ") || $0.hasPrefix("␣") || $0.hasPrefix("1 ") || $0.hasPrefix("2 ") },
                               "single-photo quality help offers Keep and describes the active photo")
                        check(hints.contains("⌫   " + cleanupText("stage")), "quality preview offers to queue an eligible photo")
                        cancelConfirmation("quality preview last copy", destructive: false) { key(51, "\u{7f}") }
                        check(!decisions.isStaged(keys[0]), "cancelling the quality shortcut leaves the remaining copy untouched")
                        key(11, "b")
                        check(decisions.isProtected(keys[0]) && !decisions.isStaged(keys[0]) &&
                              CleanupReviewState.rows(.kept, run: run, decisions: decisions).flatMap(\.ids) == [keys[0].id],
                               "B keeps a single quality photo and lists it in Kept")
                        if review.focused != nil { review.leave() }
                    }
                    review.selected = []
                }
            }
            review.debugSelect(.duplicate)
        }
        review.invalidate()
        check(!review.canDelete, "stale review cannot delete")
        let removed = fixtures.appendingPathComponent("image-2.png")
        let added = fixtures.appendingPathComponent("new.png")
        do {
            try FileManager.default.removeItem(at: removed)
            try data.write(to: added)
        } catch { return 1 }
        review.full = true
        review.restart()
        let retryDeadline = Date().addingTimeInterval(15)
        while !review.isScanFinished && Date() < retryDeadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        if case let .folder(fresh) = review.run?.source {
            check(!fresh.knownPhotoFiles.contains(removed) && fresh.knownPhotoFiles.contains(added),
                  "verify all refreshes directory membership without changing the viewer snapshot")
        } else { check(false, "retry obtains a folder snapshot") }
        do {
            try FileManager.default.removeItem(at: added)
            try data.write(to: removed)
        } catch { return 1 }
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
            let expected = pass == 0 ? 3 : pass == 1 ? 0 : 1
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
        let pairs = fixtures.appendingPathComponent("pairs")
        do {
            try FileManager.default.createDirectory(at: pairs, withIntermediateDirectories: true)
            for i in 0..<10 {
                // Give each pair a distinct scene and a capture time outside
                // the burst window, so a last-copy warning is never expected.
                guard let pixels = bitmap.bitmapData else { return 1 }
                var seed = UInt64(i + 1)
                for y in stride(from: 0, to: 256, by: 32) {
                    for x in stride(from: 0, to: 256, by: 32) {
                        seed = seed &* 6364136223846793005 &+ 1
                        for row in y..<(y + 32) {
                            memset(pixels + row * bitmap.bytesPerRow + x * 3, Int32(seed >> 56), 32 * 3)
                        }
                    }
                }
                let bytes = NSMutableData()
                let scene = CGRect(x: 0, y: 0, width: i % 3 == 2 ? 128 : 256, height: i % 3 == 1 ? 128 : 256)
                guard let image = bitmap.cgImage?.cropping(to: scene),
                      let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return 1 }
                let exif = [kCGImagePropertyExifDateTimeOriginal: "2026:01:01 12:0\(i):00"]
                CGImageDestinationAddImage(output, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
                guard CGImageDestinationFinalize(output) else { return 1 }
                for copy in 0...1 { try (bytes as Data).write(to: pairs.appendingPathComponent("pair-\(i)-\(copy).jpg")) }
            }
        } catch { return 1 }
        let sample = FolderModel()
        guard sample.open(url: pairs) else { return 1 }
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        // Open the first published pair, then let the real producer deliver another batch and finish.
        let provider = SearchFakeLibrary()
        provider.cleanupNamespace = "layout"
        provider.identity = { item in
            ["0", "1", "2001"].contains(item.id) ? LibraryResourceIdentity([
                LibraryResourceFingerprint(type: 1, format: "png", digest: digest)]) : nil
        }
        provider.analysisResult = .cloud
        func layoutAssets(_ token: UInt8) -> FakeAssets {
            let items = FakeAssets(count: 4501, modificationDate: updated)
            items.cleanupHistory = .init(scope: "all", libraryIdentifier: "layout", token: Data([token]),
                                         changes: { _ in nil }, isCurrent: { true })
            return items
        }
        let scanning = CleanupWindowController(parent: owner, source: .photos(provider, layoutAssets(1), "Layout", nil, false)) { _ in }
        scanning.present()
        guard let oldScan = scanning.run, let firstUpdate = oldScan.update else { return 1 }
        var interruptedAt: Int?
        oldScan.update = { [weak oldScan] batch in
            firstUpdate(batch)
            guard let oldScan, batch, interruptedAt == nil else { return }
            interruptedAt = oldScan.completed
            scanning.debugFocusFirst()
            scanning.debugTogglePreview()
            check(scanning.focused?.ids.count == 2, "the first batch can be opened before the library changes")
            scanning.libraryChanged()
            scanning.libraryChanged()
        }
        let changeLimit = Date().addingTimeInterval(30)
        while provider.loads.isEmpty && Date() < changeLimit { try? await Task.sleep(for: .milliseconds(10)) }
        check(interruptedAt == 2000 && oldScan.stopped && scanning.stale && provider.loads.count == 1,
              "merge changes during review of a published batch")
        provider.loads.last?.finish([], layoutAssets(2))
        guard let producer = scanning.run, let update = producer.update else { return 1 }
        check(producer !== oldScan, "the refreshed scope gets a new producer")
        var published = [Int]()
        var revokedOldGroup = false
        var scanProbe: CleanupComparisonLayoutSelfTest?
        producer.update = { [weak producer] batch in
            update(batch)
            if producer?.enumerating == true && producer?.completed == 0 {
                revokedOldGroup = scanning.focused == nil && scanning.rows.isEmpty && !scanning.stale
            }
            guard let producer, batch else { return }
            published.append(producer.completed)
            scanProbe?.checkpoint("batch-\(producer.completed)")
            if published.count == 1 { producer.paused = true }
        }
        let scanDeadline = Date().addingTimeInterval(45)
        while !producer.paused && Date() < scanDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        check(revokedOldGroup && scanning.rows.count == 1, "rebuilding clears the old group before publishing the first new batch")
        provider.analysisResult = image
        scanning.debugFocusFirst()
        scanning.debugTogglePreview()
        scanning.debugTogglePreview()
        guard let live = CleanupComparisonLayoutSelfTest(scanning, directory: screenshots, check: check) else { return 1 }
        await live.measure("scan") {
            scanProbe = live
            live.checkpoint("batch-2000", capture: true)
            provider.analysisResult = .cloud
            producer.paused = false
            while !producer.finished && Date() < scanDeadline { try? await Task.sleep(for: .milliseconds(10)) }
            live.checkpoint("scan-finished", capture: true)
            scanProbe = nil
            check(published == [2000, 4000, 4501] && scanning.focused?.ids.count == 2 && scanning.rows.count == 1 &&
                  producer.session.duplicates.values.first?.count == 3, "recovery republishes every batch and keeps the active pair stable")
            let unavailable = scanning.window?.contentView.flatMap { root in
                descendants(root).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.keep.0" }
            }
            check(unavailable?.isEnabled == false && unavailable?.isHiddenOrHasHiddenAncestor == false &&
                  unavailable?.accessibilityHelp()?.contains(cleanupText("unverified")) == true,
                  "an unverified original keeps the opposite keep button disabled")
            scanning.invalidate()
            live.checkpoint("stale", capture: true)
            check(unavailable?.accessibilityHelp() == cleanupText("changed"), "a stale comparison explains why it needs a rescan")
            check(scanning.notice.stringValue == cleanupText("changed") && !scanning.notice.isHiddenOrHasHiddenAncestor,
                  "a stale scan keeps its safety notice")
        }
        scanning.finish(nil)
        let flow = CleanupWindowController(parent: owner, source: .folder(sample)) { _ in }
        flow.present()
        let until = Date().addingTimeInterval(40)
        while !flow.isScanFinished && Date() < until { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard let panel = flow.window, flow.rows.count == 10 else {
            check(false, "ten distinct pairs: \(flow.debugSummary)"); return 1
        }
        check(flow.run?.matches.isEmpty == true, "ten independent pairs with no cross-group last-copy constraints")
        func press(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                panel.sendEvent(event)
            }
        }
        flow.debugFocusFirst()
        guard let flowRoot = panel.contentView,
              let comparison = descendants(flowRoot).compactMap({ $0 as? CleanupComparisonView }).first else { return 1 }
        let a = IndexPath(item: 0, section: 0)
        let secondB = IndexPath(item: 1, section: 1)
        func selectGrid(_ paths: Set<IndexPath>, last: IndexPath) {
            flow.grid.selectionIndexPaths = paths
            flow.grid.delegate?.collectionView?(flow.grid, didSelectItemsAt: [last])
        }
        selectGrid([a], last: a)
        let firstID = flow.rows[0].ids[0]
        press(49, " ")
        check(comparison.activeID == firstID, "Space previews the selected A instead of the opposite photo")
        let panes = descendants(comparison).compactMap { $0 as? ComparePane }
        check(panes.count == 2 && panel.firstResponder === panes[0].imageView && !panes[0].isHiddenOrHasHiddenAncestor,
              "Space focuses the visible A image")
        press(37, "l")
        check(flow.decisions?.history.isEmpty == true && comparison.activeID == firstID,
               "the old lock shortcut leaves single-photo preview and decisions intact")
        press(53, "\u{1b}")
        check(panel.firstResponder === flow.grid && flow.current == flow.rows.first?.id, "Escape focuses the originating grid group")
        selectGrid([a, secondB], last: secondB)
        let checked = flow.selected
        check(checked.count == 2 && Set(flow.actionKeys).isDisjoint(with: ["retain", "later"]),
              "a cross-group selection cannot apply a decision to just the last group")
        press(36, "\r")
        check(comparison.activeID == flow.rows[1].ids[1] && flow.selected == [flow.rows[1].ids[1]],
              "the comparison only acts on its own group")
        guard panes.count == 2 else { return 1 }
        check(panel.firstResponder === panes[1].imageView, "Return focuses the visible B image")
        let zoomDeadline = Date().addingTimeInterval(4)
        while panes[1].imageView.currentImage == nil && Date() < zoomDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        press(24, "=")
        check(!panes[1].imageView.viewState.fit, "the focused image receives zoom directly")
        let passive = FocusButton()
        flowRoot.addSubview(passive)
        panel.makeFirstResponder(passive)
        flow.refresh(published: true)
        check(panel.firstResponder === passive, "passive scan updates preserve control focus")
        panel.makeFirstResponder(panes[1].imageView)
        passive.removeFromSuperview()
        press(123, "\u{f702}")
        check(panel.firstResponder === panes[0].imageView, "previous group focuses its checked reference")
        press(53, "\u{1b}")
        check(flow.selected == checked && flow.grid.selectionIndexPaths == [a, secondB],
              "browsing across groups and returning preserves both grid checks")
        flow.debugSelect(.duplicate)
        flow.debugFocusFirst()
        press(36, "\r")
        let groups = flow.rows
        check(flow.helpContext.lines.contains("→   " + cleanupText("next")) && !flow.helpContext.lines.contains { $0.hasPrefix("←") },
              "first group advertises only forward navigation")
        press(36, "\r")
        check(flow.focused?.id == groups.first?.id, "Return does not skip a group")
        // Fail on unexpected confirmation instead of blocking the test runner.
        let modalCheck = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if NSApp.modalWindow != nil {
                    check(false, "unexpected confirmation during keyboard review")
                    NSApp.abortModal()
                }
            }
        }
        RunLoop.main.add(modalCheck, forMode: .modalPanel)
        defer { modalCheck.invalidate() }
        guard let root = panel.contentView, let first = groups.first,
              let probe = CleanupComparisonLayoutSelfTest(flow, directory: screenshots, check: check) else { return 1 }
        guard let flowDecisions = flow.decisions, let firstKey = flow.run?.photos[first.ids[0]]?.key else { return 1 }
        let beforeLater = flowDecisions.history
        let beforeLaterUndo = flowDecisions.lastUndoTime
        check(flow.helpContext.lines.contains { $0.hasPrefix("S ") }, "comparison help advertises Later")
        press(1, "s")
        check(flow.focused?.id == groups[1].id && flow.rows.map(\.id) == groups.map(\.id) &&
              flowDecisions.history == beforeLater && flowDecisions.lastUndoTime == beforeLaterUndo,
               "S opens the next comparison and leaves the skipped group and decisions intact")
        press(53, "\u{1b}")
        check(flow.rows.contains { $0.id == first.id } && flow.grid.numberOfSections == groups.count,
               "the skipped comparison stays in its original grid")
        flow.current = first.id
        press(36, "\r")
        do { try flowDecisions.retain([firstKey]) } catch { return 1 }
        await probe.measure("feedback-timer") {
            flow.feedback("sample.jpg", undoable: true)
            probe.checkpoint("keep-feedback", capture: true)
            await probe.exerciseTimer(flow, realTime: true)
            press(6, "z", modifiers: .command)
            probe.checkpoint("undo-keep", capture: true)
            probe.bar.dismiss()
        }
        panel.setContentSize(NSSize(width: 1040, height: 720))
        let displayed = comparison.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }.map(\.imageView)
        func ready(_ row: CleanupRow) -> Bool {
            guard displayed.count == 2, flow.focused?.id == row.id else { return false }
            return zip(displayed, row.ids).allSatisfy { view, id in
                guard let image = view.currentImage, let size = flow.run?.photos[id]?.pixels else { return false }
                return image.width == Int(size.width) && image.height == Int(size.height)
            }
        }
        for (key, indices) in [(UInt16(124), [1, 2, 3]), (UInt16(123), [2, 1, 0])] {
            let start = ProcessInfo.processInfo.systemUptime
            for index in indices {
                press(key, "")
                check(ready(groups[index]), "immediate folder preview on sequential and reverse navigation to \(index)")
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            NSLog("CLEANUP prepared %@, 3 groups in %.2f ms", key == 124 ? "forward" : "backward", elapsed * 1000)
        }
        press(18, "1")
        check(ready(groups[1]) && flow.decisions?.staged.count == 1, "1 advances with a ready preview before feedback")
        guard let next = CleanupComparisonLayoutSelfTest(flow, directory: screenshots, check: check) else { return 1 }
        await next.measure("advance-timer") {
            next.checkpoint("advanced", capture: true)
            check(!next.bar.isHidden, "advancing shows Undo for the queued photo")
            try? await Task.sleep(for: .seconds(7))
            check(next.bar.isHidden && flow.focused?.ids == groups[1].ids, "Undo expires on the same next pair")
            next.checkpoint("auto-dismissed", capture: true)
            flow.feedback("Queued sample.jpg", undoable: true)
            next.checkpoint("shown")
            await next.exerciseTimer(flow, realTime: false)
        }
        flow.feedback("Queued sample.jpg", undoable: true)
        next.undo.performClick(nil)
        await probe.measure("restored") {
            check(flow.focused?.id == first.id && flow.decisions?.staged.isEmpty == true, "Undo reopens original pair")
            probe.checkpoint("undo-advance", capture: true)
            probe.bar.dismiss()
        }
        await probe.exerciseViewport(flow) { press(49, " ") }
        for (index, shape) in ["square", "landscape", "portrait"].enumerated() {
            guard let row = groups.first(where: { flow.run?.photos[$0.ids[0]]?.name.hasPrefix("pair-\(index)-") == true }) else { return 1 }
            flow.leave()
            flow.current = row.id
            press(36, "\r")
            guard let sample = CleanupComparisonLayoutSelfTest(flow, directory: screenshots, check: check) else { return 1 }
            for (appearance, size) in layouts {
                panel.appearance = NSAppearance(named: appearance)
                panel.setContentSize(size)
                let label = "\(shape)-\(Int(size.width))-\(appearance == .aqua ? "light" : "dark")"
                await sample.measure(label) {
                    check(root.bounds.size == size && flow.focused?.id == row.id, "\(label) requested content size and group")
                    sample.checkpoint(label + "-empty", capture: true)
                    flow.feedback("sample.jpg")
                    sample.checkpoint("short")
                    flow.feedback(String(repeating: "sample.jpg ", count: 10))
                    sample.checkpoint(label + "-long", capture: true)
                    sample.bar.dismiss()
                    flow.run?.update?(true)
                    sample.checkpoint("published")
                    check(!flow.notice.isHiddenOrHasHiddenAncestor && !flow.notice.stringValue.isEmpty, "scan notice remains visible")
                    flow.notice.stringValue = ""
                    flow.controls()
                    sample.checkpoint("finished")
                }
            }
        }
        flow.leave()
        root.layoutSubtreeIfNeeded()
        guard let grid = descendants(root).first(where: { $0 is CleanupGridView }) else { return 1 }
        let emptyHeight = grid.bounds.height
        flow.feedback("sample.jpg")
        root.layoutSubtreeIfNeeded()
        check(grid.bounds.height < emptyHeight, "grid makes room only for visible feedback")
        probe.bar.dismiss()
        root.layoutSubtreeIfNeeded()
        check(grid.bounds.height == emptyHeight, "grid reclaims the row on dismissal")
        flow.debugFocusFirst()
        press(36, "\r")
        root.layoutSubtreeIfNeeded()
        let keepButtons = descendants(root).compactMap { $0 as? NSButton }.filter {
            $0.identifier?.rawValue.hasPrefix("cleanup.keep.") == true && !$0.isHiddenOrHasHiddenAncestor
        }
        let centers = keepButtons.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: root.superview) }
        check(centers.count == 2, "both keep targets available")
        for (index, row) in groups.enumerated() {
            root.layoutSubtreeIfNeeded()
            for (button, center) in zip(keepButtons, centers) {
                check(root.hitTest(center) === button && button.isEnabled, "original keep center hits the same side at pair \(index)")
            }
            check(flow.focused?.id == row.id, "continues in source order at pair \(index)")
            let side = index % 2
            press(side == 0 ? 18 : 19, side == 0 ? "1" : "2")
            check(flow.decisions?.staged.contains { $0.id == row.ids[1 - side] } == true, "only the opposite side is queued")
        }
        check(flow.focused == nil && flow.rows.isEmpty && flow.decisions?.staged.count == 10, "return to grid after the last pair")
        press(6, "z", modifiers: .command)
        check(flow.decisions?.staged.count == 9 && flow.rows.first?.id == groups.last?.id, "undo restores the last pair")
        check(flow.focused?.id == groups.last?.id, "undo after the final pair returns directly to that comparison")
        press(6, "z", modifiers: .command)
        check(flow.focused?.id == groups[8].id && flow.decisions?.staged.count == 8,
              "a second undo follows the preceding decision back to its pair")
        press(18, "1")
        if let decisions = flow.decisions, let group = flow.focused, let content = panel.contentView {
            flow.performReviewAction("retain", targets: Set(group.ids))
            let feedback = descendants(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.undo" }
            check(feedback?.isHiddenOrHasHiddenAncestor == false, "feedback offers to undo the latest decision")
            let records = decisions.history.filter { $0.kind == .keepBoth && Set($0.keys.map(\.id)) == Set(group.ids) }
            guard records.count == 1 else { return 1 }
            do { try decisions.makeSession().remove(records) } catch { return 1 }
            feedback?.performClick(nil)
            check(decisions.staged.count == 9 && decisions.canUndo, "stale feedback cannot undo an unrelated earlier draft")
            let staged = decisions.staged, last = decisions.lastUndoTime
            flow.invalidate()
            check(!flow.canUndo && !flow.helpContext.lines.contains { $0.hasPrefix("⌘Z ") }, "a stale folder disables review undo")
            press(6, "z", modifiers: .command)
            flow.undoReview()
            check(decisions.staged == staged && decisions.lastUndoTime == last, "neither Command-Z nor delayed feedback can change stale decisions")
        }
        flow.finish(nil)
        modalCheck.invalidate() // The remaining tests exercise intentional confirmations.
        let skipping = CleanupWindowController(parent: owner, source: .folder(sample)) { _ in }
        skipping.present()
        let skipDeadline = Date().addingTimeInterval(40)
        while !skipping.isScanFinished && Date() < skipDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        guard let skipRun = skipping.run, let skipStore = skipping.decisions, skipping.rows.count == 10 else {
            check(false, "independent ten-pair scan: \(skipping.debugSummary)"); return 1
        }
        let originalRows = skipping.rows
        skipping.debugFocusFirst()
        skipping.debugTogglePreview(); skipping.debugTogglePreview()
        if let root = skipping.window?.contentView {
            for (i, target) in originalRows.enumerated() {
                let side = i % 2
                let button = descendants(root).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.keep.\(side)" }
                check(skipping.focused?.id == target.id && button?.isEnabled == true, "mouse review reaches pair \(i + 1)")
                button?.performClick(nil)
                check(skipStore.staged.count == i + 1 && skipStore.staged.contains { $0.id == target.ids[1 - side] }, "click queues just the opposite photo")
            }
            for _ in originalRows { skipping.undoReview() }
            check(skipStore.staged.isEmpty && skipping.focused?.id == originalRows.first?.id, "ten mouse choices undo in order")
            skipping.leave()
        }
        let lockedGroups: Set<Int> = [1, 3, 5, 7]
        let lockedKeys = lockedGroups.sorted().flatMap { originalRows[$0].ids }.compactMap { skipRun.photos[$0]?.key }
        do { try skipStore.setLocked(true, for: Set(lockedKeys)) } catch { check(false, "seed four legacy locked pairs: \(error)"); return 1 }
        skipping.refresh()
        skipping.debugFocusFirst()
        skipping.debugTogglePreview(); skipping.debugTogglePreview()
        for index in originalRows.indices {
            check(skipping.focused?.id == originalRows[index].id, "review reaches group \(index + 1) in grid order")
            if lockedGroups.contains(index) {
                let before = skipStore.history
                guard let content = skipping.window?.contentView,
                      let later = descendants(content).compactMap({ $0 as? NSButton }).first(where: {
                          $0.identifier?.rawValue == "cleanup.later" && !$0.isHiddenOrHasHiddenAncestor && $0.isEnabled
                      }) else { return 1 }
                later.performClick(nil)
                check(skipStore.history == before, "Later leaves the existing protection intact")
            } else {
                skipping.performReviewAction("keep", targets: [originalRows[index].ids[0]])
            }
        }
        check(skipping.focused == nil && skipping.rows.map(\.id) == lockedGroups.sorted().map { originalRows[$0].id } &&
              skipStore.staged.count == 6, "the four skipped pairs remain accessible after reviewing the other six")
        check(skipping.debugReviewSummary.contains(L10n.f("cleanup.ui.remaining", "还需对比 %d 组", 4)),
              "the grid counts the skipped comparisons as remaining")
        let queuedBytes = skipStore.staged.compactMap { skipRun.photos[$0.id]?.file?.bytes }.reduce(0, +)
        check(CleanupReviewState.pendingBytes(for: skipStore.staged, run: skipRun, decisions: skipStore) == queuedBytes && queuedBytes > 0,
              "only verified, distinct files contribute to the estimated pending size")
        skipping.undoReview()
        check(skipping.focused?.id == originalRows[9].id && skipStore.staged.count == 5, "undo targets the actual last decision")
        check(skipping.debugReviewSummary.contains(L10n.f("cleanup.ui.remaining", "还需对比 %d 组", 5)), "undo restores remaining group count")
        if let key = skipRun.photos[originalRows[9].ids[0]]?.key, let peer = skipRun.photos[originalRows[1].ids[0]]?.key {
            do { try skipStore.retain([key, peer]) } catch { return 1 }
            skipping.refresh()
            let kept = CleanupReviewState.rows(.kept, run: skipRun, decisions: skipStore).flatMap(\.ids)
            check(kept.count == lockedKeys.count + 1 && Set(kept) == Set(lockedKeys.map(\.id) + [key.id]),
                   "Kept deduplicates a photo with both a legacy lock and a keep decision")
            let obsolete = CleanupKey(id: originalRows[9].ids[1], version: "obsolete")
            do { try skipStore.setStaged(true, for: [obsolete]) } catch { return 1 }
            skipping.section = .pending
            skipping.leave()
            skipping.updateProgress(skipRun)
            let queueStatus = skipping.actionTitle("staleDrafts", ids: [])
            check(skipping.debugProgressText.contains(queueStatus), "pending status describes obsolete drafts")
            skipping.section = .kept
            skipping.leave()
            skipping.updateProgress(skipRun)
            check(!skipping.debugProgressText.contains(queueStatus), "opening Kept updates the pending status")
        }
        skipping.finish(nil)
        // A locked sidecar can belong to a photo outside the currently visible scope.
        let bundles = fixtures.appendingPathComponent("bundles")
        do {
            try FileManager.default.createDirectory(at: bundles, withIntermediateDirectories: true)
            for index in 0..<5 {
                try data.write(to: bundles.appendingPathComponent("copy-\(index).png"))
                try Data("fixture metadata".utf8).write(to: bundles.appendingPathComponent("copy-\(index).xmp"))
            }
        } catch { return 1 }
        let copies = FolderModel()
        guard copies.open(url: bundles) else { return 1 }
        let multi = CleanupWindowController(parent: owner, source: .folder(copies)) { _ in }
        multi.present()
        let scanLimit = Date().addingTimeInterval(20)
        while !multi.isScanFinished && Date() < scanLimit { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard let group = multi.rows.first, group.ids.count == 5, let run = multi.run, let decisions = multi.decisions,
              let companion = run.photos[group.ids[1]]?.file?.companionIDs.first,
              let locked = run.photos[group.ids[2]]?.key, let multiWindow = multi.window else {
            check(false, "five matching photos with sidecars"); return 1
        }
        await checkPendingScope(multi, check: check)
        multi.debugFocusFirst()
        multi.debugTogglePreview()
        let keep = group.ids[0]
        check(multi.keepImpact(for: keep) == 4, "five photos initially offer four drafts")
        do {
            try decisions.setLocked(true, for: CleanupKey(id: companion, version: "earlier"))
            try decisions.setLocked(true, for: locked)
        } catch { return 1 }
        multi.refresh()
        check(multi.keepImpact(for: keep) == 3, "the protected sidecar stays excluded from manual staging")
        multi.debugTogglePreview()
        guard let multiRoot = multiWindow.contentView else { return 1 }
        let sidecarButton = descendants(multiRoot).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "cleanup.stage.1" }
        check(sidecarButton?.isHiddenOrHasHiddenAncestor == false && sidecarButton?.isEnabled == false,
              "a protected companion disables only the affected card's stage button")
        if let staged = run.photos[group.ids[3]]?.key {
            do { try decisions.setStaged(true, for: [staged]) } catch { return 1 }
            multi.refresh()
            let counts = CleanupWindowController.stagingCounts(for: Set(group.ids).union(["missing"]), run: run, decisions: decisions)
            check(counts.eligible == 3 && counts.excluded == ["pending": 1, "protectedCompanion": 1, "unverified": 1],
                   "manual staging counts pending, dependent and unverified photos separately")
            do { try decisions.undo() } catch { return 1 }
            multi.refresh()
        }

        let mixed: Set<String> = [group.ids[1], group.ids[3]]
        let stageOne = cleanupText("stage") + " (1)"
        check(multi.reviewMenu(ids: mixed)?.items.contains { $0.title == stageOne } == true &&
              !multi.availableActions(for: [group.ids[1]]).contains("stage"),
              "the stage count excludes the photo with a protected sidecar before clicking")
        multi.performReviewAction("stage", targets: mixed)
        check(decisions.staged.map(\.id) == [group.ids[3]], "only the unprotected photo is staged")
        multi.undoReview()
        let lockedSide = multi.comparisonSide(locked.id) ?? 0
        let keepSide = lockedSide == 0 ? 1 : 0
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: multiWindow.windowNumber, context: nil,
            characters: keepSide == 0 ? "1" : "2", charactersIgnoringModifiers: keepSide == 0 ? "1" : "2",
            isARepeat: false, keyCode: keepSide == 0 ? 18 : 19) {
            confirmKeepOverride(accept: true) { multiWindow.sendEvent(event) }
        }
        check(decisions.staged.count == group.ids.count - 1 && decisions.staged.contains(locked) &&
              !decisions.staged.contains { $0.id == companion },
              "the shortcut queues the confirmed photos and preserves the companion")
        multi.undoReview()
        guard let replaced = run.photos[keep]?.file?.urls.first else { return 1 }
        let priorHistory = decisions.history
        let replacement = Data("same name, new version".utf8)
        let replaceTimer = Timer(timeInterval: 0.1, repeats: false) { _ in
            MainActor.assumeIsolated {
                try? replacement.write(to: replaced, options: .atomic)
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
            }
        }
        RunLoop.main.add(replaceTimer, forMode: .modalPanel)
        multi.performReviewAction("deleteAll")
        replaceTimer.invalidate()
        check(!multi.checking && decisions.staged.isEmpty && decisions.history == priorHistory &&
              (try? Data(contentsOf: replaced)) == replacement && run.order.allSatisfy { id in
                  guard let url = run.photos[id]?.file?.urls.last else { return false }
                  return (try? Data(contentsOf: url)) == Data("fixture metadata".utf8)
              }, "a same-name replacement rejects the whole group and preserves companions")
        multi.finish(nil)
        owner.close()
        NSLog("CLEANUP summary failures=%d", failures)
        return failures == 0 ? 0 : 1
    }
}
#endif
