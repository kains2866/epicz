#if DEBUG
import AppKit
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

@MainActor
enum SystemPhotoLibraryLiveSelfTest {
    static func run(in fixtures: URL) -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1; NSLog("LIBRARYLIVE FAIL %@", message) }
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 5)
            while !condition(), Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            return condition()
        }
        func visible<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
            guard !view.isHidden else { return nil }
            if let match = view as? T, matches(match) { return match }
            for child in view.subviews {
                if let match = visible(type, in: child, where: matches) { return match }
            }
            return nil
        }
        guard let image = CGContext(data: nil, width: 192, height: 144, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { return 1 }
        let source = FakeLibrary()
        let suite = "epicz.library.media-test.\(UUID())"
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let details = SystemPhotoLibraryToolsSelfTest.Details()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: details, preferences: preferences)
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        window.setContentSize(NSSize(width: 640, height: 420))
        defer { viewer.stop(); host.close() }
        let root = viewer.view
        guard let canvas = visible(ZoomableImageView.self, in: root, where: { _ in true }),
              let command = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first(where: {
                  $0.action == #selector(ViewerViewController.playLivePhoto(_:))
              }) else { return 1 }
        let assets = FakeAssets(count: 2, size: CGSize(width: 192, height: 144), liveIDs: ["0"])
        let albums = [LibraryAlbum(id: "one", title: "Fixture Album")]
        let download = L10n.t("photoLibrary.download", "下载以查看")
        let cancel = L10n.t("alert.cancel", "取消")
        let retry = L10n.t("photoLibrary.retry", "重试")
        func click(_ title: String) -> Bool {
            guard let button = visible(NSButton.self, in: root, where: { $0.title == title && $0.isEnabled }) else { return false }
            return button.sendAction(button.action, to: button.target)
        }
        func showsText(_ text: String) -> Bool {
            visible(NSTextField.self, in: root, where: { $0.stringValue == text }) != nil
        }
        func player() -> PHLivePhotoView? { visible(PHLivePhotoView.self, in: root, where: { _ in true }) }
        func keyEvent(_ combo: KeyCombo, repeated: Bool = false) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers,
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: combo.chars, charactersIgnoringModifiers: combo.chars,
                             isARepeat: repeated, keyCode: combo.keyCode)
        }
        let badgeTitle = L10n.t("live.badge", "实况")
        func badge() -> NSButton? { visible(NSButton.self, in: root, where: { $0.title == badgeTitle }) }
        let original = Shortcuts.combo(for: .playLive)
        let shortcut = KeyCombo(keyCode: 5, mods: [.option, .control], chars: "g")
        Shortcuts.set(shortcut, for: .playLive)
        defer { Shortcuts.set(original, for: .playLive) }
        source.loads.last?.finish(albums, assets)
        source.mainRequest?.finish(.image(image, final: true))
        canvas.actualSize()
        let still = source.mainRequest?.token
        let zoom = canvas.displayedScale
        func playbackAvailable() -> Bool {
            var available = false
            try? SystemPhotoLibraryHostSelfTest.withKeyWindow(window) { available = viewer.validateMenuItem(command) }
            return available
        }
        check(source.liveRequests.isEmpty && player() == nil && playbackAvailable(), "browsing shows the still without requesting motion")
        check(badge() == nil, "the Live Photo badge starts hidden with the rest of the top zone")
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        check(badge().map { root.bounds.contains($0.convert($0.bounds, to: root)) && !$0.bounds.isEmpty } == true,
              "the displayed Live Photo has a visible native LIVE button")
        check(click(badgeTitle) && source.liveRequests.last?.network == false, "LIVE requests local motion")
        check(click(cancel), "a request from LIVE can be cancelled")
        check(click(badgeTitle), "LIVE is available again after cancelling")
        source.liveRequests.last?.finish(.missingResource)
        check(badge() == nil && player() == nil && showsText(L10n.t("photoLibrary.liveMissingResource", "照片图库缺少播放此实况照片所需的资源。")) &&
              click(L10n.t("dp.close", "关闭")), "missing motion presents a dismissible explanation")
        let requestsBeforeShortcut = source.liveRequests.count
        check(!canvas.debugAFVisible && details.focus.isEmpty, "focus inspection starts off")
        check(command.keyEquivalent == "g" && command.keyEquivalentModifierMask == shortcut.modifiers, "normal menu reflects the configured shortcut")
        check(command.action.map { action in canvas.menu?.items.contains { LibraryContextTarget.command(action, in: $0) } == true } == true, "Live Photo context command uses the same selector")
        window.makeFirstResponder(canvas)
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                guard let menu = NSApp.mainMenu, let firstPress = keyEvent(shortcut), let repeatPress = keyEvent(shortcut, repeated: true) else {
                    check(false, "menu shortcut events are available")
                    return
                }
                check(menu.performKeyEquivalent(with: firstPress), "normal menu dispatches the configured shortcut")
                _ = menu.performKeyEquivalent(with: repeatPress)
                check(source.liveRequests.last.map { !source.cancelled.contains($0.token) } == true,
                      "holding the menu shortcut does not cancel its first request")
            }
        } catch { check(false, "cannot focus the gallery for menu shortcut dispatch") }
        guard let local = source.liveRequests.last else {
            check(false, "gallery shortcut did not request motion")
            return failures
        }
        check(source.liveRequests.count == requestsBeforeShortcut + 1 && local.asset == "0" && !local.network && player() == nil,
              "configured shortcut requests local motion once")
        local.finish(.cloud)
        check(source.liveRequests.count == requestsBeforeShortcut + 1 && showsText(L10n.t("photoLibrary.liveCloud", "实况照片的动态内容储存在 iCloud 中。")),
              "cloud-only motion waits for explicit download")
        check(click(download), "download action is visible and enabled")
        guard let cloud = source.liveRequests.last, cloud.token != local.token else { return failures + 1 }
        cloud.progress(0.42)
        check(cloud.network && cloud.asset == "0" && showsText(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 42)),
              "download displays progress for the selected asset")
        cloud.progress(0.999)
        cloud.progress(0.5)
        check(showsText(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 99)),
              "Live Photo download progress neither rounds up to completion nor moves backward")
        check(click(cancel) && source.cancelled.contains(cloud.token), "Cancel interrupts the explicit download")
        cloud.progress(0.99)
        cloud.finish(.failure)
        check(canvas.debugImage === image && canvas.displayedScale == zoom && source.mainRequest?.token == still &&
              !showsText(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 99)),
              "cancel preserves the still, zoom, and request despite late callbacks")

        var live: PHLivePhoto?
        let jpeg = fixtures.appendingPathComponent("LIVE_0001.jpg").resolvingSymlinksInPath()
        let mov = fixtures.appendingPathComponent("LIVE_0001.mov").resolvingSymlinksInPath()
        if FileManager.default.fileExists(atPath: jpeg.path) || FileManager.default.fileExists(atPath: mov.path) {
            guard RawPairSelfTest.contains(jpeg, in: fixtures), RawPairSelfTest.contains(mov, in: fixtures) else { return 1 }
            var finished = false
            LivePhoto.load(photo: jpeg, movie: mov, targetSize: CGSize(width: 192, height: 144)) { value in
                live = value
                finished = true
            }
            check(wait { finished } && live != nil, "native paired fixture yields a full PHLivePhoto")
            var staged: Bool?
            Task {
                do {
                    let files = try await LiveShareDirectory().stage(still: jpeg, movie: mov)
                    staged = files.urls.count == 2 && zip(files.urls, [jpeg, mov]).allSatisfy {
                        FileManager.default.contentsEqual(atPath: $0.path, andPath: $1.path)
                    }
                } catch { NSLog("LIVE stage error %@", error.localizedDescription); staged = false }
            }
            check(wait { staged != nil } && staged == true, "share staging preserves both validated Live Photo resources byte for byte")
        }

        viewer.playLivePhoto(command)
        let previous = source.liveRequests.last
        viewer.navigateForward(nil)
        if let live { previous?.finish(.photo(live)) } else { previous?.finish(.cloud) }
        check(previous.map { source.cancelled.contains($0.token) } == true && player() == nil &&
              !viewer.validateMenuItem(command) && badge() == nil && source.mainRequest?.asset == "1",
              "navigation cancels motion and rejects a late result on an ordinary still")
        viewer.playLivePhoto(command)
        check(source.liveRequests.last?.token == previous?.token, "plain still cannot start a motion request")
        viewer.navigateBackward(nil)
        viewer.playLivePhoto(command)
        let obsolete = source.liveRequests.last
        source.changed?()
        check(!viewer.validateMenuItem(command) && obsolete.map { source.cancelled.contains($0.token) } == true,
              "photo-library change cancels motion before replacement scope is validated")
        source.loads.last?.finish(albums, assets)
        viewer.playLivePhoto(command)
        let refreshed = source.liveRequests.last
        if let live { obsolete?.finish(.photo(live)) } else { obsolete?.finish(.cloud) }
        check(refreshed?.token != obsolete?.token && player() == nil && visible(NSButton.self, in: root, where: { $0.title == cancel }) != nil,
              "late motion for the same asset cannot replace the new scope's pending state")
        refreshed?.finish(.failure)
        check(click(retry) && source.liveRequests.last?.network == false, "retry after a local failure remains local")
        source.liveRequests.last?.finish(.cloud)
        check(click(download), "explicit retry can request cloud motion again")
        source.liveRequests.last?.finish(.failure)
        check(showsText(L10n.t("clip.err.network", "下载没有完成，请检查网络后重试")), "an interrupted motion download shows connection guidance")
        check(click(retry) && source.liveRequests.last?.network == true, "retry after a cloud failure is explicit")

        if let live {
            source.mainRequest?.finish(.image(image, final: true))
            canvas.actualSize()
            let saved = canvas.debugImage
            let zoom = canvas.displayedScale
            let focus = NSMenuItem(title: "", action: #selector(viewer.toggleAFPoint(_:)), keyEquivalent: "")
            let afDirectory = fixtures.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: afDirectory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: afDirectory) }
            let afFile = afDirectory.appendingPathComponent("synthetic-af.jpg")
            if let writer = CGImageDestinationCreateWithURL(afFile as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                let properties = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifSubjectArea: [96, 72, 24, 24]]]
                CGImageDestinationAddImage(writer, image, properties as CFDictionary)
                check(CGImageDestinationFinalize(writer), "write synthetic Live still focus metadata")
            } else { check(false, "create synthetic Live still focus fixture") }
            viewer.toggleAFPoint(nil)
            details.focus.last?.finish(LibraryFocusFile(url: afFile, orientation: .up))
            check(wait { canvas.debugAFVisible }, "the Live Photo still shows focus boxes before playback")
            let focusRequests = details.focus.count
            source.liveRequests.last?.finish(.photo(live))
            let cancelledPlayer = player()
            check(cancelledPlayer != nil && cancelledPlayer?.frame == canvas.frame && window.firstResponder === canvas,
                  "native playback fits the canvas while the still keeps keyboard focus")
            check(cancelledPlayer?.livePhoto == nil, "same-turn Escape can cancel before PhotosUI prepares a player item")
            check(!canvas.debugAFVisible && !viewer.validateMenuItem(focus) && focus.state == .on,
                  "Live playback clears still focus boxes and preserves the user's AF setting")
            if let escape = keyEvent(KeyCombo(keyCode: 53, chars: "\u{1B}")) { window.sendEvent(escape) }
            check(player() == nil && saved === canvas.debugImage && zoom == canvas.displayedScale,
                  "Escape removes playback and restores the original still and zoom")
            check(details.focus.count == focusRequests + 1 && viewer.validateMenuItem(focus) && focus.state == .on,
                  "returning from playback restores local focus inspection for the saved still")
            viewer.toggleAFPoint(nil)
            SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
            check(click(badgeTitle), "the LIVE button can start native playback after Escape")
            source.liveRequests.last?.finish(.photo(live))
            check(player() != nil && badge() == nil, "native replay replaces the LIVE button with playback")
            let replay = player() as? LibraryLivePhotoView
            let start = ProcessInfo.processInfo.systemUptime
            var prepared = false, badgeHidden = false
            let completed = wait {
                if replay?.livePhoto === live {
                    prepared = true
                    badgeHidden = replay?.livePhotoBadgeView?.isHidden != false
                }
                return player() == nil
            }
            NSLog("LIBRARYLIVE replay prepared=%d removed=%d sameStill=%d seconds=%.3f", prepared ? 1 : 0,
                  completed ? 1 : 0, saved === canvas.debugImage ? 1 : 0, ProcessInfo.processInfo.systemUptime - start)
            check(cancelledPlayer?.livePhoto == nil, "cancelled player stays detached during replay")
            check(prepared && badgeHidden, "replay prepares the requested photo and hides the duplicate LIVE badge")
            check(replay?.debugBegan == true, "PhotosUI reports full playback beginning")
            check(replay?.debugEnded == true, "PhotosUI reports full playback ending")
            check(completed, "native playback removes the player within five seconds")
            check(saved === canvas.debugImage && zoom == canvas.displayedScale, "native replay preserves the still and zoom")
            if !completed { canvas.onEscape?() }
            SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
            check(badge() != nil, "the LIVE button is available after playback")
            check(click(badgeTitle), "start a fresh playback to cancel after preparation")
            source.liveRequests.last?.finish(.photo(live))
            let running = player() as? LibraryLivePhotoView
            check(wait { running?.debugBegan == true }, "playback starts before a mid-playback Escape")
            if let escape = keyEvent(KeyCombo(keyCode: 53, chars: "\u{1B}")) { window.sendEvent(escape) }
            check(player() == nil && running?.livePhoto == nil && saved === canvas.debugImage && zoom == canvas.displayedScale,
                  "Escape also tears down an already playing photo and preserves the canvas")
        } else {
            canvas.onEscape?()
        }

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
            if let button = badge() {
                let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: root)
                check(root.hitTest(center) === button, "LIVE accepts pointer input in \(appearance.rawValue)")
            } else { check(false, "LIVE button missing in \(appearance.rawValue)") }
            viewer.playLivePhoto(command)
            source.liveRequests.last?.finish(.cloud)
            root.layoutSubtreeIfNeeded()
            if let button = visible(NSButton.self, in: root, where: { $0.title == download }) {
                check(root.bounds.contains(button.convert(button.bounds, to: root)), "cloud action fits the 640 × 420 \(appearance.rawValue) window")
            } else { check(false, "cloud action missing at narrow window size") }
            canvas.onEscape?()
        }
        let canvasShortcut = KeyCombo(keyCode: 5, chars: "g")
        Shortcuts.set(canvasShortcut, for: .playLive)
        viewer.toggleCleanup(nil)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        check(viewer.reviewView != nil && playbackAvailable() &&
              viewer.helpContext.lines.contains(canvasShortcut.display + "   " + ShortcutAction.playLive.title),
              "the focused Live Photo viewer still accepts its playback key with Cleanup open")
        if let press = keyEvent(canvasShortcut), let repeated = keyEvent(canvasShortcut, repeated: true) {
            let count = source.liveRequests.count
            window.sendEvent(press)
            window.sendEvent(repeated)
            check(source.liveRequests.count == count + 1 && source.liveRequests.last.map { !source.cancelled.contains($0.token) } == true,
                  "the canvas handles a configured single-key shortcut once")
            check(!viewer.helpContext.lines.contains(ContextHelp.closeCleanup), "Escape first stops Live Photo playback")
        } else { check(false, "canvas shortcut events are available") }
        let background = source.liveRequests.last
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        if let live { background?.finish(.photo(live)) } else { background?.finish(.cloud) }
        check(background.map { source.cancelled.contains($0.token) } == true && player() == nil,
              "changing key windows cannot start motion in the background gallery")
        check(viewer.helpContext.lines.contains(ContextHelp.closeCleanup), "Escape can close Cleanup after motion stops")
        canvas.onEscape?()
        check(viewer.reviewView == nil, "Escape closes Cleanup from the still viewer")
        viewer.playLivePhoto(command)
        let albumRequest = source.liveRequests.last
        SystemPhotoLibrarySelfTest.hoverBar(.top, in: viewer)
        if let popup = visible(NSPopUpButton.self, in: root, where: { $0.numberOfItems == 2 }) {
            popup.selectItem(at: 1)
            _ = popup.sendAction(popup.action, to: popup.target)
        }
        check(source.loads.last?.album == "one" && albumRequest.map { source.cancelled.contains($0.token) } == true,
              "changing albums invalidates pending motion")
        source.loads.last?.finish(albums, assets)
        viewer.playLivePhoto(command)
        let revoked = source.liveRequests.last
        source.permission = .denied
        if let live { revoked?.finish(.photo(live)) } else { revoked?.finish(.cloud) }
        check(source.stops == 1 && player() == nil && canvas.debugImage == nil && !viewer.validateMenuItem(command),
              "revocation rejects motion and clears the viewer")
        NSLog("LIBRARYLIVE summary %d checks, %d failures, native fixture=%d", checks, failures, live == nil ? 0 : 1)
        return failures
    }
}
#endif
