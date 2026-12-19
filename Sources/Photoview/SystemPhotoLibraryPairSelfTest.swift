#if DEBUG
import AppKit
@preconcurrency import Photos
import UniformTypeIdentifiers

@MainActor
enum SystemPhotoLibraryPairSelfTest {
    private final class Resource: PHAssetResource, @unchecked Sendable {
        let owner: String, role: PHAssetResourceType, format: UTType
        let name: String?
        init(_ owner: String, _ role: PHAssetResourceType, _ format: UTType, name: String? = nil) {
            self.owner = owner; self.role = role; self.format = format; self.name = name; super.init()
        }
        override var assetLocalIdentifier: String { owner }
        override var type: PHAssetResourceType { role }
        override var originalFilename: String { name ?? "" }
        #if compiler(>=6.4)
        @available(macOS 27, *) override var filename: String? { name }
        #endif
        @available(macOS 26, *) override var contentType: UTType { format }
        override var uniformTypeIdentifier: String { format.identifier }
    }

    private final class Access: LibraryOriginalAccess, @unchecked Sendable {
        let item: LibraryImageItem, jpeg: Data, dng: Data?
        let raw = Resource("0", .photo, UTType("com.adobe.raw-image")!, name: "Field camera 014.DNG")
        let compressed = Resource("0", .alternatePhoto, .jpeg, name: "JPEG proof 73.JPG")
        let lock = NSLock()
        var resourcesForFirst: [Resource] = []
        var reads: [(UTType, Bool)] = [], cancellations = 0
        var pending: (@Sendable (Error?) -> Void)?
        var allowed = true, pause = true, cloud = true
        var holdNextJPEG = false
        var status: PHAuthorizationStatus { lock.withLock { allowed ? .limited : .denied } }
        init(_ item: LibraryImageItem, jpeg: Data, dng: Data?) {
            self.item = item; self.jpeg = jpeg; self.dng = dng
            resourcesForFirst = [compressed, Resource("0", .fullSizePhoto, .jpeg), raw]
        }
        func fetch(_ id: String) -> PHAsset? {
            OriginalFixtureAccess(item: .init(id: id, pixelSize: item.pixelSize, modificationDate: nil)).fetch(id)
        }
        func resources(_ asset: PHAsset) -> [PHAssetResource] {
            lock.withLock { asset.localIdentifier == "0" ? resourcesForFirst : [Resource("1", .photo, .jpeg)] }
        }
        func request(_ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
                     receive: @escaping @Sendable (Data) -> Void, finish: @escaping @Sendable (Error?) -> Void) -> Int32 {
            let type = (resource as! Resource).format, network = options.isNetworkAccessAllowed
            let shouldPause = lock.withLock {
                reads.append((type, network))
                if type == .jpeg && holdNextJPEG {
                    holdNextJPEG = false
                    pending = finish
                    return true
                }
                if type != .jpeg && network && pause { pending = finish; return true }
                return false
            }
            if shouldPause {
                receive(type == .jpeg ? jpeg : dng ?? jpeg)
                return 17
            }
            if type != .jpeg && !network && lock.withLock({ cloud }) {
                finish(NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkAccessRequired.rawValue))
            } else {
                receive(type == .jpeg ? jpeg : dng ?? jpeg); finish(nil)
            }
            return 17
        }
        func cancelResource(_ id: Int32) {
            let callback = lock.withLock { cancellations += 1; defer { pending = nil }; return pending }
            callback?(CancellationError())
        }
    }

    private final class PairLibrary: FakeLibrary {
        override func filename(for item: LibraryImageItem, completion: @escaping (String?) -> Void) {
            completion(item.id == "1" ? "unpaired-fixture.jpg" : "paired-fixture.jpg")
        }
    }

    static func run(in fixtures: URL) -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if !value { failures += 1; NSLog("LIBRARYPAIR FAIL %@", message) }
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 4)
            repeat {
                if condition() { return true }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            } while Date() < deadline
            return condition()
        }
        guard let image = CGContext(data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage() else { return 1 }
        let jpeg = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return 1 }
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { return 1 }
        // Optional dedicated 768 × 512 CFA DNG with EXIF orientation 6 in the isolated fixture directory.
        let fixture = fixtures.appendingPathComponent("pair.dng").resolvingSymlinksInPath()
        guard RawPairSelfTest.contains(fixture, in: fixtures) else { return 1 }
        let dng: Data?
        do { dng = try Data(contentsOf: fixture) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { dng = nil }
        catch { NSLog("LIBRARYPAIR cannot read DNG fixture: %@", error.localizedDescription); return 1 }
        let assets = FakeAssets(count: 2, liveIDs: ["0"]), source = PairLibrary()
        let access = Access(assets.item(at: 0), jpeg: jpeg as Data, dng: dng)
        source.pairAccess = access
        let suite = "epicz.library.media-test.\(UUID())"
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let details = SystemPhotoLibraryToolsSelfTest.Details()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: details, preferences: preferences)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        let canvas = viewer.view.subviews.flatMap(\.subviews).compactMap { $0 as? ZoomableImageView }.first!
        let strip = viewer.strip
        let action = #selector(ViewerViewController.switchRawJPEGMember(_:))
        let menu = NSMenuItem(title: "", action: action, keyEquivalent: "")
        func enabled() -> Bool { viewer.validateMenuItem(menu) }
        func toggle() { _ = NSApp.sendAction(action, to: viewer, from: menu) }
        func showsName(_ name: String) -> Bool {
            !viewer.filename.isHidden && viewer.filename.stringValue == name && viewer.filename.toolTip == name
        }
        func button(_ key: String) -> NSButton? {
            func visit(_ view: NSView) -> NSButton? {
                guard !view.isHidden else { return nil }
                if let button = view as? NSButton, button.title == L10n.t(key, key), button.isEnabled { return button }
                return view.subviews.lazy.compactMap(visit).first
            }
            return visit(viewer.view)
        }
        func press(_ key: String) -> Bool {
            guard let button = button(key) else { return false }
            return button.sendAction(button.action, to: button.target)
        }
        source.loads.last?.finish([], assets)
        check(wait(enabled) && source.mainRequest?.asset == "0" && access.lock.withLock { access.reads.isEmpty }, "current rendition without original downloads")
        check(canvas.menu?.items.contains { LibraryContextTarget.command(action, in: $0) } == true && strip.collectionView.onContextMenu?(0)?.items.contains { LibraryContextTarget.command(action, in: $0) } == true, "canvas and strip pair menus")
        source.mainRequest?.finish(.cloud)
        check(press("alert.cancel"), "pause saved rendition before comparing originals")
        viewer.toggleInfoPanel(nil)
        let share = NSMenuItem(title: "", action: #selector(viewer.shareCurrent(_:)), keyEquivalent: "")
        let liveAction = NSMenuItem(title: "", action: #selector(viewer.playLivePhoto(_:)), keyEquivalent: "")
        viewer.playLivePhoto(liveAction)
        let motion = source.liveRequests.last
        if let combo = Shortcuts.combo(for: .switchPair), let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: combo.chars, charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode) {
            window.makeFirstResponder(canvas); window.sendEvent(event)
        }
        check(wait { access.lock.withLock { access.reads.count == 2 && access.pending != nil } }, "keyboard requests local RAW then cloud")
        check(showsName("Field camera 014.DNG"), "title and tooltip identify the selected RAW resource")
        motion?.finish(.cloud)
        viewer.playLivePhoto(liveAction)
        check(motion.map { source.cancelled.contains($0.token) } == true && source.liveRequests.count == 1 &&
              !viewer.validateMenuItem(liveAction), "RAW alternate cancels motion and blocks new playback")
        check(press("alert.cancel") && wait { access.lock.withLock { access.cancellations == 1 } }, "cancel interrupts cloud transfer")
        toggle()
        check(wait { canvas.pixelSize.height == 48 }, "compressed photo remains available while RAW is paused")
        check(showsName("JPEG proof 73.JPG"), "title uses the JPEG member's distinct basename")
        toggle()
        check(wait { button("photoLibrary.download") != nil } && access.lock.withLock { access.pending == nil }, "returning to a paused RAW preserves its cancellation")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([], assets)
        check(wait(enabled), "scope refresh rediscovers the same pair")
        toggle()
        check(wait { button("photoLibrary.download") != nil } && access.lock.withLock { access.pending == nil }, "reactivation preserves canceled RAW for the same asset version")
        check(press("photoLibrary.download") && wait { access.lock.withLock { access.pending != nil } }, "resume targets same resource")
        let disconnected = access.lock.withLock {
            defer { access.pending = nil }
            return access.pending
        }
        disconnected?(NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.Code.networkError.rawValue))
        check(wait { button("photoLibrary.retry") != nil } && canvas.debugImage == nil,
              "interrupted RAW download offers Retry without displaying partial data")
        check(press("photoLibrary.retry") && wait { access.lock.withLock { access.pending != nil } } &&
              access.lock.withLock { access.reads.last?.0 != .jpeg && access.reads.last?.1 == true },
              "retry requests the same RAW over the network")
        toggle()
        check(wait { canvas.debugImage?.width == 24 && canvas.pixelSize.height == 48 }, "compressed alternate uses its own upright full size")
        check(access.lock.withLock { access.reads.last?.0 == .jpeg && access.reads.last?.1 == false && access.cancellations == 2 }, "switch cancels RAW and reads only local JPEG")
        check(!viewer.validateMenuItem(share), "resource viewing cannot share a different saved rendition")
        let focusCommand = NSMenuItem(title: "", action: #selector(viewer.toggleAFPoint(_:)), keyEquivalent: "")
        viewer.toggleAFPoint(nil)
        check(!viewer.validateMenuItem(focusCommand) && focusCommand.state == .off && details.focus.isEmpty,
              "the compressed alternate cannot use focus coordinates read for the saved rendition")
        canvas.zoom(toFitMultiple: 2)
        let compressedViewport = canvas.viewState
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "unpaired-fixture", mode: .text)
        var settledAnalysis = Set<Int32>()
        func searchShows(_ ids: [String]) -> Bool {
            wait {
                for request in source.requests where request.size.width == 1024 && settledAnalysis.insert(request.token).inserted {
                    request.finish(.cloud)
                }
                return viewer.debugVisibleIDs == ids
            }
        }
        check(searchShows(["1"]), "search switches from the compressed alternate to an independent asset")
        let readsBeforeRestore = access.lock.withLock { access.reads.count }
        viewer.searchController.close()
        source.changed?()
        source.loads.last?.finish([], assets)
        check(wait { viewer.displayedAsset?.id == "0" && canvas.debugImage?.width == 24 && canvas.viewState == compressedViewport } &&
              access.lock.withLock { access.reads.dropFirst(readsBeforeRestore).last?.0 == .jpeg },
              "clearing search restores the local compressed member and its viewport through a snapshot refresh")
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "unpaired-fixture", mode: .text)
        check(searchShows(["1"]), "the first search selects the independent photo")
        access.lock.withLock { access.holdNextJPEG = true }
        viewer.searchController.submit(query: "no-matching-fixture", mode: .text)
        check(searchShows([]), "the replacement search publishes while the alternate is still blank")
        access.lock.withLock { access.holdNextJPEG = false }
        viewer.searchController.close()
        check(wait { viewer.displayedAsset?.id == "0" && canvas.debugImage?.width == 24 && canvas.viewState == compressedViewport },
              "clearing a replacement search preserves the pending alternate viewport")
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "unpaired-fixture", mode: .text)
        check(searchShows(["1"]), "the search leaves the alternate before testing an explicit rendition change")
        access.lock.withLock { access.holdNextJPEG = true }
        viewer.searchController.reset()
        check(wait { access.lock.withLock { access.pending != nil } }, "the restored JPEG stays in flight")
        check(showsName("JPEG proof 73.JPG"), "search restoration restores the compressed resource title")
        viewer.showSavedPhoto(nil)
        let info = NSMenuItem(title: "", action: #selector(viewer.toggleInfoPanel(_:)), keyEquivalent: "")
        check(viewer.validateMenuItem(info) && info.state == .on, "returning from a pair restores Info")
        viewer.toggleInfoPanel(nil)
        check(showsName("paired-fixture.jpg"), "returning to the saved photo restores the asset title and tooltip")
        viewer.searchController.submit(query: "no-matching-fixture", mode: .text)
        check(searchShows([]), "the next search publishes before the saved rendition arrives")
        viewer.searchController.close()
        source.mainRequest?.finish(.image(image, final: true))
        check(wait { viewer.displayedAsset?.id == "0" && canvas.debugImage?.width == 48 && viewer.validateMenuItem(share) },
              "clearing the search respects the explicit return to the saved rendition")
        check(wait(enabled), "the RAW/JPEG pair is rediscovered after restoring the saved rendition")
        toggle()
        toggle()
        check(wait { canvas.debugImage?.width == 24 }, "the compressed alternate can be selected again")
        access.lock.withLock { access.pause = false; access.cloud = false }
        toggle()
        if dng != nil {
            check(wait { canvas.debugImage?.width == 512 && canvas.pixelSize.height == 768 && (canvas.debugImage?.bitsPerComponent ?? 0) >= 16 }, "oriented full-size sensor raster")
        } else {
            check(wait { button("photoLibrary.retry") != nil } && canvas.pixelSize == .zero, "invalid RAW cannot show a JPEG preview")
        }
        canvas.onEscape?()
        check(source.mainRequest?.asset == "0" && source.mainRequest?.network == false, "Escape restores the current saved rendition")
        let restored = source.mainRequest
        restored?.finish(.cloud)
        check(button("photoLibrary.download") != nil && source.mainRequest?.token == restored?.token, "returning to saved photo preserves its canceled download")
        toggle(); viewer.navigateForward(nil)
        check(!enabled() && source.mainRequest?.asset == "1" && strip.collectionView.numberOfItems(inSection: 0) == 2, "independent same-name asset remains unpaired")
        viewer.navigateBackward(nil)
        check(wait(enabled), "pair rediscovered after navigation")
        access.lock.withLock { access.resourcesForFirst = [access.raw, Resource("1", .alternatePhoto, .jpeg)] }
        let before = access.lock.withLock { access.reads.count }
        toggle()
        check(wait { button("photoLibrary.retry") != nil } && access.lock.withLock { access.reads.count == before }, "stale cross-asset reference rejected before transfer")
        source.changed?(); source.loads.last?.finish([], assets)
        check(wait { !enabled() && viewer.validateMenuItem(share) }, "loss of alternate without date change restores saved rendition")
        let alternate = Resource("0", .alternatePhoto, access.raw.format)
        access.lock.withLock {
            access.resourcesForFirst = [Resource("0", .photo, .heic), alternate]
            access.cloud = true; access.pause = true
        }
        source.changed?(); source.loads.last?.finish([], assets)
        check(wait(enabled), "compressed primary and alternate RAW also form a pair")
        viewer.requestImage(network: false)
        source.mainRequest?.finish(.image(image, final: true))
        if !viewer.validateMenuItem(focusCommand) || focusCommand.state == .off { viewer.toggleAFPoint(nil) }
        let savedFocus = details.focus.count - 1
        check(savedFocus >= 0 && details.focus.last?.item == assets.item(at: 0), "the saved still requests its local focus metadata")
        toggle()
        check(details.cancelledFocus.contains(savedFocus) && !viewer.validateMenuItem(focusCommand) && focusCommand.state == .on,
              "switching to RAW cancels the saved focus request and preserves the user's AF setting")
        check(viewer.filename.isHidden && viewer.filename.toolTip == nil, "a nameless RAW resource never borrows the saved photo's name")
        check(wait { access.lock.withLock { access.pending != nil } }, "second pair starts cloud RAW transfer")
        let afterRevoke = access.lock.withLock {
            access.allowed = false
            defer { access.pending = nil }
            return access.pending
        }
        afterRevoke?(nil)
        check(wait { button("photoLibrary.retry") != nil } && canvas.pixelSize == .zero, "revocation during native transfer discards delivered bytes")
        source.changed?(); source.loads.last?.finish([], FakeAssets(count: 2, modificationDate: Date()))
        check(!enabled() && source.mainRequest?.asset == "0" && viewer.validateMenuItem(share), "same-size saved edit invalidates resource mode")
        source.permission = .denied
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        check(!enabled() && canvas.pixelSize == .zero && source.stops == 1, "revocation clears the resource canvas")
        NSLog("LIBRARYPAIR summary %d checks, %d failures, dedicated DNG=%d", checks, failures, dng != nil ? 1 : 0)
        return failures
    }
}
#endif
