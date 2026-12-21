#if DEBUG
import AppKit
import AVKit
import Photos

@MainActor
enum SystemPhotoLibraryVideoSelfTest {
    private final class InterruptedDownload: PhotoKitAccess, @unchecked Sendable {
        final class Asset: PHAsset, @unchecked Sendable {
            override var localIdentifier: String { "interrupted-clip" }
            override var mediaType: PHAssetMediaType { .video }
            override var duration: TimeInterval { 8 }
        }

        let asset = Asset()
        let url: URL
        private let lock = NSLock()
        private var attempts = 0
        private var cancelledIDs: [Int32] = []
        var status: PHAuthorizationStatus { .limited }
        var nativeCancellation: Bool { lock.withLock { cancelledIDs == [17] } }
        init(url: URL) { self.url = url }

        func asset(id: String) -> PHAsset? { id == asset.localIdentifier ? asset : nil }
        func requestVideo(_ asset: PHAsset, options: PHVideoRequestOptions,
                          result: @escaping (AVPlayerItem?, [AnyHashable: Any]?) -> Void) -> Int32 {
            if lock.withLock({ attempts += 1; return attempts }) > 1 {
                result(AVPlayerItem(url: url), nil)
                return 18
            }
            var stop = ObjCBool(false)
            options.progressHandler?(0.42, nil, &stop, nil)
            let error = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkError.rawValue)
            options.progressHandler?(0.42, error, &stop, nil)
            options.progressHandler?(0.8, nil, &stop, nil)
            return 17
        }

        func authorize(_ callback: @escaping (PHAuthorizationStatus) -> Void) { callback(status) }
        func collections(in folder: PHCollectionList?) -> PHFetchResult<PHCollection> { preconditionFailure() }
        func assets(in album: PHAssetCollection?, sortDescriptors: [NSSortDescriptor]) -> PHFetchResult<PHAsset> { preconditionFailure() }
        func originalFilename(for asset: PHAsset) -> String? { nil }
        func originalSize(for asset: PHAsset) -> CGSize? { nil }
        func assets(ids: [String]) -> PHFetchResult<PHAsset> { preconditionFailure() }
        func request(_ asset: PHAsset, size: CGSize, options: PHImageRequestOptions,
                     result: @escaping (NSImage?, [AnyHashable: Any]?) -> Void) -> Int32 { preconditionFailure() }
        func requestLivePhoto(_ asset: PHAsset, size: CGSize, options: PHLivePhotoRequestOptions,
                              result: @escaping (PHLivePhoto?, [AnyHashable: Any]?) -> Void) -> Int32 { preconditionFailure() }
        func cancel(_ id: Int32) { lock.withLock { cancelledIDs.append(id) } }
        func register(_ observer: PHPhotoLibraryChangeObserver) {}
        func unregister(_ observer: PHPhotoLibraryChangeObserver) {}
        func transact(_ changes: @escaping () throws -> Void) throws { preconditionFailure() }
    }

    private final class VideoLibrary: FakeLibrary, LibraryVideoProviding {
        struct VideoRequest {
            let token: Int32
            let item: LibraryImageItem
            let network: Bool
            let progress: (Double) -> Void
            let finish: (LibraryVideoResult) -> Void
        }
        override func authorize(_ completion: @escaping (LibraryPermission) -> Void) { completion(permission) }
        var videoRequests: [VideoRequest] = []
        var immediateVideoResult: LibraryVideoResult?

        func requestVideo(_ item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                          completion: @escaping (LibraryVideoResult) -> Void) -> Int32 {
            let token = Int32(10_001 + videoRequests.count)
            videoRequests.append(VideoRequest(token: token, item: item, network: network, progress: progress, finish: completion))
            if let result = immediateVideoResult {
                immediateVideoResult = nil
                completion(result)
            }
            return token
        }
    }

    private final class Assets: LibraryAssets {
        let items: [LibraryImageItem]
        private(set) var reads = 0
        var count: Int { items.count }

        init(items: [LibraryImageItem]) { self.items = items }

        func item(at index: Int) -> LibraryImageItem {
            reads += 1
            return items[index]
        }
        func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }
    }

    static func run(in fixtures: URL) -> Int32 {
        var total = 0, failures: Int32 = 0
        let defaults = UserDefaults.standard
        let toolbarSettings = ["toolbarMode", "toolbarHidden"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in toolbarSettings { defaults.set(value, forKey: key) } }
        ViewerViewController.toolbarMode = .edges
        func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
            total += 1
            if !condition() { failures += 1; NSLog("LIBRARYVIDEO FAIL %@", reason) }
        }
        defer { NSLog("LIBRARYVIDEO summary %d checks, %d failures", total, failures) }
        do {
            let provider = VideoLibrary()
            let clip = LibraryImageItem(id: "closing", pixelSize: CGSize(width: 320, height: 180),
                                        modificationDate: nil, media: .video(duration: 8))
            var playback: LibraryVideoPlayback? = LibraryVideoPlayback(source: provider, canvas: ZoomableImageView(), titleBar: NSView())
            playback?.toggle(clip, fromTransport: true, isCurrent: { true })
            playback = nil
            check(provider.videoRequests.last.map { provider.cancelled.contains($0.token) } == true,
                  "releasing playback cancels a pending Photos request without an explicit stop")
        }
        do {
            let url = fixtures.appendingPathComponent("slow.mov")
            check(Video.poster(url, maxPixel: 192, isCancelled: { true }) == nil,
                  "a cancelled poster request exits before starting frame generation")
            let result = Video.blockingMeta(url, timeout: 0.01) { _ in
                try? await Task.sleep(nanoseconds: 150_000_000)
                return Video.Meta(size: CGSize(width: 640, height: 480), duration: 1, playable: true)
            }
            check(result == nil, "a stalled video read must release the worker without a late result")
            check(Video.timeText(.nan) == "0:00" && Video.timeText(.infinity) == "0:00" && Video.timeText(3661.9) == "1:01:01",
                  "invalid player times are safe and normal timestamps still truncate")
        }
        do {
            let url = fixtures.appendingPathComponent("reopen.mov")
            var requests: [CheckedContinuation<Video.Meta?, Never>] = []
            var messages = 0
            let playback = VideoPlayback(imageView: ZoomableImageView()) { _ in
                await withCheckedContinuation { requests.append($0) }
            }
            playback.onMessage = { _ in messages += 1 }
            playback.show(url)
            check(wait { requests.count == 1 }, "first metadata request started")
            playback.clear()
            playback.show(url)
            check(wait { requests.count == 2 }, "reopened the same video while loading")
            for request in requests { request.resume(returning: nil) }
            check(wait { playback.unplayable } && messages == 1, "only the current opening may report a video failure")
            playback.clear()
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 5)
            while !condition(), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            return condition()
        }
        do {
            let access = InterruptedDownload(url: fixtures.appendingPathComponent("independent-video.mp4"))
            let source = SystemPhotoLibrarySource(access: access)
            let item = LibraryImageItem(asset: access.asset)
            var updates: [Double] = [], failures = 0
            let token = source.requestVideo(item, network: true, progress: { updates.append($0) }) { result in
                if case .failure = result { failures += 1 }
            }
            check(wait { failures == 1 && access.nativeCancellation } && updates == [0.42],
                  "a PhotoKit progress error fails and cancels video preparation once, even before a native request ID is published")
            var retried = false
            let retry = source.requestVideo(item, network: true, progress: { _ in }) { result in
                if case .item = result { retried = true }
            }
            check(wait { retried } && failures == 1 && updates == [0.42], "a new request succeeds after a PhotoKit progress error")
            source.cancel(token)
            source.cancel(retry)
        }
        func find<T: NSView>(_ type: T.Type, in root: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
            guard !root.isHidden else { return nil }
            if let view = root as? T, matches(view) { return view }
            for child in root.subviews {
                if let view = find(type, in: child, where: matches) { return view }
            }
            return nil
        }
        func hoverTransport(in viewer: SystemPhotoLibraryViewController) {
            // Layout can move the bar during a strip transition. Production also ignores pointer moves during a drag.
            let visible = wait {
                viewer.view.layoutSubtreeIfNeeded()
                guard NSEvent.pressedMouseButtons == 0,
                      let bar = viewer.canvas.superview?.subviews.compactMap({ $0 as? VideoBar }).first else { return false }
                let frame = bar.convert(bar.bounds, to: viewer.view)
                viewer.moveBrowsePointer(to: CGPoint(x: frame.midX, y: frame.midY), buttons: 0)
                viewer.view.layoutSubtreeIfNeeded()
                return !bar.isHiddenOrHasHiddenAncestor && bar.alphaValue > 0.99 && frame == bar.convert(bar.bounds, to: viewer.view)
            }
            if !visible { NSLog("LIBRARYVIDEO transport hover timed out, mouse buttons=%lu", NSEvent.pressedMouseButtons) }
        }
        let file = fixtures.appendingPathComponent("independent-video.mp4").resolvingSymlinksInPath()
        guard RawPairSelfTest.contains(file, in: fixtures), FileManager.default.fileExists(atPath: file.path),
              let poster = Video.poster(file, maxPixel: 192) else {
            check(false, "a dedicated, decodable independent-video.mp4 fixture is required")
            return failures
        }
        func snapshot(_ name: String, in window: NSWindow) throws {
            guard CommandLine.arguments.contains("--capture-transport") else { return }
            window.displayIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { check(false, "window capture failed"); return }
            try png.write(to: fixtures.appendingPathComponent("transport-\(name).png"))
        }
        let transportHost = ViewerWindowController()
        transportHost.showWindow(nil)
        do {
            guard let transportWindow = transportHost.window else { return 1 }
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(transportWindow) {
                let dir = fixtures.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                let first = dir.appendingPathComponent("a.mp4"), second = dir.appendingPathComponent("b.mp4")
                try FileManager.default.copyItem(at: file, to: first)
                try FileManager.default.copyItem(at: file, to: second)
                transportHost.open(first)
                guard let folder = transportHost.contentViewController as? ViewerViewController,
                      wait({ folder.video.isActive }), let player = folder.video.debugPlayer else {
                    check(false, "opening the folder fixture attaches its player"); return
                }
                @MainActor func frame(_ view: NSView) -> NSRect {
                    view.window?.contentView?.layoutSubtreeIfNeeded()
                    return view.convert(view.bounds, to: nil)
                }
                @MainActor func clickable(_ control: NSControl) -> Bool {
                    guard let root = control.window?.contentView, !control.isHiddenOrHasHiddenAncestor, control.isEnabled else { return false }
                    let rect = control.convert(control.bounds, to: root)
                    let point = root.convert(NSPoint(x: rect.midX, y: rect.midY), to: root.superview)
                    return root.hitTest(point)?.isDescendant(of: control) == true
                }
                @MainActor func clickThumbnail(_ strip: FilmstripView, at index: Int) -> Bool {
                    let list = strip.collectionView
                    guard let cell = list.item(at: IndexPath(item: index, section: 0))?.view,
                          let root = transportWindow.contentView else { return false }
                    let point = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
                    guard root.hitTest(root.superview?.convert(point, from: nil) ?? point)?.isDescendant(of: list) == true else { return false }
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                            windowNumber: transportWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return false }
                        if type == .leftMouseDown { list.mouseDown(with: event) } else { list.mouseUp(with: event) }
                    }
                    return true
                }
                @MainActor func clickPlay(_ bar: VideoBar) -> Bool {
                    guard let button = find(NSButton.self, in: bar, where: { $0.toolTip == L10n.t("video.playTip", "播放 / 暂停（回车）") }),
                          clickable(button) else { return false }
                    return button.sendAction(button.action, to: button.target)
                }
                folder.setControlsVisible(true)
                folder.cancelControlsHide()
                check(wait { (folder.imageView.debugOverlayLayer as? AVPlayerLayer)?.isReadyForDisplay == true },
                      "folder video presents its paused first frame")
                guard let folderPosition = find(NSSlider.self, in: folder.video.bar, where: { $0.identifier?.rawValue == "video.position" }),
                      let folderTime = find(NSTextField.self, in: folder.video.bar, where: { $0.stringValue.contains(" / ") }) else {
                    check(false, "folder position slider or time label is missing"); return
                }
                let readyToSeek = wait { player.rate == 0 && folderTime.stringValue == "0:00 / 0:08" && folderPosition.isEnabled }
                check(readyToSeek, "folder transport shows duration and enables seeking before playback (label: \(folderTime.stringValue), item duration: \(player.currentItem?.duration.seconds ?? .nan))")
                try snapshot("folder-before-play", in: transportWindow)
                folderPosition.doubleValue = 0.5
                check(folderPosition.isEnabled && folderPosition.sendAction(folderPosition.action, to: folderPosition.target)
                      && wait { abs(player.currentTime().seconds - 4) < 0.1 && folderTime.stringValue == "0:04 / 0:08" } && player.rate == 0,
                      "folder transport seeks on the first paused frame without starting playback")
                folderPosition.doubleValue = 0
                _ = folderPosition.sendAction(folderPosition.action, to: folderPosition.target)
                check(wait { player.currentTime().seconds == 0 }, "folder transport seeks back to the first frame before playback")
                for hidden in [false, true] {
                    if folder.filmstrip.isHidden != hidden { folder.toggleFilmstrip(nil) }
                    folder.setControlsVisible(true)
                    folder.cancelControlsHide()
                    let stripFrame = frame(folder.filmstrip), barFrame = frame(folder.video.bar)
                    @MainActor func stable() -> Bool {
                        folder.filmstrip.isHidden == hidden && frame(folder.filmstrip) == stripFrame && frame(folder.video.bar) == barFrame
                    }
                    check(clickPlay(folder.video.bar) && wait { player.rate > 0 && player.currentTime().seconds > 0.1 }, "folder Play advances the real AV clock")
                    check(stable(), "folder playback preserves strip visibility and strip/transport frames (hidden=\(hidden))")
                    check(clickPlay(folder.video.bar) && player.rate == 0 && stable(), "folder Pause retains the selected geometry")
                    player.seek(to: CMTime(seconds: 7.7, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    check(clickPlay(folder.video.bar) && wait { player.rate == 0 && player.currentTime().seconds > 7.5 } && stable(), "folder end retains the selected geometry")
                }
                folder.toggleFilmstrip(nil)
                guard let folderVolume = find(NSSlider.self, in: folder.video.bar, where: { $0.identifier?.rawValue == "video.volume" }) else { check(false, "folder volume is missing"); return }
                folderVolume.doubleValue = 0.34
                _ = folderVolume.sendAction(folderVolume.action, to: folderVolume.target)
                check(!folderVolume.refusesFirstResponder && transportWindow.makeFirstResponder(folderVolume), "folder volume can take native keyboard focus")
                folder.setControlsVisible(false)
                check(wait { folder.video.bar.isHidden && transportWindow.firstResponder === folder.imageView }, "hiding the focused transport restores canvas focus")
                let area = folder.imageView.frame
                folder.pointerMoved(to: NSPoint(x: area.midX, y: area.minY + 4))
                check(wait { clickable(folderVolume) }, "approaching the bottom edge reveals the folder transport again")
                _ = clickPlay(folder.video.bar)
                folder.view.layoutSubtreeIfNeeded()
                check(clickThumbnail(folder.filmstrip, at: 1), "folder thumbnail receives the click")
                check(wait { folder.video.url == second && folder.video.isActive } && !folder.filmstrip.isHidden, "folder strip selects another clip during playback")

                check(folder.video.debugPlayer.map { abs($0.volume - 0.34) < 0.001 } == true && abs(folderVolume.floatValue - 0.34) < 0.001, "folder volume survives a change of clip")
                let provider = VideoLibrary()
                transportHost.makeSystemLibrarySource = { provider }
                transportHost.openSystemPhotoLibrary(nil)
                guard let library = transportHost.contentViewController as? SystemPhotoLibraryViewController else { check(false, "Photos source opens"); return }
                let clip = LibraryImageItem(id: "transport", pixelSize: CGSize(width: 320, height: 180), modificationDate: nil, media: .video(duration: 8))
                let still = LibraryImageItem(id: "next", pixelSize: clip.pixelSize, modificationDate: nil)
                provider.loads.last?.finish([], Assets(items: [clip, still]))
                provider.mainRequest?.finish(.image(poster, final: true))
                check(find(VideoBar.self, in: library.view) == nil, "the Photos poster starts with its transport hidden")
                library.view.layoutSubtreeIfNeeded()
                library.moveBrowsePointer(to: CGPoint(x: library.view.bounds.maxX - 4, y: library.view.bounds.midY), buttons: 0)
                let paging = find(ToolbarButton.self, in: library.view, where: { $0.action == #selector(library.navigateForward(_:)) })
                check(paging?.isHiddenOrHasHiddenAncestor == false && paging?.isEnabled == true,
                      "Photos video poster can page to the next asset")
                ViewerViewController.toolbarMode = .never
                SettingsWindowController.notify(.toolbar)
                hoverTransport(in: library)
                guard let bar = find(VideoBar.self, in: library.view) else { check(false, "never mode reveals the Photos video transport at the bottom"); return }
                check(library.tools.search.isHiddenOrHasHiddenAncestor, "never mode reveals the transport without the Photos corner buttons")
                ViewerViewController.toolbarMode = .edges
                SettingsWindowController.notify(.toolbar)
                guard let scrub = find(NSSlider.self, in: bar, where: { $0.identifier?.rawValue == "video.position" }),
                      let volume = find(NSSlider.self, in: bar, where: { $0.identifier?.rawValue == "video.volume" }) else { check(false, "transport has position and volume sliders"); return }
                for hidden in [false, true] {
                    transportWindow.appearance = NSAppearance(named: hidden ? .aqua : .darkAqua)
                    transportWindow.setContentSize(hidden ? NSSize(width: 640, height: 420) : NSSize(width: 960, height: 640))
                    if library.strip.isHidden != hidden { library.toggleFilmstrip(nil) }
                    hoverTransport(in: library)
                    for thumb in provider.requests where thumb.size.width == FilmstripView.thumbPixel { thumb.finish(.image(poster, final: true)) }
                    let barFrame = frame(bar), stripFrame = frame(library.strip)
                    @MainActor func stable() -> Bool { !bar.isHidden && frame(bar) == barFrame && library.strip.isHidden == hidden && frame(library.strip) == stripFrame }
                    if !hidden {
                        try snapshot("poster", in: transportWindow)
                        scrub.doubleValue = 0.5
                        check(scrub.sendAction(scrub.action, to: scrub.target) && provider.videoRequests.isEmpty &&
                              find(NSTextField.self, in: bar, where: { $0.stringValue == "0:04 / 0:08" }) != nil,
                              "poster scrubbing sets the starting time without fetching video")
                    }
                    check(clickPlay(bar), "Photos Play is reachable from the poster or finished frame")
                    if let paging {
                        library.moveBrowsePointer(to: CGPoint(x: library.view.bounds.maxX - 4, y: library.view.bounds.midY), buttons: 0)
                        _ = paging.sendAction(paging.action, to: paging.target)
                        check(paging.isHiddenOrHasHiddenAncestor && !paging.isEnabled && library.displayedAsset?.id == clip.id,
                              "video preparation and playback disable browse paging controls")
                    }
                    if find(AVPlayerView.self, in: library.view) == nil {
                        guard let request = provider.videoRequests.last, !request.network else { check(false, "poster Play requests local video"); return }
                        request.finish(.item(AVPlayerItem(url: file)))
                    }
                    guard let playerView = find(AVPlayerView.self, in: library.view), let playing = playerView.player else {
                        check(false, "Photos player attaches"); return
                    }
                    SystemPhotoLibrarySelfTest.hoverBar(.top, in: library)
                    let title = frame(library.titleBar)
                    let blankTitle = NSPoint(x: title.midX, y: title.midY)
                    check(clickable(library.tools.info) && clickable(library.tools.search)
                          && frame(playerView).maxY == frame(library.view).maxY
                          && library.view.superview?.hitTest(blankTitle) === library.canvas,
                          "the player extends under the clickable tools and passes blank title drags to the canvas")
                    hoverTransport(in: library)
                    let start = hidden ? 0.0 : 4.0
                    check(wait { playing.timeControlStatus == .playing && (start + 0.15 ..< start + 2).contains(playing.currentTime().seconds) } && stable(), "Photos AV clock advances from the selected position with unchanged geometry")
                    if !hidden { try snapshot("playing", in: transportWindow) }
                    check(clickPlay(bar) && playing.rate == 0 && stable(), "Photos pause stays clickable and preserves geometry")
                    volume.doubleValue = 0.35
                    check(clickable(volume) && volume.sendAction(volume.action, to: volume.target) && abs(playing.volume - 0.35) < 0.001, "Photos volume reaches AVPlayer")
                    scrub.doubleValue = 0.96
                    check(clickable(scrub) && scrub.sendAction(scrub.action, to: scrub.target) && wait { playing.currentTime().seconds > 7.5 }, "Photos scrubber seeks the paused AVPlayer")
                    check(clickPlay(bar) && wait { playing.rate == 0 && playing.currentTime().seconds >= 7.99 } && stable(), "Photos end keeps its transport clickable and stationary")
                    let playIcon = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
                    check(wait {
                        find(NSButton.self, in: bar) { $0.identifier?.rawValue == "video.play" }?.image?.tiffRepresentation == playIcon?.tiffRepresentation &&
                        find(NSTextField.self, in: bar) { $0.stringValue == "0:08 / 0:08" } != nil
                    }, "the finished transport displays Play and the final timestamp")
                }
                check(transportWindow.makeFirstResponder(volume), "the Photos volume slider takes focus")
                library.exitBrowsePointer()
                check(wait { bar.isHidden && transportWindow.firstResponder === library.canvas },
                      "leaving the transport hides it and restores Photos canvas focus")
                library.toggleFilmstrip(nil)
                hoverTransport(in: library)
                let replay = find(AVPlayerView.self, in: library.view)?.player
                check(clickPlay(bar) && wait {
                    guard let replay else { return false }
                    return replay.timeControlStatus == .playing && (0.01 ..< 2).contains(replay.currentTime().seconds)
                }, "the finished clip can replay from the transport")
                library.view.layoutSubtreeIfNeeded()
                check(clickThumbnail(library.strip, at: 1), "Photos thumbnail receives the click")
                check(library.displayedAsset == still && find(VideoBar.self, in: library.view) == nil && find(AVPlayerView.self, in: library.view) == nil, "Photos strip navigation releases the player and video controls")
            }
        } catch { check(false, "transport window fixture failed: \(error)") }
        transportHost.close()
        let source = VideoLibrary()
        let suite = "epicz.library.media-test.\(UUID())"
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let details = SystemPhotoLibraryToolsSelfTest.Details()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: details, preferences: preferences)
        let host = ViewerWindowController()
        let other = ViewerWindowController()
        guard let window = host.window, let folderWindow = other.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        window.setContentSize(NSSize(width: 640, height: 420))
        defer { viewer.stop(); host.close(); other.close() }
        let root = viewer.view
        guard let canvas = find(ZoomableImageView.self, in: root),
              let popup = find(NSPopUpButton.self, in: root) else { return 1 }
        let size = CGSize(width: poster.width, height: poster.height)
        let still = LibraryImageItem(id: "still", pixelSize: size, modificationDate: nil)
        let live = LibraryImageItem(id: "live", pixelSize: size, modificationDate: nil, isLivePhoto: true)
        let clip = LibraryImageItem(id: "clip", pixelSize: size, modificationDate: nil, media: .video(duration: 8))
        let revised = LibraryImageItem(id: clip.id, pixelSize: size, modificationDate: Date(), media: clip.media)
        let all = Assets(items: [still, live, clip])
        let albums = [LibraryAlbum(id: "video-album", title: "Fixture Album")]
        let playAction = NSSelectorFromString("toggleVideoPlayback:")
        let mainMenu = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        let playCommand = mainMenu.first { $0.action == playAction }
        let liveCommand = NSMenuItem(title: "", action: #selector(viewer.playLivePhoto(_:)), keyEquivalent: "")
        let share = NSMenuItem(title: "", action: #selector(viewer.shareCurrent(_:)), keyEquivalent: "")
        let info = NSMenuItem(title: "", action: #selector(viewer.toggleInfoPanel(_:)), keyEquivalent: "")
        let pair = NSMenuItem(title: "", action: #selector(viewer.switchRawJPEGMember(_:)), keyEquivalent: "")
        let originals = NSMenuItem(title: "", action: #selector(viewer.exportOriginalResources(_:)), keyEquivalent: "")
        let zoom = NSMenuItem(title: "", action: #selector(viewer.zoomActual(_:)), keyEquivalent: "")
        func button(_ key: String) -> NSButton? {
            find(NSButton.self, in: root) { $0.identifier?.rawValue == key }
        }
        func click(_ button: NSButton) -> Bool {
            root.layoutSubtreeIfNeeded()
            let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            guard root.hitTest(root.superview?.convert(point, from: nil) ?? point) === button,
                  let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 1,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                  let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 1.1,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else { return false }
            // Older AppKit tracking loops consume mouse-up during mouse-down. Newer SDKs
            // return to the window's event loop for mouse-up before dispatching the action.
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(down)
            if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
                window.sendEvent(release)
            }
            return true
        }
        func shows(_ text: String) -> Bool { find(NSTextField.self, in: root) { $0.stringValue == text } != nil }
        func player() -> AVPlayerView? { find(AVPlayerView.self, in: root) }
        func keyEvent(_ combo: KeyCombo, repeated: Bool = false) -> NSEvent? {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers,
                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: combo.chars, charactersIgnoringModifiers: combo.chars,
                             isARepeat: repeated, keyCode: combo.keyCode)
        }
        func press(_ keyCode: UInt16, _ characters: String, repeated: Bool = false) {
            if let event = keyEvent(KeyCombo(keyCode: keyCode, chars: characters), repeated: repeated) { window.sendEvent(event) }
        }
        func latestPoster() -> FakeLibrary.Request? {
            source.requests.last { $0.asset == clip.id && $0.size.width != FilmstripView.thumbPixel }
        }
        func wheel(_ view: NSView, forward: Bool) {
            let down = forward != ZoomableImageView.wheelNavInverted
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                   wheel1: down ? -1 : 1, wheel2: 0, wheel3: 0) else { check(false, "cannot create a scroll event"); return }
            cg.flags = [] // A physical Command key would turn this synthetic paging event into zoom.
            guard let event = NSEvent(cgEvent: cg) else { check(false, "cannot bridge scroll event"); return }
            view.scrollWheel(with: event)
        }

        source.loads.last?.finish(albums, all)
        check(viewer.canStartSlideshow, "stills and Live Photos can be played together in a slideshow")
        source.changed?()
        source.loads.last?.finish(albums, Assets(items: [still, clip]))
        check(!viewer.canStartSlideshow, "a refreshed album with one photo and a clip disables slideshow")
        let leadingClips = (0..<10_000).map {
            LibraryImageItem(id: "clip-\($0)", pixelSize: size, modificationDate: nil, media: clip.media)
        }
        let photosAfterVideos = Assets(items: leadingClips + [still, live])
        source.changed?()
        source.loads.last?.finish(albums, photosAfterVideos)
        check(viewer.displayedAsset == still && viewer.canStartSlideshow && photosAfterVideos.reads < 100,
              "a long video prefix does not delay slideshow eligibility for two adjacent photos (reads=\(photosAfterVideos.reads))")
        source.changed?()
        source.loads.last?.finish(albums, all)
        check(viewer.canStartSlideshow, "slideshow becomes available when another photo returns to the album")
        source.mainRequest?.finish(.image(poster, final: true))
        check(viewer.validateMenuItem(share) && viewer.validateMenuItem(originals) && viewer.validateMenuItem(zoom),
              "a still keeps its existing share, original export and zoom actions")
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                window.makeFirstResponder(canvas)
                viewer.select(2, modifiers: .command)
                viewer.select(1, modifiers: .command)
                let export = NSMenuItem(title: "", action: #selector(viewer.exportAs(_:)), keyEquivalent: "")
                let compare = NSMenuItem(title: "", action: #selector(viewer.toggleCompare(_:)), keyEquivalent: "")
                let compareFour = NSMenuItem(title: "", action: #selector(viewer.toggleCompare4(_:)), keyEquivalent: "")
                check(viewer.displayedAsset == live && viewer.orderedSelectionIDs == [still.id, live.id, clip.id],
                      "the mixed selection keeps a still rendition on the canvas")
                check(!viewer.validateMenuItem(export) && !viewer.validateMenuItem(share) && !viewer.validateMenuItem(compareFour),
                      "a video anywhere in the selection blocks photo batch export, sharing and four-photo comparison")
                check(!viewer.validateMenuItem(compare), "two-photo comparison rejects a selection with a video beyond its leading pair")
                viewer.toggleCompare(nil)
                check(viewer.comparison == nil, "direct comparison dispatch also rejects the mixed selection")
                viewer.endComparison(resume: true)
                viewer.select(0)
            }
        } catch { check(false, "could not activate the mixed-selection fixture") }
        viewer.toggleInfoPanel(nil)
        let stillInfo = details.info.count
        let focusBeforeVideo = details.focus.count
        wheel(canvas, forward: true)
        check(viewer.validateMenuItem(liveCommand), "the Live Photo retains the motion command")
        root.layoutSubtreeIfNeeded()
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        check(button("photoLibrary.browse.edit")?.isEnabled == false, "a Live Photo does not open the still-only editor")
        viewer.playLivePhoto(liveCommand)
        let liveRequest = source.liveRequests.last
        let liveStill = source.mainRequest
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.075))
        wheel(canvas, forward: true)
        check(viewer.displayedAsset == clip && liveRequest.map { source.cancelled.contains($0.token) } == true,
              "wheel paging from Live Photo to video cancels live motion")
        liveRequest?.finish(.cloud)
        liveStill?.finish(.image(poster, final: false))
        check(canvas.currentImage == nil, "a late Live Photo still cannot replace the video poster")
        check(!viewer.validateMenuItem(liveCommand) && !viewer.validateMenuItem(share) && !viewer.validateMenuItem(pair) &&
              !viewer.validateMenuItem(originals) && !viewer.validateMenuItem(zoom) && button("photoLibrary.browse.edit") == nil,
              "a video disables Live Photo controls and still-only edit, pair, share, original export and zoom")
        check(viewer.validateMenuItem(info), "a video supports basic information")
        check(details.info.count == stillInfo + 2 && details.info.last?.item == clip && details.focus.count == focusBeforeVideo &&
              source.requests.filter { $0.asset == clip.id }.allSatisfy { $0.size != PHImageManagerMaximumSize && !$0.network },
              "navigating to a video with Info open reads metadata and a bounded poster without requesting still pixels")
        check(details.info.last?.item == clip, "opening video Info requests the displayed video revision")
        var tallDetails = LibraryPhotoDetails(filename: "fixture.mp4", pixelSize: size, captureDate: Date(), modificationDate: Date())
        tallDetails.title = "Fixture"
        tallDetails.camera = "Fixture Camera"
        tallDetails.addedDate = Date()
        tallDetails.shootingParams = "1/125, f/8, ISO 200"
        tallDetails.caption = String(repeating: "Tall fixture caption. ", count: 80)
        details.info.last?.finish(tallDetails)
        hoverTransport(in: viewer)
        root.layoutSubtreeIfNeeded()
        if let panel = find(InfoPanelView.self, in: root), let bar = find(VideoBar.self, in: root),
           let volume = find(NSSlider.self, in: bar, where: { $0.identifier?.rawValue == "video.volume" }) {
            let point = volume.convert(NSPoint(x: volume.bounds.midX, y: volume.bounds.midY), to: root.superview)
            check(!panel.frame.intersects(bar.frame) && root.hitTest(point)?.isDescendant(of: volume) == true,
                  "tall Info clears the transport and the volume slider receives hits at minimum window size")
        } else { check(false, "Info and volume are available together") }
        check(find(InfoPanelView.self, in: root) != nil && shows(L10n.t("ui.videoInfoTitle", "视频信息")) &&
              shows("fixture.mp4") && shows(Video.timeText(8)), "video Info keeps the filename, duration and video title")
        viewer.toggleInfoPanel(nil)
        check(source.videoRequests.isEmpty && latestPoster().map { !$0.network && $0.size.width < 2000 } == true,
              "a selected video requests a bounded local poster and waits for Play")
        source.staleAssetIDs.insert(clip.id)
        latestPoster()?.finish(.image(poster, final: true))
        check(canvas.debugImage == nil, "a video poster cannot paint after its asset becomes inaccessible before the observer")
        source.staleAssetIDs.removeAll()
        var stalePoster: ((Bool) -> Void)?
        let obsolete = DispatchWorkItem {}
        source.galleryValidator = { _, reply in stalePoster = reply; return obsolete }
        latestPoster()?.finish(.image(poster, final: true))
        source.galleryValidator = nil
        source.staleAssetIDs.insert(clip.id)
        latestPoster()?.finish(.image(poster, final: true))
        stalePoster?(true)
        check(obsolete.isCancelled && canvas.debugImage == nil, "a superseded poster validation cannot publish late pixels")
        source.staleAssetIDs.removeAll()
        check(source.requests.filter { $0.asset == clip.id }.allSatisfy { !$0.network }, "neither a poster nor a filmstrip starts a video download")
        check(canvas.menu?.items.count == 1 && canvas.menu?.items.first.map { LibraryContextTarget.command(playAction, in: $0) } == true, "video context offers only playback")
        check(playCommand != nil && button("video.play") != nil, "video exposes matching menu and transport playback actions")
        guard let playCommand else { return failures }

        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                window.makeFirstResponder(canvas)
                var validatePreview: ((Bool) -> Void)?
                source.galleryValidator = { _, reply in validatePreview = reply; return DispatchWorkItem {} }
                latestPoster()?.finish(.image(poster, final: false))
                latestPoster()?.finish(.cloud)
                check(canvas.debugImage == nil, "cloud poster waits for asset validation")
                validatePreview?(true)
                source.galleryValidator = nil
                check(canvas.debugImage != nil, "cloud-only video keeps its verified local preview")
                let stillOnly = [#selector(viewer.copyImage(_:)), #selector(viewer.copyAllText(_:)),
                                 #selector(viewer.toggleHistogram(_:)), #selector(viewer.toggleLUTPanel(_:)),
                                 #selector(viewer.exportAs(_:)), #selector(viewer.revealInFinder(_:)),
                                 #selector(viewer.toggleBeforeAfter(_:)), #selector(viewer.toggleSlideshow(_:))]
                check(stillOnly.allSatisfy { !viewer.validateMenuItem(NSMenuItem(title: "", action: $0, keyEquivalent: "")) },
                      "a visible video poster cannot enable photo inspection, copy, export, handoff, comparison or slideshow")
                viewer.toggleSlideshow(nil)
                check(!viewer.slideshow.active && !viewer.beginPeek(), "a video poster cannot start photo presentation directly")
                viewer.stopSlideshow()
                viewer.select(0)
                viewer.select(2, modifiers: .command)
                viewer.navigateBackward(nil)
                check(viewer.orderedSelectionIDs == [still.id, clip.id] && !viewer.validateMenuItem(share),
                      "the entire ordered selection is checked for photo-only batch sharing")
                viewer.selectAll(nil)
                let compareFour = NSMenuItem(title: "", action: #selector(viewer.toggleCompare4(_:)), keyEquivalent: "")
                check(!viewer.validateMenuItem(compareFour), "Compare Four validates every candidate including later videos")
                viewer.select(0)
                source.mainRequest?.finish(.image(poster, final: true))
                if let peek = Shortcuts.combo(for: .peek), let event = keyEvent(peek) { canvas.keyDown(with: event) }
                check(viewer.isPeeking, "the still enters temporary preview")
                viewer.navigateForward(nil)
                viewer.navigateForward(nil)
                check(!viewer.isPeeking && viewer.displayedAsset == clip && viewer.orderedSelectionIDs == [clip.id],
                      "paging from preview to a video restores the window and keeps video selection")
                viewer.select(0)
                viewer.select(2, modifiers: .command)
                viewer.navigateBackward(nil)
                if let strip = find(FilmstripView.self, in: root),
                   let command = strip.collectionView.onContextMenu?(2)?.items.first,
                   viewer.validateMenuItem(command) {
                    check(viewer.displayedAsset == still && viewer.contextAsset == clip,
                          "right-clicking a selected clip leaves the displayed still and ordered selection intact")
                    viewer.performLibraryContextCommand(command)
                    check(viewer.displayedAsset == clip && viewer.orderedSelectionIDs == [still.id, clip.id] &&
                          source.videoRequests.last?.item == clip,
                          "explicit context Play publishes only the pressed clip and retains the selection")
                    viewer.toggleVideoPlayback(nil)
                } else { check(false, "a different selected video has a valid playback command") }
                viewer.select(2)
                @MainActor func play() -> Bool { NSApp.sendAction(playAction, to: playCommand.target, from: playCommand) }
                hoverTransport(in: viewer)
                guard let transport = find(VideoBar.self, in: root), let primary = button("video.play") else { check(false, "poster transport is missing"); return }
                root.layoutSubtreeIfNeeded()
                let posterFrame = transport.convert(transport.bounds, to: root)
                let stripFrame = viewer.strip.frame
                let videoRequests = source.videoRequests.count
                viewer.showPhotoReview(nil)
                root.layoutSubtreeIfNeeded()
                if let review = viewer.reviewView, let cleanupWindow = review.window {
                    check(cleanupWindow !== root.window && cleanupWindow.isVisible &&
                          transport.convert(transport.bounds, to: root) == posterFrame && viewer.strip.frame == stripFrame,
                          "cleanup opens separately without displacing the video controls")
                    review.finish(nil)
                    window.makeKeyAndOrderFront(nil)
                    check(viewer.reviewView == nil && source.videoRequests.count == videoRequests,
                          "opening cleanup on a video never requests playback")
                } else { check(false, "Cleanup opens on the selected video") }
                let cancel = L10n.t("alert.cancel", "取消")
                @MainActor func checkStatus(_ title: String, _ text: String) {
                    root.layoutSubtreeIfNeeded()
                    let action = find(NSButton.self, in: root) { $0.title == title && $0.isEnabled }
                    let label = find(NSTextField.self, in: root) { $0.stringValue == text }
                    @MainActor func visibleCopies(_ view: NSView) -> Int {
                        guard !view.isHidden else { return 0 }
                        let match = (view as? NSButton)?.title == title || (view as? NSTextField)?.stringValue == text
                        return (match ? 1 : 0) + view.subviews.reduce(0) { $0 + visibleCopies($1) }
                    }
                    check(action === primary && primary.accessibilityLabel() == title && visibleCopies(root) == 2,
                          "\(title) is the single transport action for \(text)")
                    check(label.map { $0.isDescendant(of: transport) && posterFrame.contains($0.convert($0.bounds, to: root)) } == true &&
                          action.map { posterFrame.contains($0.convert($0.bounds, to: root)) } == true &&
                          transport.convert(transport.bounds, to: root) == posterFrame && viewer.strip.frame == stripFrame,
                          "\(title) and \(text) stay in the poster transport frame")
                }
                check(!primary.refusesFirstResponder && primary.accessibilityLabel()?.isEmpty == false && window.makeFirstResponder(primary),
                      "the poster Play action can take keyboard focus and has an accessibility label")
                viewer.showLibraryPhotoSearch(nil)
                root.layoutSubtreeIfNeeded()
                check(window.firstResponder is NSText && !viewer.validateMenuItem(playCommand), "search owns typing before clicking the transport")
                let initialVideoCount = source.videoRequests.count
                check(click(primary) && source.videoRequests.count == initialVideoCount + 1 && !(window.firstResponder is NSText),
                      "the first mouse click leaves search and starts local preparation")
                viewer.showLibraryPhotoSearch(nil)
                check(window.firstResponder is NSText, "search can regain focus during preparation")
                checkStatus(cancel, L10n.t("photoLibrary.videoLoading", "正在准备视频…"))
                guard let local = source.videoRequests.last else { check(false, "menu requests local video"); return }
                check(local.item == clip && !local.network, "menu requests the selected video revision locally")
                local.finish(.cloud)
                check(source.videoRequests.count == initialVideoCount + 1, "cloud playback waits for explicit Download")
                let download = L10n.t("photoLibrary.download", "下载以查看")
                checkStatus(download, L10n.t("photoLibrary.videoCloud", "此视频储存在 iCloud 中。"))
                check(!viewer.validateMenuItem(playCommand), "search retains keyboard ownership while the cloud status is visible")
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    window.appearance = NSAppearance(named: appearance)
                    root.layoutSubtreeIfNeeded()
                    let action = find(NSButton.self, in: root) { $0.title == download }
                    check(action.map { root.bounds.contains($0.convert($0.bounds, to: root)) } == true,
                          "the cloud action fits a 640 × 420 window in \(appearance.rawValue)")
                }
                check(primary.accessibilityPerformPress() && wait { source.videoRequests.last?.network == true }, "the accessible Download action works with search focused")
                viewer.searchController.close()
                viewer.focusCanvas()
                guard let cloud = source.videoRequests.last else { return }
                cloud.progress(0.42)
                check(cloud.network && cloud.token != local.token && shows(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 42)),
                      "user-initiated download reports progress for the selected video")
                checkStatus(cancel, L10n.f("photoLibrary.downloading", "正在下载… %d%%", 42))
                try snapshot("download", in: window)
                viewer.exitBrowsePointer()
                // Let the bottom zone expire, including its fade, while the request is still pending.
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
                cloud.progress(0.999)
                cloud.progress(0.5)
                cloud.progress(1)
                check(shows(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 99)),
                      "download progress stays visible after pointer exit, stays below completion and never moves backward")
                cloud.finish(.failure)
                let connectionHint = L10n.t("clip.err.network", "下载没有完成，请检查网络后重试")
                checkStatus(L10n.t("photoLibrary.retry", "重试"), connectionHint)
                if let label = find(NSTextField.self, in: root, where: { $0.stringValue == connectionHint }),
                   let cell = label.cell?.copy() as? NSCell {
                    cell.stringValue = "Der Download wurde nicht abgeschlossen. Prüfe die Internetverbindung und versuche es erneut."
                    let needed = cell.cellSize(forBounds: label.bounds)
                    check(cell.wraps && needed.height <= transport.bounds.height && needed.width <= label.bounds.width,
                          "the connection hint has room to wrap inside the fixed video transport")
                } else { check(false, "the connection hint is visible") }
                check(primary.title == L10n.t("photoLibrary.retry", "重试") && click(primary),
                      "a failed cloud download can retry by mouse after pointer exit")
                guard let retry = source.videoRequests.last else { return }
                check(retry.network && retry.token != cloud.token, "Retry keeps the explicit cloud intent")
                cloud.progress(0.99)
                check(shows(L10n.f("photoLibrary.downloading", "正在下载… %d%%", 0)), "late progress from the failed request cannot replace retry progress")
                check(window.makeFirstResponder(primary), "the retry's Cancel action takes keyboard focus")
                press(36, "\r")
                check(source.cancelled.contains(retry.token) && primary.title.isEmpty &&
                      primary.accessibilityLabel() == L10n.t("video.playTip", "播放 / 暂停（回车）") &&
                      transport.convert(transport.bounds, to: root) == posterFrame,
                      "focused Return cancels preparation and restores Play in place")
                check(transport.isHidden && window.firstResponder === canvas,
                      "cancel returns the poster transport to edge visibility and restores canvas focus")
                retry.finish(.item(AVPlayerItem(url: file)))
                check(player() == nil, "an item delivered after cancellation cannot play")

                viewer.moveBrowsePointer(to: canvas.convert(NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY), to: root), buttons: 0)
                check(transport.isHidden, "the ordinary poster transport stays hidden at the center of the canvas")
                let count = source.videoRequests.count
                press(36, "\r")
                press(36, "\r", repeated: true)
                check(source.videoRequests.count == count + 1 && source.videoRequests.last?.network == false,
                      "canvas Return starts local preparation once when held")
                checkStatus(cancel, L10n.t("photoLibrary.videoLoading", "正在准备视频…"))
                source.videoRequests.last?.finish(.cloud)
                checkStatus(download, L10n.t("photoLibrary.videoCloud", "此视频储存在 iCloud 中。"))
                check(window.firstResponder === canvas && source.videoRequests.count == count + 1,
                      "cloud status appears without moving focus or requesting network access")
                check(!transport.isHidden && window.makeFirstResponder(primary), "the visible Download action accepts keyboard focus")
                press(36, "\r")
                check(source.videoRequests.count == count + 2 && source.videoRequests.last?.network == true,
                      "focused Return explicitly starts the cloud download")
                let item = AVPlayerItem(url: file)
                viewer.showLibraryPhotoSearch(nil)
                check(window.firstResponder is NSText, "editing search does not invalidate an active video download")
                source.videoRequests.last?.finish(.item(item))
                check(transport.isHidden, "playing video returns to pointer-driven transport visibility")
                viewer.searchController.close()
                viewer.focusCanvas()
                check(player()?.player?.currentItem === item && player()?.frame == canvas.frame,
                      "the exact provider item is attached to a native player within the canvas")
                hoverTransport(in: viewer)
                check(!transport.isHidden && primary.title.isEmpty, "the bottom zone reveals ordinary playback controls after download")
                check(wait { (player()?.player?.currentTime().seconds ?? 0) > 0.1 }, "the dedicated independent video advances during playback")
                let savedDocking = UserDefaults.standard.object(forKey: "infoPanelDocked")
                let originalSize = root.bounds.size
                ViewerViewController.infoPanelDocked = true
                let activePlayer = player()?.player
                window.setContentSize(NSSize(width: 680, height: originalSize.height))
                viewer.toggleInfoPanel(nil)
                root.layoutSubtreeIfNeeded()
                if let panel = find(InfoPanelView.self, in: root),
                   let volume = find(NSSlider.self, in: transport, where: { $0.identifier?.rawValue == "video.volume" }) {
                    // Floating search may still be finishing its close animation.
                    check(wait { panel.docked }, "Info docks once floating search has closed")
                    hoverTransport(in: viewer)
                    root.layoutSubtreeIfNeeded()
                    let point = volume.convert(NSPoint(x: volume.bounds.midX, y: volume.bounds.midY), to: root.superview)
                    check(abs(root.bounds.width - 680) < 1 && !panel.frame.intersects(transport.frame)
                          && root.hitTest(point)?.isDescendant(of: volume) == true,
                          "docked Info clears the wider video transport and its volume slider (window \(root.bounds.width), panel \(panel.frame), transport \(transport.frame))")
                    check(activePlayer != nil && player()?.player === activePlayer && player()?.frame == canvas.frame,
                          "opening docked Info resizes the same playing view with the canvas")
                } else { check(false, "missing docked Info or active video transport") }
                viewer.toggleInfoPanel(nil)
                window.setContentSize(originalSize)
                UserDefaults.standard.set(savedDocking, forKey: "infoPanelDocked")
                root.layoutSubtreeIfNeeded()
                if let player = player(), window.makeFirstResponder(player), let event = keyEvent(KeyCombo(keyCode: 17, chars: "t")),
                   let strip = find(FilmstripView.self, in: root) {
                    NSApp.sendEvent(event)
                    check(strip.isHidden, "the filmstrip shortcut works while the native player has focus")
                    NSApp.sendEvent(event)
                    check(!strip.isHidden, "the same shortcut restores the filmstrip from player focus")
                } else { check(false, "the AppKit self-test cannot focus native playback for shortcut dispatch") }
                window.makeFirstResponder(canvas)
                let playing = player()?.player
                press(36, "\r")
                check(playing?.timeControlStatus == .paused && player()?.player === playing, "Return pauses the current player")
                if let volume = find(NSSlider.self, in: transport, where: { $0.identifier?.rawValue == "video.volume" }),
                   let scrubber = find(NSSlider.self, in: transport, where: { $0.identifier?.rawValue == "video.position" }),
                   let mute = find(NSButton.self, in: transport, where: { $0.toolTip == L10n.t("video.muteTip", "静音") }), let playing {
                    let originalVolume = playing.volume
                    check(window.makeFirstResponder(volume) && window.firstResponder === volume, "the volume slider receives keyboard focus")
                    press(123, "\u{F702}")
                    check(playing.volume < originalVolume, "the focused volume slider changes AVPlayer with an arrow key")
                    let originalTime = playing.currentTime().seconds
                    check(window.makeFirstResponder(scrubber) && window.firstResponder === scrubber, "the position slider receives keyboard focus")
                    press(124, "\u{F703}")
                    check(wait { playing.currentTime().seconds > originalTime + 0.01 }, "the focused scrubber seeks with an arrow key")
                    check(!mute.refusesFirstResponder && window.makeFirstResponder(mute) && window.firstResponder === mute, "mute is reachable with keyboard focus")
                    let wasMuted = playing.isMuted
                    press(49, " ")
                    check(playing.isMuted != wasMuted, "Space activates the focused mute button")
                    viewer.focusCanvas()
                } else { check(false, "keyboard transport controls are present") }
                check(play(), "menu resumes the existing player")
                if let playing, playing.currentItem?.duration.seconds.isFinite == true {
                    playing.seek(to: CMTime(seconds: 7.8, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    check(wait { playing.currentTime().seconds > 7.5 && playing.timeControlStatus == .paused }, "video reaches its end")
                    check(play() && wait { playing.currentTime().seconds < 2 && playing.timeControlStatus == .playing },
                          "the playback command restarts the same item after it ends")
                } else { check(false, "native player does not expose the dedicated video's duration") }
                press(53, "\u{1B}")
                check(player() == nil && playing?.currentItem == nil && playing?.rate == 0, "Escape detaches the player and releases its item")
                for _ in 0..<4 {
                    check(play(), "video can play again after teardown")
                    weak var detachedPlayer: AVPlayer?
                    autoreleasepool {
                        source.videoRequests.last?.finish(.item(AVPlayerItem(url: file)))
                        guard let view = player() else { check(false, "wheel fixture needs a player"); return }
                        detachedPlayer = view.player
                        let oldPoster = latestPoster()
                        wheel(view, forward: false)
                        oldPoster?.finish(.image(poster, final: true))
                        check(viewer.displayedAsset == live && view.player == nil && detachedPlayer?.currentItem == nil
                              && player() == nil && canvas.currentImage == nil,
                              "wheel paging detaches the video and rejects its late poster")
                    }
                    check(wait { detachedPlayer == nil }, "the detached AVPlayer deallocates")
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.075))
                    wheel(canvas, forward: true)
                    check(viewer.displayedAsset == clip, "wheel paging returns to the video")
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.075))
                }
                source.immediateVideoResult = .item(AVPlayerItem(url: fixtures.appendingPathComponent("absent.mp4")))
                if let transport = button("video.play") {
                    check(transport.sendAction(transport.action, to: transport.target), "transport dispatches the same playback command")
                } else { check(false, "the video transport button is unavailable") }
                check(wait { player() == nil && shows(L10n.t("photoLibrary.videoFailure", "无法播放此视频。")) },
                      "a synchronously returned item that fails to decode releases the player and displays Retry")
                press(53, "\u{1B}")

                let oldBinding = Shortcuts.combo(for: .playVideo)
                defer { Shortcuts.set(oldBinding, for: .playVideo) }
                let binding = KeyCombo(keyCode: 5, mods: [.control, .option], chars: "g")
                Shortcuts.set(binding, for: .playVideo)
                if let menu = NSApp.mainMenu, let event = keyEvent(binding), let repeated = keyEvent(binding, repeated: true) {
                    let count = source.videoRequests.count
                    check(playCommand.keyEquivalent == "g" && playCommand.keyEquivalentModifierMask == binding.modifiers &&
                          menu.performKeyEquivalent(with: event), "the main menu binds and dispatches a modified custom shortcut")
                    _ = menu.performKeyEquivalent(with: repeated)
                    check(source.videoRequests.count == count + 1 && source.videoRequests.last.map { !source.cancelled.contains($0.token) } == true,
                          "the modified key repeat cannot cancel the video request")
                } else { check(false, "AppKit cannot construct the custom menu event") }
                let obsolete = source.videoRequests.last
                source.changed?()
                check(!viewer.validateMenuItem(playCommand) && !viewer.validateMenuItem(info) &&
                      obsolete.map { source.cancelled.contains($0.token) } == true,
                      "scope refresh cancels video work and disables Play and Info while the snapshot is unverified")
                source.loads.last?.finish(albums, Assets(items: [still, live, revised]))
                _ = play()
                obsolete?.finish(.item(AVPlayerItem(url: file)))
                check(source.videoRequests.last?.item == revised && player() == nil, "a revised asset ignores the previous revision's player item")
                let albumLoading = source.videoRequests.last
                popup.selectItem(at: 1)
                _ = popup.sendAction(popup.action, to: popup.target)
                check(source.loads.last?.album == "video-album" && albumLoading.map { source.cancelled.contains($0.token) } == true,
                      "album changes cancel player preparation")
                source.loads.last?.finish(albums, Assets(items: [clip, still, live]))
                _ = play()
                source.videoRequests.last?.finish(.item(AVPlayerItem(url: file)))
                let albumPlayer = player()?.player
                viewer.navigateForward(nil)
                check(player() == nil && albumPlayer?.currentItem == nil && source.mainRequest?.asset == still.id && viewer.validateMenuItem(share),
                      "video-to-still navigation releases playback and restores still tools")
                viewer.navigateForward(nil)
                check(viewer.validateMenuItem(liveCommand) && !viewer.validateMenuItem(playCommand), "video-to-Live navigation restores the Live Photo command")
                viewer.goFirst(nil)
                _ = play()
                let background = source.videoRequests.last
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                background?.finish(.item(AVPlayerItem(url: file)))
                check(background.map { source.cancelled.contains($0.token) } == true && player() == nil,
                      "resigning key cancels video and rejects late playback")
            }
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(folderWindow) {
                let count = source.videoRequests.count
                _ = NSApp.sendAction(playAction, to: playCommand.target, from: playCommand)
                check(!viewer.validateMenuItem(playCommand) && source.videoRequests.count == count, "a folder key window cannot target a background gallery")
            }
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                _ = NSApp.sendAction(playAction, to: playCommand.target, from: playCommand)
                source.videoRequests.last?.finish(.item(AVPlayerItem(url: file)))
                let active = player()?.player
                NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                check(active != nil && active?.currentItem == nil && player() == nil, "application deactivation stops active playback")
                _ = NSApp.sendAction(playAction, to: playCommand.target, from: playCommand)
                let removed = source.videoRequests.last
                source.changed?()
                let obsoletePoster = latestPoster()
                obsoletePoster?.finish(.image(poster, final: true))
                check(obsoletePoster.map { source.cancelled.contains($0.token) } == true && canvas.debugImage == nil,
                      "limited-scope validation cancels the poster and ignores late pixels")
                viewer.navigateForward(nil)
                viewer.goFirst(nil)
                check(latestPoster()?.token == obsoletePoster?.token && canvas.debugImage == nil,
                      "navigation cannot request a second poster from the unverified video snapshot")
                source.loads.last?.finish(albums, Assets(items: [still, live]))
                removed?.finish(.item(AVPlayerItem(url: file)))
                check(player() == nil && !viewer.validateMenuItem(playCommand), "a clip removed from limited access cannot play")
                source.changed?()
                source.loads.last?.finish(albums, Assets(items: [clip, still, live]))
                viewer.goFirst(nil)
                _ = NSApp.sendAction(playAction, to: playCommand.target, from: playCommand)
                source.permission = .denied
                source.videoRequests.last?.finish(.item(AVPlayerItem(url: file)))
                check(source.stops == 1 && player() == nil && canvas.debugImage == nil, "access loss clears the selection and cannot start playback")
            }
        } catch { check(false, "test window routing failed: \(error)") }
        return failures
    }
}
#endif
