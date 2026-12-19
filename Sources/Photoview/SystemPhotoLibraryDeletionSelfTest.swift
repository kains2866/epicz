#if DEBUG
import AppKit
@preconcurrency import Photos

@MainActor
enum SystemPhotoLibraryDeletionSelfTest {
    private typealias Check = (Bool, String) -> Void

    private final class Deleter: LibraryDeletionProviding {
        var requests: [(items: [LibraryImageItem], finish: (Result<Void, LibraryDeletionError>) -> Void)] = []

        func delete(_ items: [LibraryImageItem], completion: @escaping (Result<Void, LibraryDeletionError>) -> Void) {
            requests.append((items, completion))
        }
    }

    static func run() -> Int32 {
        var checks: Int32 = 0
        var failures: Int32 = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition {
                failures += 1
                NSLog("LIBRARYDELETIONTEST FAIL %@", message)
            }
        }
        testCommands(check)
        testWindowOwnership(check)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] { testAppKitSheets(appearance, check) }
        testTransactions(check)
        NSLog("LIBRARYDELETIONTEST summary %d checks, %d failures", checks, failures)
        return failures
    }

    private static func testCommands(_ check: @escaping Check) {
        let source = FakeLibrary()
        let deleter = Deleter()
        source.deletionProvider = deleter
        let viewer = SystemPhotoLibraryViewController(source: source)
        let window = NSWindow(contentViewController: viewer)
        let folder = NSWindow(contentViewController: ViewerViewController())
        defer { viewer.stop(); window.orderOut(nil); folder.orderOut(nil) }
        var sheets: [(alert: NSAlert, finish: (NSApplication.ModalResponse) -> Void)] = []
        viewer.presentDeletionAlert = { alert, owner, finish in
            check(owner === window, "confirmation and failure sheets are attached to the originating Photos window")
            sheets.append((alert, finish))
        }
        let action = #selector(viewer.deleteFromPhotosLibrary(_:))
        let command = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.action == action }
        check(command?.title == SystemPhotoLibraryViewController.libraryDeletionMenuTitle && command?.keyEquivalent.isEmpty == true,
              "the Photo menu exposes a dedicated Photos library deletion action without a key binding")
        guard let command, let delegate = command.target as? AppDelegate else { return }
        let initial = FakeAssets(count: 4, modificationDate: Date(timeIntervalSinceReferenceDate: 1))
        do {
            var switchedWindow: ((NSApplication.ModalResponse) -> Void)?
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                source.loads.last?.finish([], initial)
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                characters: "T", charactersIgnoringModifiers: "T", isARepeat: false, keyCode: 17) {
                    check(NSApp.mainMenu?.performKeyEquivalent(with: event) == true && viewer.gallery.active,
                          "gallery key equivalent opens in the active Photos window")
                    check(!delegate.validateMenuItem(command), "gallery disables deletion on the original selection")
                    delegate.deleteFromPhotosLibrary(command)
                    check(sheets.isEmpty && deleter.requests.isEmpty, "retained deletion action is inert during gallery browsing")
                    viewer.gallery.panel?.cancelOperation(nil)
                } else { check(false, "create gallery key event") }
                SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
                let controls = viewer.view.subviews.flatMap(\.subviews)
                let strip = viewer.strip.collectionView
                let canvas = viewer.canvas
                check(delegate.validateMenuItem(command), "the Photo menu enables deletion in the active Photos viewer")
                guard let bar = controls.first(where: { $0.identifier?.rawValue == "photoLibrary.browse" }) as? ViewerActionBar,
                      let edit = bar.browseButtons.first(where: { $0.identifier?.rawValue == "photoLibrary.browse.edit" }),
                      let trash = bar.browseButtons.first(where: { $0.identifier?.rawValue == "photoLibrary.browse.delete" }),
                      trash.isEnabled && !bar.isHidden else {
                    check(false, "the active still has an accessible deletion control"); return
                }
                _ = trash.sendAction(trash.action, to: trash.target)
                let alert = sheets.last?.alert
                let recovery = L10n.t("photoLibrary.delete.recovery", "To recover deleted photos, open Photos and choose Recently Deleted.")
                check(alert?.informativeText.contains(L10n.t("photoLibrary.delete.one", "Current photo (1)")) == true,
                      "the single-photo sheet names the scope and shows a count of one")
                check(alert?.informativeText.contains(recovery) == true && alert?.informativeText.contains("iCloud") == true,
                      "the sheet describes sync and recovery before committing")
                check(alert?.buttons.first?.hasDestructiveAction == true && alert?.buttons.first?.keyEquivalent == ""
                      && alert?.buttons.last?.keyEquivalent == "\u{1b}", "the destructive action requires an explicit choice")
                check(deleter.requests.isEmpty && !delegate.validateMenuItem(command), "confirmation opens before any request and blocks a duplicate")
                let cancelled = sheets.last?.finish
                cancelled?(.alertSecondButtonReturn)
                check(deleter.requests.isEmpty && viewer.displayedAsset?.id == "0" && delegate.validateMenuItem(command),
                      "cancelling the app sheet preserves the current photo and permits another attempt")

                strip.onClick?(2, .command)
                let canvasDeletion = canvas.menu?.items.first { $0.action == action }
                let filmstrip = strip.onContextMenu?(0)?.items.first { $0.action == action }
                check(filmstrip?.title == command.title && filmstrip?.target === viewer && filmstrip?.keyEquivalent.isEmpty == true,
                      "the filmstrip exposes the dedicated command for its own viewer")
                source.readOnly[.delete] = ["0"]
                check(!delegate.validateMenuItem(command) && !viewer.canDeleteFromPhotosLibrary(filmstrip),
                      "one read-only member disables bulk deletion in both menus")
                check(viewer.canDeleteFromPhotosLibrary(canvasDeletion), "the canvas only targets the writable displayed asset")
                source.readOnly[.delete] = []
                if let canvasDeletion {
                    check(NSApp.sendAction(action, to: canvasDeletion.target, from: canvasDeletion),
                          "the retained canvas command dispatches through AppKit after a filmstrip right-click")
                } else { check(false, "the canvas exposes its own deletion action") }
                let firstConfirmation = sheets.last?.finish
                firstConfirmation?(.alertFirstButtonReturn)
                check(deleter.requests.last?.items == [initial.item(at: 2)], "the canvas confirms only the current asset even with a group selected")
                check(!delegate.validateMenuItem(command), "an outstanding Photos transaction disables repeat requests")
                check(!edit.isEnabled, "an outstanding Photos transaction disables editing")
                let sheetsBeforeNativeCancel = sheets.count
                deleter.requests.last?.finish(.failure(.cancelled))
                check(sheets.count == sheetsBeforeNativeCancel && viewer.orderedSelectionIDs == ["0", "2"],
                      "native cancellation preserves the selection without an error sheet")
                check(edit.isEnabled, "native cancellation restores editing")

                viewer.deleteFromPhotosLibrary(filmstrip)
                check(sheets.last?.alert.informativeText.contains(L10n.f("photoLibrary.delete.many", "Selected photos (%lld)", Int64(2))) == true,
                      "the group sheet shows the count of the entire filmstrip selection")
                firstConfirmation?(.alertFirstButtonReturn)
                check(deleter.requests.count == 1, "a stale sheet callback cannot authorize a later request")
                sheets.last?.finish(.alertFirstButtonReturn)
                check(deleter.requests.last?.items == [initial.item(at: 0), initial.item(at: 2)],
                      "filmstrip confirmation submits the exact ordered IDs and versions in the group")
                deleter.requests.last?.finish(.failure(.unsupported))
                check(sheets.last?.alert.informativeText.contains(recovery) == true && viewer.orderedSelectionIDs == ["0", "2"],
                      "a transaction failure explains recovery and preserves the selection")

                delegate.deleteFromPhotosLibrary(command)
                let stale = sheets.last?.finish
                strip.onClick?(1, [])
                stale?(.alertFirstButtonReturn)
                check(deleter.requests.count == 2 && sheets.last?.alert.informativeText.contains(LibraryDeletionError.changed.errorDescription ?? "") == true,
                      "a selection change during confirmation aborts rather than retargeting")
                viewer.deleteFromPhotosLibrary(filmstrip)
                check(deleter.requests.count == 2, "an obsolete filmstrip item cannot delete the newer selection")

                delegate.deleteFromPhotosLibrary(command)
                source.permission = .denied
                sheets.last?.finish(.alertFirstButtonReturn)
                check(deleter.requests.count == 2 && sheets.last?.alert.informativeText.contains(LibraryDeletionError.permission.errorDescription ?? "") == true,
                      "revoked access blocks dispatch and gives a recovery message")
                source.permission = .allowed

                delegate.deleteFromPhotosLibrary(command)
                sheets.last?.finish(.alertFirstButtonReturn)
                check(deleter.requests.count == 3 && deleter.requests.last?.items == [initial.item(at: 1)],
                      "confirmed single deletion submits only the currently displayed version")
                let loadCount = source.loads.count
                deleter.requests.last?.finish(.success(()))
                check(source.loads.count == loadCount + 1 && viewer.displayedAsset == nil && viewer.orderedSelectionIDs.isEmpty,
                      "success invalidates the old selection and reloads its original scope")
                source.loads.last?.finish([], Snapshot(items: [initial.item(at: 0), initial.item(at: 2), initial.item(at: 3)]))
                check(viewer.displayedAsset?.id == "2" && viewer.orderedSelectionIDs == ["2"],
                      "the refreshed viewer selects the surviving photo at the nearest position")
                delegate.deleteFromPhotosLibrary(command)
                switchedWindow = sheets.last?.finish
            }
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(folder) {
                check(!delegate.validateMenuItem(command), "the Photo menu cannot target a background Photos window from a folder")
                delegate.deleteFromPhotosLibrary(command)
                switchedWindow?(.alertFirstButtonReturn)
            }
            check(deleter.requests.count == 3, "switching to a folder before confirmation cannot dispatch deletion")
            check(source.authorizations == 0, "deletion never initiates authorization")
        } catch { check(false, "cannot activate the synthetic deletion fixture: \(error)") }
    }

    private static func testWindowOwnership(_ check: Check) {
        let source = FakeLibrary(), otherSource = FakeLibrary()
        source.deletionProvider = Deleter()
        otherSource.deletionProvider = Deleter()
        let viewer = SystemPhotoLibraryViewController(source: source)
        let other = SystemPhotoLibraryViewController(source: otherSource)
        let window = NSWindow(contentViewController: viewer)
        let otherWindow = NSWindow(contentViewController: other)
        defer { viewer.stop(); other.stop(); window.orderOut(nil); otherWindow.orderOut(nil) }
        let snapshot = FakeAssets(count: 1)
        let action = #selector(viewer.deleteFromPhotosLibrary(_:))
        var command: NSMenuItem?
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                source.loads.last?.finish([], snapshot)
                command = viewer.canvas.menu?.items.first { $0.action == action }
                check(command.map(viewer.canDeleteFromPhotosLibrary) == true, "the originating gallery validates its canvas deletion")
            }
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(otherWindow) {
                otherSource.loads.last?.finish([], snapshot)
                check(!other.canDeleteFromPhotosLibrary(command), "a different key gallery cannot accept a retained canvas deletion for the same asset")
                check(!viewer.canDeleteFromPhotosLibrary(command), "the originating background gallery cannot accept its retained deletion")
            }
        } catch { check(false, "cannot activate the two deletion windows: \(error)") }
    }

    private struct Snapshot: LibraryAssets {
        let items: [LibraryImageItem]
        var count: Int { items.count }
        func item(at index: Int) -> LibraryImageItem { items[index] }
        func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
    }

    private static func waitFor(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return condition()
    }

    private static func testAppKitSheets(_ appearance: NSAppearance.Name, _ check: Check) {
        let source = FakeLibrary()
        let deleter = Deleter()
        source.deletionProvider = deleter
        let viewer = SystemPhotoLibraryViewController(source: source)
        let window = NSWindow(contentViewController: viewer)
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(NSSize(width: 640, height: 420))
        defer { viewer.stop(); window.orderOut(nil) }
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                source.loads.last?.finish([], FakeAssets(count: 1))
                viewer.deleteFromPhotosLibrary(nil)
                guard let cancelled = window.attachedSheet else { check(false, "AppKit attaches the confirmation sheet"); return }
                window.endSheet(cancelled, returnCode: .alertSecondButtonReturn)
                check(waitFor { viewer.canDeleteFromPhotosLibrary(nil) } && deleter.requests.isEmpty,
                      "dismissing the native app sheet with Cancel permits a retry without dispatching")

                viewer.deleteFromPhotosLibrary(nil)
                guard let confirmed = window.attachedSheet else { check(false, "AppKit can reopen the confirmation sheet"); return }
                window.endSheet(confirmed, returnCode: .alertFirstButtonReturn)
                check(waitFor { deleter.requests.count == 1 }, "AppKit's confirmation callback reaches the injected deleter")
                let unrelated = NSAlert()
                unrelated.messageText = "Synthetic competing sheet"
                unrelated.beginSheetModal(for: window)
                deleter.requests.last?.finish(.failure(.failed))
                check(window.sheets.contains(unrelated.window) && window.sheets.count == 2,
                      "a failure alert queues behind an unrelated sheet on the original window")
                window.endSheet(unrelated.window)
                check(waitFor { window.attachedSheet != nil && window.attachedSheet !== unrelated.window },
                      "the failure alert appears after the unrelated sheet")
                if let failure = window.attachedSheet { window.endSheet(failure) }
                check(waitFor { viewer.canDeleteFromPhotosLibrary(nil) }, "dismissing the failure alert permits a retry")

                viewer.deleteFromPhotosLibrary(nil)
                check(window.attachedSheet != nil, "AppKit attaches the next confirmation before teardown")
                viewer.stop()
                window.contentViewController = ViewerViewController()
                check(waitFor { window.sheets.isEmpty } && deleter.requests.count == 1,
                      "a replacement folder viewer does not inherit the old confirmation sheet or dispatch deletion")
            }
        } catch { check(false, "cannot activate the synthetic AppKit sheet fixture: \(error)") }
    }

    private struct Asset {
        let version: LibraryImageItem
        var canDelete = true
    }

    /// The production validator runs on its queue, with the synthetic change block executed synchronously there.
    private final class PhotoAccess: LibraryDeletionAccess, @unchecked Sendable {
        var status = PHAuthorizationStatus.authorized
        var assets: [Asset] = []
        var reads: [[String]] = []
        var transactions = 0
        var deletes: [[String]] = []
        var beforeFetch: ((PhotoAccess) -> Void)?
        var beforeCapabilityCheck: ((PhotoAccess) -> Void)?
        var beforeChanges: ((PhotoAccess) -> Void)?
        var transactionError: Error?
        private var insideTransaction = false

        func fetch(ids: [String]) -> [Asset] {
            reads.append(ids)
            beforeFetch?(self)
            return assets
        }
        func version(of asset: Asset) -> LibraryImageItem { asset.version }
        func canDelete(_ asset: Asset) -> Bool {
            beforeCapabilityCheck?(self)
            return asset.canDelete
        }
        func transact(_ changes: @escaping () throws -> Void) throws {
            transactions += 1
            beforeChanges?(self)
            insideTransaction = true
            defer { insideTransaction = false }
            try changes()
            if let transactionError { throw transactionError }
        }
        func delete(_ assets: [Asset]) {
            precondition(insideTransaction)
            deletes.append(assets.map(\.version.id))
        }
    }

    private static func testTransactions(_ check: Check) {
        let initial = FakeAssets(count: 3, modificationDate: Date(timeIntervalSinceReferenceDate: 1))
        let requested = [initial.item(at: 0), initial.item(at: 2)]
        let revised = FakeAssets(count: 3, modificationDate: Date(timeIntervalSinceReferenceDate: 2))
        func test(_ name: String, items: [LibraryImageItem]? = nil, failure: LibraryDeletionError? = nil,
                  transactions: Int, deletes: [[String]] = [], configure: (PhotoAccess) -> Void = { _ in }) {
            let access = PhotoAccess()
            access.assets = requested.reversed().map { Asset(version: $0) }
            configure(access)
            var result: Result<Void, LibraryDeletionError>?
            SystemPhotoLibraryDeletion(access: access).delete(items ?? requested) { result = $0 }
            check(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .timedOut, "\(name): pending deletion blocks quit")
            guard waitFor({ result != nil }), let result else { check(false, "\(name): missing completion"); return }
            check(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .success, "\(name): deletion settled")
            switch result {
            case .success: check(failure == nil, "\(name): success")
            case .failure(let error): check(error == failure, "\(name): expected \(String(describing: failure)), got \(error)")
            }
            check(access.transactions == transactions && access.deletes == deletes,
                  "\(name): exact transaction count and delete requests")
            if failure == nil {
                check(access.reads == [requested.map(\.id), requested.map(\.id)], "\(name): identical target IDs checked before and inside the transaction")
            }
        }
        test("limited scope containing both targets", transactions: 1, deletes: [["0", "2"]]) { $0.status = .limited }
        let revoked = PhotoAccess()
        revoked.assets = requested.map { Asset(version: $0) }
        var rejected = false
        SystemPhotoLibraryDeletion(access: revoked).delete(requested, whileCurrent: {
            revoked.transactions == 0
        }) { result in
            if case .failure(.changed) = result { rejected = true }
        }
        check(waitFor({ rejected }) && revoked.transactions == 1 && revoked.deletes.isEmpty,
              "a cleanup decision changed inside the transaction prevents all deletion requests")
        test("empty scope", items: [], failure: .changed, transactions: 0)
        test("duplicate IDs", items: [requested[0], requested[0]], failure: .changed, transactions: 0)
        test("denied before transaction", failure: .permission, transactions: 0) { $0.status = .denied }
        test("denied while fetching the assets", failure: .permission, transactions: 0) {
            $0.beforeFetch = { $0.status = .denied; $0.assets.removeAll() }
        }
        test("missing before transaction", failure: .changed, transactions: 0) { _ = $0.assets.popLast() }
        test("unrequested identifier", failure: .changed, transactions: 0) { $0.assets[0] = Asset(version: initial.item(at: 1)) }
        test("modified before transaction", failure: .changed, transactions: 0) { $0.assets[0] = Asset(version: revised.item(at: 2)) }
        test("capability unavailable before transaction", failure: .unsupported, transactions: 0) { $0.assets[0].canDelete = false }
        test("permission revoked before the change block", failure: .permission, transactions: 1) {
            $0.beforeChanges = { $0.status = .restricted }
        }
        test("limited scope narrowed before the change block", failure: .changed, transactions: 1) {
            $0.beforeChanges = { $0.status = .limited; _ = $0.assets.popLast() }
        }
        test("version changed before the change block", failure: .changed, transactions: 1) {
            $0.beforeChanges = { $0.assets[0] = Asset(version: revised.item(at: 2)) }
        }
        test("one capability lost before the change block", failure: .unsupported, transactions: 1) {
            $0.beforeChanges = { $0.assets[0].canDelete = false }
        }
        test("denied during the capability check in the change block", failure: .permission, transactions: 1) {
            $0.beforeChanges = { access in
                access.assets[0].canDelete = false
                access.beforeCapabilityCheck = { $0.status = .restricted }
            }
        }
        test("native cancellation after staging the request", failure: .cancelled, transactions: 1, deletes: [["0", "2"]]) {
            $0.transactionError = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.userCancelled.rawValue)
        }
        test("native permission denial before its status update", failure: .permission, transactions: 1, deletes: [["0", "2"]]) {
            $0.transactionError = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.accessUserDenied.rawValue)
        }
        test("native failure after staging the request", failure: .failed, transactions: 1, deletes: [["0", "2"]]) {
            $0.transactionError = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.operationInterrupted.rawValue)
        }
    }
}
#endif
