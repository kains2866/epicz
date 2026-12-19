#if DEBUG
import AppKit
import Photos

@MainActor
enum SystemPhotoLibraryMembershipSelfTest {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() -> Int32 {
        let checks: [(String, () throws -> Void)] = [
            ("collection capabilities", capabilities),
            ("add, precise reversal and cross-window refresh", addAndReverse),
            ("remove and restore membership without deleting assets", removeAndReverse),
            ("scope and menu isolation", menuIsolation),
            ("membership context expires when its selection loses an asset", expiredMembershipContext),
            ("cancel, no change and failed transaction", cancelAndFailure),
            ("stale confirmation and revoked permission", rejectChanges),
            ("transaction-time validation and stale reversal", rejectRaces),
            ("later edits invalidate an earlier reversal", rejectSupersededReversal),
            ("File menu routes to the active library and closes its sheet on revocation", nativeSheet),
            ("full access becoming limited closes the sheet and preserves browsing", limitedSheet),
            ("a competing sheet prevents a queued confirmation", competingSheet),
            ("a successful but unverifiable delta refreshes without offering undo", unverifiedDelta),
        ]
        var failures: Int32 = 0
        for (name, check) in checks {
            do {
                try check()
                NSLog("MEMBERSHIPTEST ok %@", name)
            } catch {
                NSLog("MEMBERSHIPTEST FAIL %@: %@", name, String(describing: error))
                failures += 1
            }
        }
        NSLog("MEMBERSHIPTEST summary %d checks, %d failures", checks.count, failures)
        return failures
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(description: message) }
    }

    private static func wait(_ description: String, until ready: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(3)
        while !ready(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try expect(ready(), description)
    }

    private static func rejectSupersededReversal() throws {
        let fixture = Fixture()
        let first = fixture.open()
        let second = fixture.open(album: "b")
        try first.withKey {
            first.viewer.selectAll(nil)
            first.viewer.addPhotosToAlbum(nil)
            try first.choose("Trips / Target")
            try first.sheet("first add").finish(.alertFirstButtonReturn)
            try wait("first add published") { second.source.lastIDs == ["1", "2", "3"] }
        }
        try second.withKey {
            second.viewer.selectAll(nil)
            second.viewer.removePhotosFromAlbum(nil)
            try second.sheet("second remove").finish(.alertFirstButtonReturn)
            try wait("second remove published") { second.source.lastIDs.isEmpty }
            second.viewer.reverseAlbumMembership(nil)
            try second.sheet("second reversal").finish(.alertFirstButtonReturn)
            try wait("second reversal published") { second.source.lastIDs == ["1", "2", "3"] }
        }
        try first.withKey {
            first.viewer.reverseAlbumMembership(nil)
            try first.expectError(.stale)
            try expect(fixture.store.writes == 3, "a superseded receipt cannot change membership")
        }
    }

    private static func nativeSheet() throws {
        let fixture = Fixture()
        let gallery = fixture.open()
        gallery.useNativePresentation()
        let main = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
        guard let item = main?.first(where: { $0.action == #selector(SystemPhotoLibraryViewController.addPhotosToAlbum(_:)) }) else {
            throw Failure(description: "actual File menu command unavailable")
        }
        try gallery.withKey {
            gallery.viewer.selectAll(nil)
            guard let action = item.action else { throw Failure(description: "missing File menu action") }
            gallery.window.makeFirstResponder(try gallery.find(ZoomableImageView.self))
            try expect(NSApp.sendAction(action, to: item.target, from: item), "File menu routes through the responder chain")
            try wait("native picker attached") { gallery.window.attachedSheet != nil }
            guard let picker = gallery.window.attachedSheet else { throw Failure(description: "picker is missing") }
            let popup = try gallery.find(NSPopUpButton.self, in: picker.contentView)
            popup.selectItem(withTitle: "Trips / Target")
            gallery.window.endSheet(picker, returnCode: .alertFirstButtonReturn)
            try wait("native confirmation replaces the picker") {
                gallery.window.attachedSheet.map { $0 !== picker } == true
            }
            gallery.source.permission = .denied
            gallery.source.changed?()
            try wait("revocation removes the native picker") { gallery.window.attachedSheet == nil }
            try expect(fixture.store.attempts == 0, "revocation cannot attempt a write")
        }
    }

    private static func limitedSheet() throws {
        let fixture = Fixture()
        let gallery = fixture.open()
        gallery.useNativePresentation()
        try gallery.withKey {
            gallery.viewer.addPhotosToAlbum(nil)
            try wait("native picker attached") { gallery.window.attachedSheet != nil }
            fixture.store.update { $0.authorized = false }
            gallery.source.changed?()
            try wait("downgrade removes native picker") { gallery.window.attachedSheet == nil }
            try expect(gallery.viewer.displayedAsset != nil && fixture.store.attempts == 0,
                       "browsing keeps access to the limited library")
        }
    }

    private static func competingSheet() throws {
        let gallery = Fixture().open(album: "a")
        try gallery.withKey {
            gallery.viewer.removePhotosFromAlbum(nil)
            let unrelated = NSAlert()
            unrelated.messageText = "Fixture"
            unrelated.addButton(withTitle: "Close")
            unrelated.beginSheetModal(for: gallery.window)
            defer {
                if let sheet = gallery.window.attachedSheet { gallery.window.endSheet(sheet) }
            }
            try wait("original command abandoned") { !gallery.viewer.membershipCommands.isBusy }
            try expect(gallery.window.attachedSheet === unrelated.window && gallery.sheets.isEmpty,
                       "the active sheet is preserved and no confirmation is queued")
        }
    }

    private static func unverifiedDelta() throws {
        let fixture = Fixture()
        let origin = fixture.open(album: "a")
        let destination = fixture.open(album: "a")
        try origin.withKey {
            origin.viewer.removePhotosFromAlbum(nil)
            let confirmation = try origin.sheet()
            fixture.store.update { $0.proofUnavailable = true }
            confirmation.finish(.alertFirstButtonReturn)
            try wait("destination reloaded after successful removal") { destination.source.lastIDs == ["2", "3"] }
            try expect(fixture.store.writes == 1 && origin.viewer.membershipCommands.reversal == nil,
                       "no inverse command is offered without verification of the change")
        }
    }

    private static func capabilities() throws {
        try expect(SystemPhotoLibraryMembership.canEditMembership(.authorized), "full read/write access permits checking collections")
        for status in [PHAuthorizationStatus.limited, .denied, .restricted, .notDetermined] {
            try expect(!SystemPhotoLibraryMembership.canEditMembership(status), "authorization \(status.rawValue) cannot edit albums")
        }
        let check = SystemPhotoLibraryMembership.capabilities(type:subtype:allows:)
        try expect(check(.album, .albumRegular) { _ in true } == [.add, .remove], "editable user album")
        try expect(check(.album, .albumRegular) { $0 == .removeContent } == [.remove], "remove only")
        try expect(check(.album, .albumRegular) { $0 == .addContent } == [.add], "add only")
        try expect(check(.album, .albumRegular) { $0 == .deleteContent } == [], "asset deletion is unrelated")
        for kind in [PHAssetCollectionSubtype.albumCloudShared, .albumSyncedAlbum, .albumImported] {
            try expect(check(.album, kind) { _ in true }.isEmpty, "restricted album subtype \(kind.rawValue)")
        }
        try expect(check(.smartAlbum, .smartAlbumFavorites) { _ in true }.isEmpty, "smart album")
    }

    private static func addAndReverse() throws {
        let fixture = Fixture()
        let destination = fixture.open(album: "b")
        let unrelated = fixture.open(album: "c")
        let source = fixture.open()
        try source.withKey {
            source.viewer.selectAll(nil)
            source.viewer.addPhotosToAlbum(nil)
            try wait("picker presented") { !source.sheets.isEmpty }
            let titles = (source.sheets.first?.alert.accessoryView as? NSPopUpButton)?.itemTitles ?? []
            try expect(titles == ["Source", "Trips / Target", "Add Only"], "picker only shows addable albums")
            try source.choose("Trips / Target")
            let add = try source.sheet()
            try expect(add.alert.informativeText.contains("Trips / Target") && add.alert.informativeText.contains("3")
                       && add.alert.informativeText.contains("2"), "confirmation shows album, scope of 3 and delta of 2")
            add.finish(.alertFirstButtonReturn)
            add.finish(.alertFirstButtonReturn)
            try expect(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .timedOut, "album transaction blocks quit")
            try wait("destination refreshed") { destination.source.lastIDs == ["1", "2", "3"] }
            try expect(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .success, "album change settled once")
            try expect(fixture.store.writes == 1 && unrelated.source.loads == 2 && source.source.loads == 1,
                       "applies once and reloads only the destination")
            try expect(source.viewer.membershipCommands.reversal?.intent.selection.map(\.id) == ["2", "3"], "only new members enter reversal")
            try expect(source.receipts.count == 1 && source.receipts.first?.contains("Trips / Target") == true &&
                       source.receipts.first?.contains("2") == true && destination.receipts.isEmpty && unrelated.receipts.isEmpty,
                       "only the command owner reports the two changes once")
            source.viewer.reverseAlbumMembership(nil)
            let undo = try source.sheet("reversal confirmation")
            try expect(undo.alert.informativeText.contains("Trips / Target") && undo.alert.informativeText.contains("2"),
                       "reversal confirms original target and precise count")
            undo.finish(.alertFirstButtonReturn)
            try wait("destination refreshed after reversal") { destination.source.lastIDs == ["1"] }
            try expect(fixture.store.writes == 2 && source.viewer.membershipCommands.reversal == nil, "reversal consumed")
            try expect(source.receipts.count == 2 && source.receipts.first != source.receipts.last && destination.receipts.isEmpty,
                       "undo reports the inverse action only at the origin")
        }
    }

    private static func removeAndReverse() throws {
        let fixture = Fixture()
        let other = fixture.open(album: "a")
        let library = fixture.open()
        let origin = fixture.open(album: "a")
        try origin.withKey {
            origin.viewer.selectAll(nil)
            origin.viewer.removePhotosFromAlbum(nil)
            let remove = try origin.sheet()
            try expect(remove.alert.informativeText.contains("Source") && remove.alert.informativeText.contains("3"), "removal shows target and count")
            remove.finish(.alertFirstButtonReturn)
            try wait("both album windows updated") { origin.source.lastIDs.isEmpty && other.source.lastIDs.isEmpty }
            try expect(library.source.lastIDs == ["1", "2", "3"] && fixture.store.allIDs == ["1", "2", "3"], "global assets survive removal")
            try expect(origin.viewer.orderedSelectionIDs.isEmpty && other.viewer.orderedSelectionIDs.isEmpty, "removed IDs leave selections")
            origin.viewer.reverseAlbumMembership(nil)
            try origin.sheet().finish(.alertFirstButtonReturn)
            try wait("empty album can be restored") { other.source.lastIDs == ["1", "2", "3"] }
        }
    }

    private static func menuIsolation() throws {
        let fixture = Fixture()
        let all = fixture.open()
        let removeOnly = fixture.open(album: "r")
        let readOnly = fixture.open(album: "c")
        try all.withKey {
            let remove = #selector(SystemPhotoLibraryViewController.removePhotosFromAlbum(_:))
            let add = #selector(SystemPhotoLibraryViewController.addPhotosToAlbum(_:))
            try expect(!all.enabled(remove) && all.enabled(add), "All Photos can add but never remove")
            try expect(!removeOnly.enabled(remove), "background library cannot take the active command")
            let strip = try all.find(FilmstripView.self).collectionView
            all.viewer.selectAll(nil)
            guard let menu = strip.onContextMenu?(1), let item = menu.items.first(where: { $0.action == add }) else {
                throw Failure(description: "missing context command")
            }
            try expect(all.viewer.orderedSelectionIDs == ["1", "2", "3"] && all.viewer.validateMenuItem(item), "context on selected item preserves selection")
            try all.find(ZoomableImageView.self).onEscape?()
            try expect(!all.viewer.validateMenuItem(item), "selection change invalidates old context")
            all.viewer.addPhotosToAlbum(item)
            try expect(all.sheets.isEmpty, "old context does not open a picker")
            let fromOutside = strip.onContextMenu?(2)
            try expect(fromOutside != nil && all.viewer.orderedSelectionIDs == ["3"], "context outside selection targets the clicked item")
        }
        try readOnly.withKey {
            try expect(!readOnly.enabled(#selector(SystemPhotoLibraryViewController.removePhotosFromAlbum(_:))), "read-only album cannot remove")
        }
        try removeOnly.withKey {
            try expect(removeOnly.enabled(#selector(SystemPhotoLibraryViewController.removePhotosFromAlbum(_:))), "remove-only album allows removal")
            removeOnly.viewer.removePhotosFromAlbum(nil)
            try removeOnly.sheet().finish(.alertFirstButtonReturn)
            try wait("remove-only transaction") { fixture.store.writes == 1 && !removeOnly.viewer.membershipCommands.isBusy }
            try expect(!removeOnly.enabled(#selector(SystemPhotoLibraryViewController.reverseAlbumMembership(_:))), "no reversal if inverse is disallowed")
        }
    }

    private static func expiredMembershipContext() throws {
        let fixture = Fixture()
        let gallery = fixture.open(album: "a")
        let other = fixture.open(album: "a")
        var retainedCommand: NSMenuItem?
        let remove = #selector(SystemPhotoLibraryViewController.removePhotosFromAlbum(_:))
        try gallery.withKey {
            try gallery.find(FilmstripView.self).collectionView.onClick?(2, .command)
            let canvas = try gallery.find(ZoomableImageView.self)
            guard let command = canvas.menu?.items.first(where: { $0.action == remove }) else {
                throw Failure(description: "missing canvas membership command")
            }
            retainedCommand = command
            try expect(gallery.viewer.validateMenuItem(command) && gallery.viewer.orderedSelectionIDs == ["1", "3"],
                       "the canvas menu captures both selected assets")
        }
        try other.withKey {
            try other.find(FilmstripView.self).collectionView.onClick?(2, .command)
            guard let retainedCommand else { throw Failure(description: "missing retained membership menu item") }
            try expect(other.viewer.orderedSelectionIDs == ["1", "3"] && !other.viewer.validateMenuItem(retainedCommand),
                       "a different key gallery cannot accept a retained membership command even at the same scope generation")
        }
        try gallery.withKey {
            guard let command = retainedCommand else { throw Failure(description: "missing retained membership menu item") }
            fixture.store.update { _ = $0.memberships["a"]?.remove("1") }
            gallery.source.changed?()
            try wait("album reload reconciles the removed member") { gallery.viewer.orderedSelectionIDs == ["3"] }
            try expect(gallery.enabled(remove), "the surviving asset allows a newly issued command")
            try expect(!gallery.viewer.validateMenuItem(command), "the old menu cannot retarget the surviving selection")
            gallery.viewer.removePhotosFromAlbum(command)
            try expect(!gallery.viewer.membershipCommands.isBusy && gallery.sheets.isEmpty && fixture.store.writes == 0,
                       "dispatching the expired right-click command cannot open a confirmation or write")
        }
    }

    private static func cancelAndFailure() throws {
        let fixture = Fixture()
        let source = fixture.open()
        try source.withKey {
            source.viewer.addPhotosToAlbum(nil)
            try source.sheet().finish(.alertSecondButtonReturn)
            try expect(fixture.store.writes == 0 && source.sheets.isEmpty, "picker cancellation is inert")
            source.viewer.addPhotosToAlbum(nil)
            try source.choose("Trips / Target")
            try source.expectError(.unchanged)
            source.viewer.selectAll(nil)
            source.viewer.addPhotosToAlbum(nil)
            try source.choose("Trips / Target")
            try source.sheet().finish(.alertSecondButtonReturn)
            try expect(fixture.store.writes == 0 && fixture.store.members("b") == ["1"], "confirmation cancellation is inert")
            source.viewer.addPhotosToAlbum(nil)
            try source.choose("Trips / Target")
            let confirmation = try source.sheet()
            fixture.store.update { $0.failure = true }
            confirmation.finish(.alertFirstButtonReturn)
            try source.expectError(.transaction)
            try expect(fixture.store.writes == 0 && fixture.store.members("b") == ["1"] && source.viewer.membershipCommands.reversal == nil,
                       "failed commit preserves album and reversal history")
            try expect(source.receipts.isEmpty, "cancel, unchanged membership and failure do not report success")
        }
    }

    private static func rejectChanges() throws {
        let mutations: [(LibraryMembershipError, (inout Store.Data) -> Void)] = [
            (.permission, { $0.authorized = false }),
            (.unavailable, { $0.albums["b"] = nil }),
            (.unavailable, { $0.albums["b"] = LibraryAlbum(id: "b", title: "Target", membership: .remove) }),
            (.stale, { $0.albums["b"] = LibraryAlbum(id: "b", title: "Renamed", membership: .add) }),
            (.stale, { $0.albums["b"] = LibraryAlbum(id: "b", title: "Moved / Target", membership: .add) }),
            (.stale, { $0.assets["2"] = nil }),
            (.stale, { $0.assets["2"] = Store.item("2", revision: 2) }),
            (.stale, { $0.memberships["b"] = ["1", "2"] }),
            (.stale, { $0.memberships["a"] = ["1", "3"] }),
        ]
        for (error, mutate) in mutations {
            let fixture = Fixture()
            let source = fixture.open(album: "a")
            try source.withKey {
                source.viewer.selectAll(nil)
                source.viewer.addPhotosToAlbum(nil)
                try source.choose("Trips / Target")
                let confirmation = try source.sheet()
                fixture.store.update(mutate)
                confirmation.finish(.alertFirstButtonReturn)
                try source.expectError(error)
                try expect(fixture.store.writes == 0 && fixture.store.attempts == 0, "pre-transaction revalidation blocks \(error)")
            }
        }
        let fixture = Fixture()
        let source = fixture.open(album: "a")
        try source.withKey {
            source.viewer.removePhotosFromAlbum(nil)
            let confirmation = try source.sheet()
            source.viewer.goLast(nil)
            confirmation.finish(.alertFirstButtonReturn)
            try source.expectError(.stale)
            try expect(fixture.store.attempts == 0, "selection changed after confirmation was presented")
            source.viewer.removePhotosFromAlbum(nil)
            let revoked = try source.sheet()
            source.source.permission = .denied
            fixture.store.update { $0.authorized = false }
            source.source.changed?()
            revoked.finish(.alertFirstButtonReturn)
            try expect(fixture.store.attempts == 0, "revoked window cannot deliver stale confirmation")
        }
    }

    private static func rejectRaces() throws {
        let fixture = Fixture()
        let source = fixture.open(album: "a")
        try source.withKey {
            source.viewer.selectAll(nil)
            source.viewer.addPhotosToAlbum(nil)
            try source.choose("Trips / Target")
            let adding = try source.sheet()
            fixture.store.update { $0.beforeCommit = { $0.memberships["b"] = ["1", "2"] } }
            adding.finish(.alertFirstButtonReturn)
            try source.expectError(.stale)
            try expect(fixture.store.attempts == 1 && fixture.store.writes == 0, "membership checked again at transaction boundary")
            source.viewer.addPhotosToAlbum(nil)
            try source.choose("Trips / Target")
            try source.sheet().finish(.alertFirstButtonReturn)
            try wait("successful addition") { !source.viewer.membershipCommands.isBusy }
            fixture.store.update { $0.memberships["b"] = ["1", "2"] }
            source.viewer.reverseAlbumMembership(nil)
            try source.expectError(.stale)
            try expect(fixture.store.writes == 1 && fixture.store.members("b") == ["1", "2"], "stale reversal never touches pre-existing members")
        }
    }

    @MainActor private final class Fixture {
        let store = Store()
        /// One isolated defaults suite per fixture: every window in a scenario
        /// shares the recent-album state, and no state leaks between tests or
        /// suite runs through the standard defaults.
        lazy var preferences = UserDefaults(suiteName: "membership-fixture-" + UUID().uuidString)
        lazy var provider = SystemPhotoLibraryMembership(access: store)
        func open(album: String? = nil) -> Session {
            let source = Source(store, provider)
            guard let preferences else { return Session(source: source, album: album, preferences: .standard) }
            // A nil album explicitly means the whole library; the gallery's
            // recent-album memory must not substitute the last album here.
            if album == nil { preferences.removeObject(forKey: "systemLibraryRecentAlbum") }
            return Session(source: source, album: album, preferences: preferences)
        }
    }

    @MainActor private final class Session {
        struct Sheet { let alert: NSAlert; let finish: (NSApplication.ModalResponse) -> Void }
        let source: Source
        let viewer: SystemPhotoLibraryViewController
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        var sheets: [Sheet] = []
        var receipts: [String] = []
        private let nativePresentation: LibraryMembershipCommands.Presenter

        init(source: Source, album: String?, preferences: UserDefaults) {
            self.source = source
            viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
            window.isReleasedWhenClosed = false
            window.contentViewController = viewer
            _ = viewer.view
            nativePresentation = viewer.membershipCommands.present
            let display = viewer.membershipCommands.didCommit
            viewer.membershipCommands.didCommit = { [weak self] plan, window in
                display?(plan, window)
                self?.receipts.append(LibraryMembershipText.receipt(for: plan))
            }
            viewer.membershipCommands.present = { [weak self] alert, _, finish in
                self?.sheets.append(Sheet(alert: alert, finish: finish))
                return {}
            }
            if let album, let menu = try? find(NSPopUpButton.self),
               let item = menu.itemArray.first(where: { $0.representedObject as? String == album }) {
                menu.select(item)
                if let action = menu.action { _ = NSApp.sendAction(action, to: menu.target, from: menu) }
            }
        }

        deinit {
            MainActor.assumeIsolated {
                viewer.stop()
                window.orderOut(nil)
            }
        }

        func enabled(_ action: Selector) -> Bool {
            viewer.validateMenuItem(NSMenuItem(title: "Fixture", action: action, keyEquivalent: ""))
        }

        func withKey(_ check: () throws -> Void) throws { try SystemPhotoLibraryHostSelfTest.withKeyWindow(window, check: check) }

        func find<T: NSView>(_ type: T.Type, in root: NSView? = nil) throws -> T {
            func find(in view: NSView) -> T? {
                if let match = view as? T { return match }
                return view.subviews.lazy.compactMap { find(in: $0) }.first
            }
            guard let match = find(in: root ?? viewer.view) else { throw Failure(description: "missing \(type)") }
            return match
        }

        func useNativePresentation() { viewer.membershipCommands.present = nativePresentation }

        func sheet(_ description: String = "confirmation or notice sheet presented") throws -> Sheet {
            try wait(description) { !sheets.isEmpty }
            return sheets.removeFirst()
        }

        func choose(_ title: String) throws {
            let picker = try sheet()
            guard let popup = picker.alert.accessoryView as? NSPopUpButton, popup.itemTitles.contains(title) else {
                throw Failure(description: "missing selectable album \(title)")
            }
            popup.selectItem(withTitle: title)
            picker.finish(.alertFirstButtonReturn)
        }

        func expectError(_ error: LibraryMembershipError) throws {
            let notice = try sheet()
            try expect(notice.alert.messageText == LibraryMembershipText.message(for: error), "expected \(error), got \(notice.alert.messageText)")
            notice.finish(.alertFirstButtonReturn)
        }
    }

    private final class Source: SystemLibraryProviding {
        let store: Store
        let membershipProvider: SystemPhotoLibraryMembership?
        var canEditAlbumMembership: Bool { store.read(\.authorized) }
        var permission = LibraryPermission.allowed
        var changed: (() -> Void)?
        var loads = 0
        var lastIDs: [String] = []
        init(_ store: Store, _ provider: SystemPhotoLibraryMembership) { self.store = store; membershipProvider = provider }
        func isCurrent(_ item: LibraryImageItem) -> Bool { store.read { $0.assets[item.id] == item } }
        func authorize(_ completion: @escaping (LibraryPermission) -> Void) {
            assertionFailure("Membership tests must never request authorization")
            completion(permission)
        }
        func load(albumID: String?, completion: @escaping ([LibraryAlbum], LibraryAssets) -> Void) {
            loads += 1
            let (albums, assets) = store.read { data in
                let ids = albumID.map { data.memberships[$0] ?? [] } ?? Set(data.assets.keys)
                return (data.albums.values.sorted { $0.id < $1.id }, ids.sorted().compactMap { data.assets[$0] })
            }
            lastIDs = assets.map(\.id)
            completion(albums, Assets(items: assets))
        }
        func request(item: LibraryImageItem, size: CGSize, version: PHImageRequestOptionsVersion,
                     resize: PHImageRequestOptionsResizeMode, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult, CGSize?) -> Void) -> Int32 {
            request(item: item, size: size, network: network, progress: progress) { completion($0, nil) }
        }
        func request(item: LibraryImageItem, size: CGSize, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (LibraryImageResult) -> Void) -> Int32 { 1 }
        func cancel(_ request: Int32) {}
        func observe(_ changed: @escaping (Set<String>?) -> Void) { self.changed = { changed(nil) } }
        func stop() { changed = nil }
    }

    private struct Assets: LibraryAssets {
        let items: [LibraryImageItem]
        var count: Int { items.count }
        func item(at index: Int) -> LibraryImageItem { items[index] }
        func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
    }

    private final class Store: LibraryMembershipAccess {
        struct Data {
            var authorized = true
            var failure = false
            var proofUnavailable = false
            var beforeCommit: ((inout Data) -> Void)?
            var writes = 0
            var attempts = 0
            var albums = [
                "a": LibraryAlbum(id: "a", title: "Source", membership: [.add, .remove]),
                "b": LibraryAlbum(id: "b", title: "Trips / Target", parentIDs: ["trips"], membership: [.add, .remove]),
                "c": LibraryAlbum(id: "c", title: "Read Only"),
                "p": LibraryAlbum(id: "p", title: "Add Only", membership: .add),
                "r": LibraryAlbum(id: "r", title: "Remove Only", membership: .remove),
            ]
            var assets = Dictionary(uniqueKeysWithValues: ["1", "2", "3"].map { ($0, Store.item($0)) })
            var memberships: [String: Set<String>] = ["a": ["1", "2", "3"], "b": ["1"], "c": ["3"], "r": ["1"]]
        }
        // The transaction can check a reversal receipt while holding the fixture's data lock.
        private let lock = NSRecursiveLock()
        private var data = Data()
        static func item(_ id: String, revision: TimeInterval = 1) -> LibraryImageItem {
            LibraryImageItem(id: id, pixelSize: CGSize(width: 20, height: 10), modificationDate: Date(timeIntervalSince1970: revision))
        }
        func update<T>(_ update: (inout Data) throws -> T) rethrows -> T {
            lock.lock()
            var next = data
            defer {
                data = next
                lock.unlock()
            }
            return try update(&next)
        }
        func read<T>(_ read: (Data) throws -> T) rethrows -> T {
            lock.lock(); defer { lock.unlock() }
            return try read(data)
        }
        var writes: Int { read(\.writes) }
        var attempts: Int { read(\.attempts) }
        var allIDs: [String] { read { $0.assets.keys.sorted() } }
        func members(_ album: String) -> Set<String> { read { $0.memberships[album] ?? [] } }
        func inspect(_ intent: LibraryMembershipIntent) throws -> LibraryMembershipState { try read { try state(intent, in: $0) } }
        private func state(_ intent: LibraryMembershipIntent, in data: Data) throws -> LibraryMembershipState {
            guard data.authorized else { throw LibraryMembershipError.permission }
            guard let album = data.albums[intent.target.id] else { throw LibraryMembershipError.unavailable }
            let ids = intent.selection.map(\.id)
            let inSource = intent.sourceAlbumID.map { data.memberships[$0]?.isSuperset(of: ids) == true } ?? true
            return LibraryMembershipState(targetPath: album.title, capabilities: album.membership,
                                          assets: ids.compactMap { data.assets[$0] },
                                          targetMembers: data.memberships[album.id] ?? [], sourceContainsSelection: inSource)
        }
        func commit(_ plan: LibraryMembershipPlan, whileCurrent: @escaping () -> Bool) throws -> (() -> Bool)? {
            try update { data in
                data.attempts += 1
                let beforeCommit = data.beforeCommit
                data.beforeCommit = nil
                beforeCommit?(&data)
                guard whileCurrent() else { throw LibraryMembershipError.stale }
                try plan.validate(state(plan.intent, in: data))
                guard !data.failure else { throw LibraryMembershipError.transaction }
                let ids = plan.delta.map(\.id)
                let target = plan.intent.target.id
                switch plan.intent.action {
                case .add: data.memberships[target, default: []].formUnion(ids)
                case .remove: data.memberships[target, default: []].subtract(ids)
                }
                data.writes += 1
                guard !data.proofUnavailable else { return nil }
                let receipt = data.memberships[target]
                return { [weak self] in self?.read { $0.memberships[target] == receipt } == true }
            }
        }
    }
}
#endif
