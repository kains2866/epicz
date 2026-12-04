#if DEBUG
import AppKit

@MainActor
enum SystemPhotoLibraryEditSelfTest {
    private final class Editor: LibraryEditingProviding {
        var prepares: [(item: LibraryImageItem, progress: (Double) -> Void, finish: (Result<LibraryEditingInput, Error>) -> Void)] = []
        var saves: [(input: LibraryEditingInput, image: CGImage, finish: (Result<Void, Error>) -> Void)] = []
        var cancellations = 0

        func prepare(item: LibraryImageItem, progress: @escaping (Double) -> Void,
                     completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void {
            prepares.append((item, progress, completion))
            return { self.cancellations += 1 }
        }

        func save(input: LibraryEditingInput, image: CGImage, completion: @escaping (Result<Void, Error>) -> Void) {
            saves.append((input, image, completion))
        }
    }

    static func run() -> Int32 {
        let source = FakeLibrary()
        let editor = Editor()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editor)
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        window.setContentSize(NSSize(width: 640, height: 420))
        defer { viewer.stop(); host.close() }
        let root = viewer.view
        var failures: Int32 = 0
        func check(_ result: Bool, _ label: String) {
            if !result {
                failures += 1
                NSLog("LIBRARYEDITTEST FAIL %@", label)
            }
        }
        func visible<T: NSView>(_ type: T.Type, in view: NSView, matching: (T) -> Bool) -> T? {
            guard !view.isHidden else { return nil }
            if let match = view as? T, matching(match) { return match }
            for child in view.subviews {
                if let match = visible(type, in: child, matching: matching) { return match }
            }
            return nil
        }
        func button(_ key: String) -> NSButton? {
            visible(NSButton.self, in: root) { $0.identifier?.rawValue == key }
        }
        func press(_ key: String) {
            guard let b = button(key), b.isEnabled else {
                check(false, "missing enabled " + key)
                return
            }
            _ = b.sendAction(b.action, to: b.target)
        }
        func canvas() -> ZoomableImageView? { visible(ZoomableImageView.self, in: root) { _ in true } }
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 16, bytesPerRow: 0,
                                      space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return failures + 1 }
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        guard let image = context.makeImage() else { return failures + 1 }
        let input = LibraryEditingInput(image: image)
        let browseCanvas = canvas()
        let strip = visible(FilmstripView.self, in: root) { _ in true }
        let assets = FakeAssets(count: 3, liveIDs: ["0"])
        source.loads.last?.finish([], assets)
        let play = NSMenuItem(title: "", action: #selector(viewer.playLivePhoto(_:)), keyEquivalent: "")
        viewer.playLivePhoto(play)
        let motion = source.liveRequests.last
        if let edit = button("menu.edit") {
            check(!edit.isEnabled, "PhotoKit cannot edit a Live Photo as a still draft")
            _ = NSApp.sendAction(edit.action!, to: edit.target, from: edit)
        } else { check(false, "missing viewer edit control") }
        check(editor.prepares.isEmpty && motion != nil, "a direct Edit action cannot open a Live Photo draft")
        viewer.navigateForward(nil)
        motion?.finish(.cloud)
        check(motion.map { source.cancelled.contains($0.token) } == true && !viewer.validateMenuItem(play),
              "navigation to the editable still cancels pending Live Photo playback")
        check(editor.prepares.isEmpty && editor.saves.isEmpty, "browse has no editing side effects")
        source.mainRequest?.finish(.image(image, final: false))
        source.mainRequest?.finish(.cloud)
        guard let download = source.mainRequest, download.network else { return failures + 1 }
        press("menu.edit")
        check(source.cancelled.contains(download.token) && browseCanvas?.unfilteredDisplayImage == nil,
              "Edit cancels the full browse download and releases its displayed pixels")
        download.finish(.image(image, final: true))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        source.loads.last?.finish([], assets)
        check(source.mainRequest?.token == download.token && browseCanvas?.unfilteredDisplayImage == nil,
              "foreground and late callbacks cannot start or paint a hidden browse request")
        guard let abandoned = editor.prepares.last else { return failures + 1 }
        check(abandoned.item.id == "1", "prepares the selected asset")
        press("alert.cancel")
        source.loads.last?.finish([], assets)
        check(source.mainRequest?.network == false && source.mainRequest?.token != download.token,
              "cancel resumes browsing local-first")
        source.mainRequest?.finish(.cloud)
        source.mainRequest?.finish(.failure)
        let failedDownload = source.mainRequest
        press("menu.edit")
        abandoned.progress(0.9)
        abandoned.finish(.success(input))
        check(editor.cancellations == 1 && button("menu.rotateCW")?.isEnabled != true, "cancel invalidates late prepare")
        editor.prepares.last?.finish(.failure(CocoaError(.fileReadUnknown)))
        press("photoLibrary.retry")
        guard let current = editor.prepares.last else { return failures + 1 }
        current.progress(0.35)
        check(visible(NSTextField.self, in: root) {
            $0.stringValue == L10n.f("photoLibrary.downloading", "正在下载… %d%%", 35)
        } != nil, "preparation progress is visible")
        current.finish(.success(input))
        strip?.collectionView.onBlankClick?()
        check(window.firstResponder === canvas(), "late browse focus targets the visible edit canvas")
        press("menu.rotateCW")
        let rotated = canvas()?.unfilteredDisplayImage
        check(rotated?.colorSpace?.name == p3.name && (rotated?.bitsPerComponent ?? 0) > 8,
              "rotate-only editing retains wide gamut and extended precision")
        press("split.mode.crop")
        if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
                                         charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) {
            if let draftCanvas = canvas() { window.makeFirstResponder(draftCanvas) }
            window.sendEvent(escape)
        }
        check(viewer.isEditingLibraryPhoto && canvas()?.isCropping == false,
              "crop Escape returns to the existing draft")
        check(canvas()?.pixelSize == CGSize(width: 64, height: 96), "edit visibly rotates full input")
        let close = NSMenuItem(title: "", action: #selector(viewer.closePhotosOrWindow(_:)), keyEquivalent: "w")
        var closes = 0
        viewer.onClose = { closes += 1 }
        viewer.closePhotosOrWindow(nil)
        check(!viewer.validateMenuItem(close) && closes == 0 &&
              window.standardWindowButton(.closeButton)?.isEnabled == false, "dirty draft blocks menu and native close")
        press("alert.cancel")
        check(window.standardWindowButton(.closeButton)?.isEnabled == true, "cancel restores native close")
        source.loads.last?.finish([], assets)
        source.mainRequest?.finish(.cloud)
        check(source.mainRequest?.network == false && source.mainRequest?.token != failedDownload?.token &&
              visible(NSButton.self, in: root) { $0.title == L10n.t("photoLibrary.retry", "重试") } != nil,
              "returning from edits preserves the failed download until explicit retry")
        check(editor.saves.isEmpty && button("menu.edit") != nil, "cancel after a visible edit writes nothing")

        func pressBrowseAction(_ title: String) {
            guard let b = visible(NSButton.self, in: root, matching: { $0.title == title }) else {
                check(false, "missing browse action " + title)
                return
            }
            _ = b.sendAction(b.action, to: b.target)
        }
        pressBrowseAction(L10n.t("photoLibrary.retry", "重试"))
        pressBrowseAction(L10n.t("alert.cancel", "取消"))
        press("menu.edit")
        press("alert.cancel")
        source.loads.last?.finish([], assets)
        source.mainRequest?.finish(.cloud)
        check(source.mainRequest?.network == false && visible(NSButton.self, in: root) {
            $0.title == L10n.t("photoLibrary.download", "下载以查看")
        } != nil, "a user-paused download stays paused after editing")

        press("menu.edit")
        editor.prepares.last?.finish(.success(input))
        check(button("exp.preset.saveName")?.isEnabled == false, "pristine draft cannot save")
        press("menu.rotateCCW")
        viewer.goLast(nil)
        viewer.navigateBackward(nil)
        var hostActions = 0
        viewer.onOpen = { hostActions += 1 }
        viewer.onClose = { hostActions += 1 }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        check(canvas() == nil && button("exp.preset.saveName")?.isEnabled != true, "foreground masks unverified draft")
        source.loads.last?.finish([], assets)
        check(canvas()?.pixelSize == CGSize(width: 64, height: 96) && window.firstResponder === canvas() && source.mainRequest?.asset == "1",
              "validated foreground and blocked navigation preserve draft and identity")
        press("split.mode.crop")
        guard let overlay = visible(CropOverlayView.self, in: root, matching: { _ in true }) else { return failures + 1 }
        overlay.onChange?(CropGeometry.Crop(center: .zero, size: CGSize(width: 32, height: 48)))
        press("rot.bar.done")
        let output = canvas()?.unfilteredDisplayImage
        check(output?.width == 32 && output?.height == 48 && editor.saves.isEmpty, "crop Done only updates visible pixels")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            root.layoutSubtreeIfNeeded()
            for key in ["menu.rotateCW", "menu.rotateCCW", "split.mode.crop", "alert.cancel", "exp.preset.saveName"] {
                guard let b = button(key) else { check(false, key); continue }
                let frame = b.convert(b.bounds, to: root)
                check(root.bounds.contains(frame) && frame.width >= 20, "640×420 control " + key)
            }
        }
        check(viewer.protectsEditDraft && AppDelegate().applicationShouldTerminate(NSApp) == .terminateCancel,
              "Quit cannot discard a dirty library draft")
        press("exp.preset.saveName")
        guard let first = editor.saves.first else { return failures + 1 }
        check(first.input.image === image && first.image === output, "save receives prepared input and displayed output")
        func sample(_ y: Int) -> NSColor? {
            guard let pixel = first.image.cropping(to: CGRect(x: 4, y: y, width: 1, height: 1)) else { return nil }
            return NSBitmapImageRep(cgImage: pixel).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)
        }
        check((sample(4)?.blueComponent ?? 0) > 0.9 && (sample(43)?.redComponent ?? 0) > 0.9,
              "saved crop has the input's right half above its left half after counterclockwise rotation")
        viewer.closePhotosOrWindow(nil)
        viewer.openFolderPanel(nil)
        check(!viewer.validateMenuItem(close) && hostActions == 0 &&
              window.standardWindowButton(.closeButton)?.isEnabled == false, "host close and open are locked during save")
        window.performClose(nil)
        check(source.stops == 0 && viewer.isEditingLibraryPhoto, "native window close cannot interrupt save")
        let replacement = FakeLibrary()
        host.openSystemLibrary(using: replacement)
        check(replacement.authorizations == 0 && host.contentViewController === viewer,
              "host cannot start another library authorization during save")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        host.open(file)
        check(host.contentViewController === viewer && viewer.isEditingLibraryPhoto,
              "host cannot switch to a file during save")
        first.finish(.failure(CocoaError(.fileWriteUnknown)))
        check(button("exp.preset.saveName")?.isEnabled == true && button("alert.cancel")?.isEnabled == true &&
              !viewer.validateMenuItem(close) && window.standardWindowButton(.closeButton)?.isEnabled == false &&
              canvas()?.unfilteredDisplayImage === output,
              "failed save keeps edited pixels for retry")
        press("exp.preset.saveName")
        first.finish(.success(()))
        check(editor.saves.count == 2 && button("exp.preset.saveName")?.isEnabled != true, "stale save cannot end retry")
        editor.saves.last?.finish(.success(()))
        source.loads.last?.finish([], assets)
        check(button("menu.edit") != nil && source.mainRequest?.asset == "1" &&
              window.standardWindowButton(.closeButton)?.isEnabled == true, "success returns to same asset and restores Close")

        press("menu.edit")
        editor.prepares.last?.finish(.success(input))
        press("menu.rotateCW")
        source.changed?()
        let narrowed = FakeAssets(count: 2, offset: 8)
        source.loads.last?.finish([], narrowed)
        check(button("menu.edit") != nil && editor.saves.count == 2, "asset removal abandons draft")
        press("menu.edit")
        editor.prepares.last?.finish(.success(input))
        press("menu.rotateCW")
        press("exp.preset.saveName")
        source.changed?()
        source.loads.last?.finish([], assets)
        let deniedCommit = CocoaError(.fileWriteNoPermission)
        editor.saves.last?.finish(.failure(deniedCommit))
        source.changed?()
        source.loads.last?.finish([], assets)
        let failedMessage = L10n.f("msg.rotFailed", "保存失败： %@", deniedCommit.localizedDescription)
        check(viewer.isEditingLibraryPhoto && canvas() == nil &&
              visible(NSTextField.self, in: root) { $0.stringValue == failedMessage } != nil,
              "invalidated commit failure stays visible through refresh with inaccessible pixels hidden")
        check(button("photoLibrary.retry") == nil && button("exp.preset.saveName") == nil &&
              button("trashhelp.ok")?.isEnabled == true, "stale input offers dismissal only")
        press("trashhelp.ok")
        source.loads.last?.finish([], assets)
        check(!viewer.isEditingLibraryPhoto && editor.saves.count == 3, "dismissing stale save failure does not retry")
        press("menu.edit")
        let revoked = editor.prepares.last
        source.permission = .denied
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        revoked?.finish(.success(input))
        check(source.stops == 1 && editor.saves.count == 3 && canvas()?.unfilteredDisplayImage == nil,
              "permission loss clears draft and rejects late input")
        NSLog("LIBRARYEDITTEST summary failures=%d", failures)
        return failures
    }
}
#endif
