#if DEBUG
import AppKit
import ImageIO
import os

@MainActor
enum SystemPhotoLibraryEditSelfTest {
    private final class Editor: LibraryEditingProviding {
        var prepares: [(item: LibraryImageItem, network: Bool, progress: (Double) -> Void, finish: (Result<LibraryEditingInput, Error>) -> Void)] = []
        var saves: [(input: LibraryEditingInput, image: CGImage, albumID: String?, finish: (Result<Void, Error>) -> Void)] = []
        var cancellations = 0

        func prepare(item: LibraryImageItem, network: Bool, progress: @escaping (Double) -> Void,
                     completion: @escaping (Result<LibraryEditingInput, Error>) -> Void) -> () -> Void {
            prepares.append((item, network, progress, completion))
            return { self.cancellations += 1 }
        }

        var recipes: [LibraryEditRecipe] = []
        var creations: [(Result<String, Error>) -> Void] = []
        var copiedRecipe: LibraryEditRecipe?
        var reversions = 0
        var failRevert = false
        func saveAsNew(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<String, Error>) -> Void) {
            copiedRecipe = recipe
            creations.append(completion)
        }
        func revert(item: LibraryImageItem, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
            reversions += 1
            if failRevert {
                SystemPhotoLibraryEditing.submitChange({ throw LibraryEditingError.encoding }, completion: completion)
                return
            }
            completion(.success(()))
        }
        func save(input: LibraryEditingInput, image: CGImage, recipe: LibraryEditRecipe, albumID: String?, completion: @escaping (Result<Void, Error>) -> Void) {
            recipes.append(recipe)
            saves.append((input, image, albumID, completion))
        }
    }

    private static func filterDraft(_ image: CGImage) -> Bool {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cube")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try ("LUT_3D_SIZE 17\n" + String(repeating: "1 0 0\n", count: 4913)).write(to: file, atomically: true, encoding: .utf8)
            let imported = try EpiczLUTStore.applicationSupport().importCube(from: file)
            let selection = EpiczLUTPanel.Selection(asset: imported.asset, lut: imported.lut, intensity: 0.4)
            let provider = Editor()
            let draft = SystemPhotoLibraryEditView(item: FakeAssets(count: 1).item(at: 0), albumID: nil,
                provider: provider, details: DraftDetails(), intent: .crop)
            defer { draft.stop() }
            draft.checkAccess = { true }
            draft.canWriteContent = { true }
            draft.initialFilter = selection
            draft.prepare()
            draft.setValidating(true)
            provider.prepares.last?.finish(.success(.init(image: image)))
            guard !draft.canSaveDraft, draft.canContinue(with: draft.item) else { return false }
            guard !draft.canSaveDraft else { return false }
            draft.cancelOperation(nil)
            let deadline = Date().addingTimeInterval(5)
            while !draft.canSaveDraft && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            guard draft.canSaveDraft else {
                NSLog("LIBRARYEDITTEST lost initial filter during validation"); return false
            }
            draft.undo()
            guard !draft.canSaveDraft, draft.canRedo else { return false }
            draft.redo()
            draft.beginCrop()
            draft.saveEdit()
            draft.saveEdit()
            let saveDeadline = Date().addingTimeInterval(5)
            while provider.saves.isEmpty && Date() < saveDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            guard provider.recipes.count == 1, provider.recipes.first?.lut?.intensity == 0.4,
                  provider.saves.first?.image !== image else { return false }
            provider.saves.first?.finish(.failure(LibraryEditingError.encoding))
            draft.canWriteContent = { false }
            guard !draft.canSaveDraft, draft.canCreateDraft else { return false }
            draft.confirmation = { _ in true }
            draft.saveAsNew()
            draft.saveAsNew()
            guard provider.creations.count == 1 && provider.saves.count == 1 else { return false }
            guard editJourney(image, selection: selection) else { return false }
            if ProcessInfo.processInfo.environment["EPICZ_EDIT_PROFILE"] == "1" {
                guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                      let context = CGContext(data: nil, width: 4096, height: 3072, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: 4096, height: 3072))
                guard let large = context.makeImage() else { return false }
                return editJourney(large, selection: selection)
            }
            return true
        } catch { NSLog("LIBRARYEDITTEST %@", error.localizedDescription); return false }
    }

    private static func editJourney(_ image: CGImage, selection: EpiczLUTPanel.Selection) -> Bool {
        let source = FakeLibrary(), provider = Editor()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: provider, details: DraftDetails())
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        let original = FakeAssets(count: 2)
        source.loads.last?.finish([], original)
        source.mainRequest?.finish(.image(image, final: true))
        func editor() -> SystemPhotoLibraryEditView? {
            viewer.view.subviews.compactMap { $0 as? SystemPhotoLibraryEditView }.first
        }
        func wait(_ ready: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(5)
            repeat {
                if ready() { return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } while Date() < end
            return false
        }
        func panel() -> EpiczLUTPanel? {
            window.childWindows?.compactMap { $0.windowController as? EpiczLUTPanel }.first { $0.window?.isVisible == true }
        }
        viewer.toggleInfoPanel(nil)
        viewer.toggleLUTPanel(nil)
        guard let look = panel() else { return false }
        look.showSelection(selection)
        viewer.openDraft(intent: .crop)
        provider.prepares.last?.finish(.success(.init(image: image)))
        guard let first = editor(), first.initialFilter?.intensity == 0.4, !first.canSaveDraft else { return false }
        first.cancelOperation(nil)
        first.turnRight()
        guard wait({ first.canSaveDraft }) else { return false }
        first.saveEdit()
        guard let recipe = provider.recipes.first, recipe.turns == 1, recipe.lut?.intensity == 0.4 else { return false }
        provider.saves.first?.finish(.success(()))
        source.loads.last?.finish([], original)
        guard viewer.displayedAsset?.id == "0" else { return false }
        let info = NSMenuItem(title: "", action: #selector(viewer.toggleInfoPanel(_:)), keyEquivalent: "")
        guard viewer.validateMenuItem(info), info.state == .on else { return false }
        viewer.beginEdit()
        provider.prepares.last?.finish(.success(.init(image: image, recipe: recipe, canRevert: true)))
        guard let reopened = editor(), wait({ reopened.toggleFilters(); return panel() != nil }),
              let controls = panel(), !reopened.canSaveDraft else { return false }
        reopened.setValidating(true)
        controls.showSelection(.init(asset: selection.asset, lut: selection.lut, intensity: 0.3))
        guard !reopened.canSaveDraft, reopened.canContinue(with: reopened.item), wait({ reopened.canSaveDraft }) else {
            NSLog("LIBRARYEDITTEST lost pending selection during validation"); return false
        }
        reopened.undo()
        guard panel() === controls, reopened.canRedo else { return false }
        reopened.redo()
        guard panel() === controls, wait({ reopened.canSaveDraft }) else { return false }
        reopened.cancelOperation(nil)
        guard panel() == nil, editor() === reopened, window.attachedSheet == nil else { return false }
        // A transient failure blocks publication until the next matching render succeeds.
        controls.onSelectionFailure?()
        guard !reopened.canSubmitDraft else { return false }
        reopened.beginCrop()
        reopened.cancelOperation(nil)
        guard wait({ reopened.canSaveDraft }) else {
            NSLog("LIBRARYEDITTEST matching rerender did not recover"); return false
        }
        let start = CFAbsoluteTimeGetCurrent()
        for step in (20...60).reversed() {
            controls.showSelection(.init(asset: selection.asset, lut: selection.lut, intensity: Double(step) / 100))
        }
        let submitted = CFAbsoluteTimeGetCurrent()
        guard wait({ reopened.canCreateDraft }) else { return false }
        NSLog("LIBRARYEDITTEST %dx%d 41 strength updates %.1f ms, final frame %.1f ms", image.width, image.height,
              (submitted - start) * 1000, (CFAbsoluteTimeGetCurrent() - start) * 1000)
        reopened.confirmation = { _ in true }
        reopened.saveAsNew()
        guard provider.creations.count == 1, provider.copiedRecipe?.lut?.intensity == 0.2,
              provider.copiedRecipe?.turns == 1 else { return false }
        provider.creations[0](.success("2"))
        let copies = FakeAssets(count: 3)
        source.loads.last?.finish([], original)
        guard viewer.displayedAsset?.id == "0", provider.creations.count == 1 else { return false }
        // A Photos change arrives before the delayed lookup. It must select B, not merely report success.
        viewer.revalidateSnapshot()
        source.loads.last?.finish([], copies)
        guard viewer.displayedAsset?.id == "2", provider.saves.count == 1 else { return false }
        viewer.browseRotateRight()
        provider.prepares.last?.finish(.success(.init(image: image)))
        guard let copy = editor(), copy.item.id == "2", !copy.canRevert else { return false }
        copy.leaveDecision = { .save }
        viewer.select(1)
        guard provider.saves.count == 2, viewer.isEditingLibraryPhoto else { return false }
        provider.saves[1].finish(.failure(LibraryEditingError.encoding))
        guard editor() === copy, copy.canSaveDraft else { return false }
        viewer.select(1)
        guard provider.saves.count == 3 else { return false }
        provider.saves[2].finish(.success(()))
        source.loads.last?.finish([], copies)
        guard viewer.displayedAsset?.id == "1" else { return false }
        viewer.select(2)
        viewer.beginEdit()
        provider.prepares.last?.finish(.success(.init(image: image, canRevert: true)))
        guard let savedCopy = editor(), savedCopy.canRevert else { return false }
        savedCopy.confirmation = { _ in false }
        savedCopy.revertOriginal()
        guard provider.reversions == 0 else { return false }
        savedCopy.confirmation = { _ in true }
        guard !viewer.protectsEditDraft else { return false }
        provider.failRevert = true
        savedCopy.revertOriginal()
        var quit = false, prompted = false, drained = false
        savedCopy.leaveDecision = { prompted = true; return .continueEditing }
        viewer.requestQuit { quit = true }
        guard !quit, !prompted, SystemPhotoLibraryEditing.hasActiveSave else { return false }
        SystemPhotoLibraryEditing.writes.notify(queue: .main) {
            viewer.requestQuit { quit = true }
            drained = true
        }
        guard wait({ drained }), !quit, prompted, viewer.protectsEditDraft,
              editor() === savedCopy, savedCopy.canRevert else { return false }
        provider.failRevert = false
        savedCopy.revertOriginal()
        return provider.reversions == 2 && !quit && !viewer.isEditingLibraryPhoto && provider.creations.count == 1
    }

    static func run(captures: URL? = nil) -> Int32 {
        let source = FakeLibrary()
        let editor = Editor()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editor)
        viewer.leaveDecision = { .discard }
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
            if key.hasPrefix("photoLibrary.browse.") { SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer) }
            guard let b = button(key), b.isEnabled else {
                check(false, "missing enabled " + key)
                return
            }
            _ = b.sendAction(b.action, to: b.target)
        }
        func canvas() -> ZoomableImageView? { visible(ZoomableImageView.self, in: root) { _ in true } }
        let saveTitle = L10n.t("photoLibrary.edit.save", "保存并写回图库")
        let unsavedTitle = L10n.t("photoLibrary.edit.unsaved", "未保存的编辑")
        let writtenBackTitle = L10n.t("photoLibrary.edit.writtenBack", "已写回图库")
        func showsText(_ text: String) -> Bool {
            visible(NSTextField.self, in: root) { $0.stringValue == text } != nil
        }
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 16, bytesPerRow: 0,
                                      space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return failures + 1 }
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 48, y: 0, width: 48, height: 64))
        guard let image = context.makeImage() else { return failures + 1 }
        let input = LibraryEditingInput(image: image)
        check(LibraryEditRecipeTests.run(), "versioned adjustment round trip")
        check(filterDraft(image), "filter-only save, crop rollback, duplicate submission and copy")
        let browseCanvas = canvas()
        let strip = visible(FilmstripView.self, in: root) { _ in true }
        let assets = FakeAssets(count: 3, liveIDs: ["0"])
        source.loads.last?.finish([], assets)
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        let play = NSMenuItem(title: "", action: #selector(viewer.playLivePhoto(_:)), keyEquivalent: "")
        let liveEdit = button("photoLibrary.browse.edit")
        viewer.playLivePhoto(play)
        let motion = source.liveRequests.last
        if let edit = liveEdit {
            check(!edit.isEnabled, "PhotoKit cannot edit a Live Photo as a still draft")
            _ = NSApp.sendAction(edit.action!, to: edit.target, from: edit)
        } else { check(false, "missing viewer edit control") }
        check(editor.prepares.isEmpty && motion != nil, "a direct Edit action cannot open a Live Photo draft")
        viewer.navigateForward(nil)
        motion?.finish(.cloud)
        check(motion.map { source.cancelled.contains($0.token) } == true && !viewer.validateMenuItem(play),
              "navigation to the editable still cancels pending Live Photo playback")
        source.readOnly[.content] = ["1"]
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        viewer.updateToolButtons()
        viewer.beginEdit()
        check(button("photoLibrary.browse.edit")?.isEnabled == false && editor.prepares.isEmpty,
              "read-only stills cannot start a native edit from the toolbar or directly")
        source.readOnly[.content] = []
        viewer.updateToolButtons()
        check(editor.prepares.isEmpty && editor.saves.isEmpty, "browse has no editing side effects")
        func capture(_ name: String) {
            guard let captures else { return }
            root.layoutSubtreeIfNeeded()
            for request in source.requests where request.size.width == FilmstripView.thumbPixel {
                request.finish(.image(image, final: true))
            }
            window.displayIfNeeded()
            guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
                check(false, "allocate capture " + name); return
            }
            root.effectiveAppearance.performAsCurrentDrawingAppearance { root.cacheDisplay(in: root.bounds, to: bitmap) }
            guard let png = bitmap.representation(using: .png, properties: [:]) else { check(false, "encode capture"); return }
            do { try png.write(to: captures.appendingPathComponent(name + ".png"), options: .atomic) }
            catch { check(false, "write capture: \(error)") }
        }
        source.mainRequest?.finish(.image(image, final: false))
        let folder = ViewerViewController()
        let folderWindow = NSWindow(contentRect: root.bounds, styleMask: window.styleMask, backing: .buffered, defer: false)
        folderWindow.contentViewController = folder
        folderWindow.setContentSize(root.bounds.size)
        let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folderPhoto = fixtureDirectory.appendingPathComponent("source.png")
        defer { folderWindow.orderOut(nil); try? FileManager.default.removeItem(at: fixtureDirectory) }
        do {
            try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: false)
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return failures + 1 }
            try png.write(to: folderPhoto)
        } catch { check(false, "create folder comparison image: \(error)"); return failures }
        folder.open(url: folderPhoto)
        let deadline = Date(timeIntervalSinceNow: 4)
        while folder.imageView.currentImage == nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        folder.setControlsVisible(true)
        folder.updateControlsPresence()
        let folderBar = folder.toolbarForTest
        check(!folderBar.isHidden && folder.imageView.currentImage != nil, "folder shows the still toolbar for a decoded file")
        folder.view.layoutSubtreeIfNeeded()
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        guard let photosBar = visible(NSVisualEffectView.self, in: root, matching: { $0.identifier?.rawValue == "photoLibrary.browse" }) else { return failures + 1 }
        check(type(of: folderBar) == type(of: photosBar) && folderBar.bounds.height == 46 && photosBar.bounds.height == 46,
              "folder and Photos mount the same 46-point browse bar")
        if CommandLine.arguments.contains("-NSForceRightToLeftWritingDirection") {
            check(folderBar.userInterfaceLayoutDirection == .rightToLeft && photosBar.userInterfaceLayoutDirection == .rightToLeft,
                  "both bars use native RTL layout")
        }
        func buttonOrder(in bar: NSView) -> [NSButton] {
            if let button = bar as? NSButton { return [button] }
            if let stack = bar as? NSStackView { return stack.arrangedSubviews.flatMap(buttonOrder) }
            return bar.subviews.flatMap(buttonOrder)
        }
        let folderButtons = buttonOrder(in: folderBar), photosButtons = buttonOrder(in: photosBar)
        for control in folderButtons + photosButtons {
            check(control.title.isEmpty && control.image != nil && control.imagePosition == .imageOnly &&
                  control.toolTip?.isEmpty == false && control.accessibilityLabel()?.isEmpty == false,
                  "icon-only browse button with tooltip and accessible name: \(control.identifier?.rawValue ?? "")")
        }
        let commonActions: [Selector] = [#selector(folder.zoomIn(_:)), #selector(folder.zoomOut(_:)), #selector(folder.zoomFit(_:)),
            #selector(folder.zoomActual(_:)), #selector(folder.rotateCCW(_:)), #selector(folder.rotateCW(_:)), #selector(folder.straighten(_:)),
            #selector(folder.toggleSlideshow(_:)), #selector(folder.toggleFilmstrip(_:)), #selector(folder.exportAs(_:))]
        check(folderButtons.compactMap(\.action).filter(commonActions.contains) == commonActions, "folder keeps its common controls in order")
        let sharedKeys = ["zoomIn", "zoomOut", "fit", "actualSize", "rotateLeft", "rotateRight", "crop", "slideshow", "strip", "export"]
        check(photosButtons.compactMap { $0.identifier?.rawValue.components(separatedBy: ".").last }.filter(sharedKeys.contains) == sharedKeys,
              "Photos uses the same common control order")
        for (action, key) in zip(commonActions, sharedKeys) {
            guard let file = folderButtons.first(where: { $0.action == action }), let photo = button("photoLibrary.browse." + key) else {
                check(false, "both sources mount " + key); continue
            }
            check(type(of: file) == type(of: photo) && file.target === folder && photo.target === viewer, "native button and source target: " + key)
            check(file.image?.tiffRepresentation != nil && file.image?.tiffRepresentation == photo.image?.tiffRepresentation &&
                  file.accessibilityLabel() == photo.accessibilityLabel(), "equivalent icon and accessible label: " + key)
            func leadingInset(_ button: NSButton, in bar: NSView) -> CGFloat {
                let frame = button.convert(button.bounds, to: bar)
                return bar.userInterfaceLayoutDirection == .rightToLeft ? bar.bounds.maxX - frame.maxX : frame.minX
            }
            check(leadingInset(file, in: folderBar) == leadingInset(photo, in: photosBar), "same leading offset for " + key)
            for (bar, control) in [(folderBar, file), (photosBar, photo)] {
                let rect = control.convert(control.bounds, to: bar)
                let center = bar.convert(NSPoint(x: rect.midX, y: rect.midY), to: bar.superview)
                check(rect.size == NSSize(width: 36, height: 32) && bar.bounds.contains(rect) && bar.hitTest(center) === control,
                      "36 × 32 hit target \(bar.identifier?.rawValue ?? "").\(key) at \(rect)")
            }
        }
        let geometryTips: [(String, ShortcutAction)] = [("rotateLeft", .rotateCCW), ("rotateRight", .rotateCW), ("crop", .straighten)]
        let customGeometryKey = KeyCombo(keyCode: 15, mods: [.command, .option], chars: "r")
        for (key, action) in geometryTips {
            guard let control = button("photoLibrary.browse." + key), let title = control.accessibilityLabel(),
                  let defaultCombo = action.defaultCombo else {
                check(false, "missing Photos geometry control or default binding for " + key)
                continue
            }
            let original = Shortcuts.combo(for: action)
            defer { Shortcuts.set(original, for: action) }
            let otherButtons = photosButtons.filter { $0 !== control }
            let otherTips = otherButtons.map(\.toolTip)
            check(control.toolTip == L10n.f("tip.format", "%1$@（%2$@）", title, defaultCombo.display),
                  "Photos \(key) shows the default \(defaultCombo.display) shortcut")
            Shortcuts.set(customGeometryKey, for: action)
            check(control.toolTip == L10n.f("tip.format", "%1$@（%2$@）", title, customGeometryKey.display),
                  "Photos \(key) updates to the configured shortcut")
            check(otherButtons.map(\.toolTip) == otherTips, "changing \(key) leaves other Photos browse tips intact")
            Shortcuts.set(nil, for: action)
            check(control.toolTip == title, "Photos \(key) shows only its title after the shortcut is cleared")
            check(otherButtons.map(\.toolTip) == otherTips, "clearing \(key) leaves other Photos browse tips intact")
        }
        for action in [#selector(folder.exportToFolder(_:)), #selector(folder.renameCurrent(_:)), #selector(folder.trashCurrent(_:))] {
            check(folderButtons.contains { $0.action == action } && !photosButtons.contains { $0.action == action }, "folder-only action stays in folder")
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            root.layoutSubtreeIfNeeded()
            capture("browse-" + appearance.rawValue)
            for key in ["zoomIn", "zoomOut", "fit", "actualSize", "rotateLeft", "rotateRight", "crop", "slideshow", "strip", "export", "edit", "delete"] {
                guard let control = button("photoLibrary.browse." + key), let strip else {
                    check(false, "missing floating action " + key); continue
                }
                let frame = control.convert(control.bounds, to: root)
                let stripTop = strip.convert(strip.bounds, to: root).maxY
                check(root.bounds.contains(frame) && frame.minY > stripTop && frame.minY < stripTop + 32 &&
                      control.accessibilityLabel()?.isEmpty == false, "accessible bottom action " + key)
            }
        }
        if button("photoLibrary.browse.rotateLeft") != nil {
            press("photoLibrary.browse.actualSize")
            check(browseCanvas?.viewState.fit == false && editor.prepares.isEmpty, "1:1 changes the displayed rendition immediately")
            press("photoLibrary.browse.fit")
            press("photoLibrary.browse.strip")
            root.layoutSubtreeIfNeeded()
            if let zoom = button("photoLibrary.browse.zoomIn") {
                check(strip?.isHidden == true && zoom.convert(zoom.bounds, to: root).minY < 32, "HUD follows collapsed strip")
            }
            press("photoLibrary.browse.strip")
            press("photoLibrary.browse.rotateLeft")
            guard let pending = editor.prepares.last else { return failures + 1 }
            check(canvas() == nil && visible(FilmstripView.self, in: root) { _ in true } != nil,
                  "pending edit keeps the strip and waits for editable pixels")
            check(!pending.network, "rotate first requests a local editable original")
            pending.finish(.failure(LibraryEditingError.cloud))
            check(button("update.download")?.isEnabled == true && editor.prepares.count == 1, "cloud-only input waits for explicit download")
            press("update.download")
            guard let cloud = editor.prepares.last else { return failures + 1 }
            check(cloud.network, "explicit download requests network access")
            cloud.progress(0.48)
            check(visible(NSTextField.self, in: root) { $0.stringValue == L10n.f("photoLibrary.downloading", "正在下载… %d%%", 48) } != nil,
                  "explicit download shows its progress")
            capture("prepare-download")
            cloud.finish(.failure(CocoaError(.fileReadUnknown)))
            press("photoLibrary.retry")
            check(editor.prepares.last?.network == true, "explicit retry repeats the failed download")
            source.changed?()
            editor.prepares.last?.finish(.success(input))
            check(canvas() == nil && editor.saves.isEmpty, "input arriving during revalidation cannot render a draft")
            source.loads.last?.finish([], assets)
            cloud.finish(.success(input))
            capture("draft-left")
            check(canvas()?.rotationTurns == 3 && editor.saves.isEmpty, "deferred left rotation uses only the editable original")
            root.layoutSubtreeIfNeeded()
            if let save = button("photoLibrary.edit.save"), let strip {
                let distance = save.convert(save.bounds, to: root).minY - strip.convert(strip.bounds, to: root).maxY
                check(distance > 0 && distance < 32, "draft actions occupy the browse toolbar position")
            }
            press("alert.cancel")
            source.loads.last?.finish([], assets)
            press("photoLibrary.browse.crop")
            let obsolete = editor.prepares.last
            let cancelCount = editor.cancellations
            strip?.collectionView.onClick?(2, [])
            obsolete?.finish(.success(input))
            check(editor.cancellations == cancelCount + 1 && viewer.displayedAsset?.id == "2" && !viewer.isEditingLibraryPhoto,
                  "selecting another thumbnail cancels preparation and rejects the old crop")
            press("photoLibrary.browse.crop")
            editor.prepares.last?.finish(.success(input))
            check(canvas()?.isCropping == true && editor.saves.isEmpty, "crop opens the crop overlay only after the new input arrives")
            check(button("alert.cancel") == nil, "only the crop cancel button is visible")
            press("rot.bar.cancel")
            press("alert.cancel")
            source.loads.last?.finish([], assets)
            press("photoLibrary.browse.rotateRight")
            let ignored = editor.prepares.last
            if let combo = Shortcuts.combo(for: .prev), let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: combo.modifiers, timestamp: 1, windowNumber: window.windowNumber, context: nil,
                characters: combo.chars, charactersIgnoringModifiers: combo.chars, isARepeat: false, keyCode: combo.keyCode) {
                window.sendEvent(event)
                ignored?.finish(.success(input))
                check(viewer.displayedAsset?.id == "1" && !viewer.isEditingLibraryPhoto, "keyboard navigation retires the pending intent")
            } else { check(false, "default previous-photo shortcut is missing") }
            press("photoLibrary.browse.rotateRight")
            editor.prepares.last?.finish(.success(input))
            check(canvas()?.rotationTurns == 1 && editor.saves.isEmpty, "right rotation starts its matching unsaved draft")
            let collection = viewer.strip.collectionView
            func nativeSelect(_ index: Int) {
                let paths: Set<IndexPath> = [IndexPath(item: index, section: 0)]
                collection.selectionIndexPaths = paths
                collection.delegate?.collectionView?(collection, didSelectItemsAt: paths)
            }
            press("split.mode.crop") // The quarter-turned input is portrait.
            if let cropBar = visible(RotationBar.self, in: root, matching: { $0.isStraightening }),
               let folderCrop = folderButtons.first(where: { $0.action == #selector(folder.straighten(_:)) }) {
                _ = folderCrop.sendAction(folderCrop.action, to: folderCrop.target)
                check(folder.rotationBar.isStraightening && type(of: cropBar) == type(of: folder.rotationBar), "both editors mount the concrete crop controls")
                folder.rotationBar.onCancel?()
                cropBar.debugSelectAspect(.r4x5)
                check(canvas()?.cropAspect == .r4x5 && editor.saves.isEmpty, "shared aspect picker changes only the Photos draft")
                cropBar.onSwap?()
                check(canvas()?.cropAspectSwapped == true, "shared swap action reaches the draft")
            } else { check(false, "Photos crop mounts the folder rotation bar") }
            for size in [NSSize(width: 640, height: 420), NSSize(width: 720, height: 480)] {
                window.setContentSize(size)
                root.layoutSubtreeIfNeeded()
                if let cropBar = visible(RotationBar.self, in: root, matching: { $0.isStraightening }) {
                    capture("crop-\(Int(size.width))")
                    check(root.bounds.contains(cropBar.convert(cropBar.bounds, to: root)), "shared crop controls fit \(size)")
                    for control in buttonOrder(in: cropBar).filter({ !$0.isHiddenOrHasHiddenAncestor }) {
                        let center = NSPoint(x: control.bounds.midX, y: control.bounds.midY)
                        check(root.hitTest(control.convert(center, to: root.superview)) === control, "native crop control receives hits at \(size)")
                    }
                }
                if let overlay = canvas()?.debugCropOverlay {
                    let lowerHandle = NSPoint(x: overlay.cropFrame.midX, y: overlay.cropFrame.maxY)
                    check(root.hitTest(overlay.convert(lowerHandle, to: root.superview)) === overlay,
                          "portrait crop lower handle receives native hits at \(size)")
                } else { check(false, "missing portrait crop overlay") }
            }
            window.setContentSize(NSSize(width: 640, height: 420))
            press("rot.bar.cancel")
            viewer.leaveDecision = { .continueEditing }
            nativeSelect(2)
            viewer.leaveDecision = { .discard }
            check(collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)] && canvas()?.rotationTurns == 1,
                  "native selection restores the highlight while a dirty draft is locked")
            press("alert.cancel")
            source.loads.last?.finish([], assets)
            press("photoLibrary.browse.crop")
            let nativePending = editor.prepares.last
            let priorCancellations = editor.cancellations
            nativeSelect(2)
            nativePending?.finish(.success(input))
            check(viewer.displayedAsset?.id == "2" && !viewer.isEditingLibraryPhoto && editor.cancellations == priorCancellations + 1,
                  "native selection retires preparation and rejects late crop input")
            for error in [LibraryEditingError.notEditable, .livePhotoUnsupported] {
                press("photoLibrary.browse.crop")
                editor.prepares.last?.finish(.failure(error))
                check(button("photoLibrary.retry") == nil && button("alert.cancel") == nil && button("trashhelp.ok")?.isEnabled == true &&
                      visible(NSTextField.self, in: root) { $0.stringValue == error.localizedDescription } != nil,
                      "unsupported editable input explains the failure and offers only dismissal: \(error)")
                press("trashhelp.ok")
                source.loads.last?.finish([], assets)
            }
            press("photoLibrary.browse.edit")
            press("alert.cancel")
            let video = LibraryImageItem(id: "clip", pixelSize: .zero, modificationDate: nil, media: .video(duration: 3))
            source.loads.last?.finish([], LibrarySearchFilter([video]))
            check(button("photoLibrary.browse.edit") == nil, "video poster hides the still action bar")
            source.changed?()
            source.loads.last?.finish([], assets)
            viewer.select(1)
        }
        source.mainRequest?.finish(.image(image, final: false))
        source.mainRequest?.finish(.cloud)
        guard let download = source.mainRequest, download.network else { return failures + 1 }
        let cancelledBeforeEdit = editor.cancellations
        viewer.moveBrowsePointer(to: CGPoint(x: root.bounds.maxX - 4, y: root.bounds.midY))
        let pagingButton = visible(ToolbarButton.self, in: root) { $0.action == #selector(viewer.navigateForward(_:)) }
        check(pagingButton?.isEnabled == true, "browse paging is available before edit preparation")
        press("photoLibrary.browse.edit")
        if let pagingButton {
            _ = pagingButton.sendAction(pagingButton.action, to: pagingButton.target)
            check(pagingButton.isHiddenOrHasHiddenAncestor && !pagingButton.isEnabled && viewer.isEditingLibraryPhoto,
                  "a browse paging action cannot leave edit preparation")
        }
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
        press("photoLibrary.browse.edit")
        abandoned.progress(0.9)
        abandoned.finish(.success(input))
        check(editor.cancellations == cancelledBeforeEdit + 1 && button("menu.rotateCW")?.isEnabled != true, "cancel invalidates late prepare")
        editor.prepares.last?.finish(.failure(CocoaError(.fileReadUnknown)))
        press("photoLibrary.retry")
        guard let current = editor.prepares.last else { return failures + 1 }
        current.progress(0.35)
        check(visible(NSTextField.self, in: root) {
            $0.stringValue == L10n.t("photoLibrary.loading", "正在载入…")
        } != nil && !current.network, "a local retry keeps local preparation status")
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
        viewer.leaveDecision = { .continueEditing }
        viewer.closePhotosOrWindow(nil)
        check(viewer.validateMenuItem(close) && closes == 0 && viewer.protectsEditDraft &&
              window.standardWindowButton(.closeButton)?.isEnabled == true, "declining close preserves the draft")
        viewer.leaveDecision = { .discard }
        press("alert.cancel")
        check(window.standardWindowButton(.closeButton)?.isEnabled == true, "cancel restores native close")
        source.loads.last?.finish([], assets)
        source.mainRequest?.finish(.cloud)
        check(source.mainRequest?.network == false && source.mainRequest?.token != failedDownload?.token &&
              visible(NSButton.self, in: root) { $0.title == L10n.t("photoLibrary.retry", "重试") } != nil,
              "returning from edits preserves the failed download until explicit retry")
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        check(editor.saves.isEmpty && button("photoLibrary.browse.edit") != nil, "cancel after a visible edit writes nothing")

        func pressBrowseAction(_ title: String) {
            guard let b = visible(NSButton.self, in: root, matching: { $0.title == title }) else {
                check(false, "missing browse action " + title)
                return
            }
            _ = b.sendAction(b.action, to: b.target)
        }
        pressBrowseAction(L10n.t("photoLibrary.retry", "重试"))
        pressBrowseAction(L10n.t("alert.cancel", "取消"))
        press("photoLibrary.browse.edit")
        press("alert.cancel")
        source.loads.last?.finish([], assets)
        source.mainRequest?.finish(.cloud)
        check(source.mainRequest?.network == false && visible(NSButton.self, in: root) {
            $0.title == L10n.t("photoLibrary.download", "下载以查看")
        } != nil, "a user-paused download stays paused after editing")

        press("photoLibrary.browse.edit")
        editor.prepares.last?.finish(.success(input))
        check(button("photoLibrary.edit.save")?.isEnabled == false && !showsText(unsavedTitle), "pristine draft cannot save and has no unsaved status")
        press("menu.rotateCCW")
        check(showsText(unsavedTitle), "rotated draft exposes the unsaved status")
        viewer.leaveDecision = { .continueEditing }
        viewer.goLast(nil)
        viewer.navigateBackward(nil)
        viewer.leaveDecision = { .discard }
        var hostActions = 0
        viewer.onOpen = { hostActions += 1 }
        viewer.onClose = { hostActions += 1 }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        check(canvas() == nil && button("photoLibrary.edit.save")?.isEnabled != true, "foreground masks unverified draft")
        source.loads.last?.finish([], assets)
        check(canvas()?.pixelSize == CGSize(width: 64, height: 96) && window.firstResponder === canvas() && source.mainRequest?.asset == "1",
              "validated foreground and blocked navigation preserve draft and identity")
        press("split.mode.crop")
        guard let overlay = visible(CropOverlayView.self, in: root, matching: { _ in true }) else { return failures + 1 }
        overlay.onChange?(CropGeometry.Crop(center: .zero, size: CGSize(width: 32, height: 48)))
        press("rot.bar.done")
        let output = canvas()?.unfilteredDisplayImage
        check(output?.width == 32 && output?.height == 48 && editor.saves.isEmpty, "crop Done only updates visible pixels")
        check(showsText(unsavedTitle) && !showsText(writtenBackTitle), "completed crop is still an unsaved draft")
        check(button("photoLibrary.edit.save")?.title == saveTitle, "editor and menu use the same writeback title")
        for size in [NSSize(width: 640, height: 420), NSSize(width: 1280, height: 860)] {
            window.setContentSize(size)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                root.layoutSubtreeIfNeeded()
                var frames: [NSRect] = []
                for key in ["menu.rotateCW", "menu.rotateCCW", "split.mode.crop", "lut.panel.title", "photoLibrary.edit.revert", "alert.cancel", "photoLibrary.edit.create", "photoLibrary.edit.save", "photoLibrary.edit.exportDraft"] {
                    guard let b = button(key), let parent = b.superview else { check(false, key); continue }
                    let frame = b.convert(b.bounds, to: root)
                    // AppKit includes extra outer padding in some native button frames.
                    let alignment = parent.convert(b.alignmentRect(forFrame: b.frame), to: root)
                    let overlaps = frames.contains { $0.intersects(alignment) }
                    check(root.bounds.contains(frame) && frame.width >= max(20, b.intrinsicContentSize.width - 1) && !overlaps,
                          "\(size) fits complete \(key) without overlap (frame \(frame), intrinsic \(b.intrinsicContentSize.width), overlap \(overlaps))")
                    frames.append(alignment)
                }
                capture("writeback-draft-\(Int(size.width))-\(appearance == .aqua ? "light" : "dark")")
            }
        }
        window.setContentSize(NSSize(width: 640, height: 420))
        check(AppDelegate.updateBlocker(in: NSApp)?.resolve != nil && viewer.protectsEditDraft,
              "update preflight locates a library draft without discarding or saving it")
        check(viewer.protectsEditDraft && AppDelegate().applicationShouldTerminate(NSApp) == .terminateCancel,
              "Quit cannot discard a dirty library draft")
        let saveAction = #selector(ViewerViewController.saveRotation(_:))
        let copyExportAction = #selector(ViewerViewController.exportAs(_:))
        let fileMenu = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.items.contains { $0.action == saveAction } }
        if let fileMenu, let saveItem = fileMenu.items.first(where: { $0.action == saveAction }),
           let copyExportItem = fileMenu.items.first(where: { $0.action == copyExportAction }) {
            do {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    fileMenu.delegate?.menuNeedsUpdate?(fileMenu)
                    fileMenu.update()
                    check(saveItem.title == saveTitle && viewer.validateMenuItem(saveItem),
                          "front Photos editor advertises writeback in File")
                    let copyItems = fileMenu.items.filter { !$0.isHidden && $0.title == SystemPhotoLibraryEditView.exportTitle }
                    check(copyItems.count == 1 && copyItems.first === copyExportItem && viewer.validateMenuItem(copyExportItem),
                          "File offers one enabled Export Copy command for the Photos draft")
                    let browseExports = [#selector(ViewerViewController.resizeAs(_:)),
                                         #selector(ViewerViewController.exportWithWatermark(_:)),
                                         #selector(ViewerViewController.showExportPresets(_:))]
                    for action in browseExports {
                        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
                        check(!viewer.validateMenuItem(item), "a Photos draft disables \(action)")
                        _ = NSApp.sendAction(action, to: viewer, from: item)
                    }
                    check(viewer.photoExport == nil && window.attachedSheet == nil && editor.saves.isEmpty,
                          "browse export commands cannot open a panel or save the Photos draft")
                }
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(folderWindow) {
                    fileMenu.delegate?.menuNeedsUpdate?(fileMenu)
                    fileMenu.update()
                    check(saveItem.title == L10n.t("menu.saveRotation", "保存修改") && !viewer.validateMenuItem(saveItem) &&
                          !copyExportItem.isHidden && !viewer.validateMenuItem(copyExportItem),
                          "switching to a folder restores its save label and blocks background Photos export")
                    viewer.saveRotation(saveItem)
                    check(editor.saves.isEmpty, "folder focus cannot write to the background Photos draft")
                }
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    fileMenu.delegate?.menuNeedsUpdate?(fileMenu)
                    fileMenu.update()
                    check(saveItem.title == saveTitle, "switching back restores the library writeback title")
                    viewer.focusCanvas()
                    check(NSApp.target(forAction: saveAction, to: nil, from: saveItem) as? SystemPhotoLibraryViewController === viewer &&
                          NSApp.sendAction(saveAction, to: nil, from: saveItem),
                          "File menu routes explicit writeback to the current library draft after switching back")
                }
            } catch { check(false, "could not switch focus between save menus: \(error)") }
        } else { check(false, "File menu lacks save or draft export") }
        if editor.saves.isEmpty { press("photoLibrary.edit.save") }
        guard let first = editor.saves.first else { return failures + 1 }
        check(editor.saves.count == 1 && editor.prepares.last?.item == assets.item(at: 1) && first.input.image === image && first.image === output,
              "explicit save submits only the current asset's prepared input and completed crop")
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
        check(!showsText(writtenBackTitle), "pending writeback has no success message")
        let writeError = CocoaError(.fileWriteUnknown)
        first.finish(.failure(writeError))
        check(button("photoLibrary.edit.save")?.isEnabled == true && button("alert.cancel")?.isEnabled == true &&
              viewer.validateMenuItem(close) && window.standardWindowButton(.closeButton)?.isEnabled == true &&
              canvas()?.unfilteredDisplayImage === output,
              "failed save keeps edited pixels for retry")
        check(showsText(unsavedTitle) && showsText(L10n.f("msg.rotFailed", "保存失败： %@", writeError.localizedDescription)) &&
              !showsText(writtenBackTitle), "failed save shows the existing error and unsaved status without confirmation")
        press("photoLibrary.edit.save")
        first.finish(.success(()))
        check(editor.saves.count == 2 && button("photoLibrary.edit.save")?.isEnabled != true && !showsText(writtenBackTitle),
              "stale save cannot end or announce a retry")
        editor.saves.last?.finish(.success(()))
        source.loads.last?.finish([], assets)
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        check(button("photoLibrary.browse.edit") != nil && source.mainRequest?.asset == "1" &&
              window.standardWindowButton(.closeButton)?.isEnabled == true, "success returns to same asset and restores Close")
        check(showsText(writtenBackTitle) && !showsText(unsavedTitle), "only successful writeback shows confirmation")
        capture("writeback-success")

        press("photoLibrary.browse.edit")
        editor.prepares.last?.finish(.success(input))
        press("menu.rotateCW")
        check(!showsText(writtenBackTitle), "the next draft has no stale writeback confirmation")
        source.changed?()
        let narrowed = FakeAssets(count: 2, offset: 8)
        source.loads.last?.finish([], narrowed)
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        check(viewer.protectsEditDraft && canvas() == nil && editor.saves.count == 2, "asset removal masks and protects the draft")
        var quits = 0
        viewer.leaveDecision = { .continueEditing }
        viewer.requestQuit { quits += 1 }
        check(quits == 0 && viewer.protectsEditDraft, "cancelled quit preserves the draft")
        viewer.leaveDecision = { .discard }
        viewer.requestQuit { quits += 1 }
        check(quits == 1 && !viewer.isEditingLibraryPhoto, "discard completes quit once")
        source.loads.last?.finish([], narrowed)
        press("photoLibrary.browse.edit")
        editor.prepares.last?.finish(.success(input))
        press("menu.rotateCW")
        press("photoLibrary.edit.save")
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
        check(button("photoLibrary.edit.save") == nil && viewer.protectsEditDraft, "stale input cannot overwrite the library")
        press("alert.cancel")
        source.loads.last?.finish([], assets)
        check(!viewer.isEditingLibraryPhoto && editor.saves.count == 3, "dismissing stale save failure does not retry")
        press("photoLibrary.browse.edit")
        let revoked = editor.prepares.last
        source.permission = .denied
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        revoked?.finish(.success(input))
        check(source.stops == 1 && editor.saves.count == 3 && canvas()?.unfilteredDisplayImage == nil,
              "permission loss clears draft and rejects late input")
        failures += testFolderCropSave(folder, window: folderWindow, original: folderPhoto)
        failures += testSearchRefreshPreservesDraft(image: image)
        failures += testBrowseGeometryShortcuts(image: image)
        failures += testEditorCommandsAndIncompleteRender(image: image)
        failures += testDraftCopy(image: image)
        NSLog("LIBRARYEDITTEST summary failures=%d", failures)
        return failures
    }

    private static func testFolderCropSave(_ folder: ViewerViewController, window: NSWindow, original: URL) -> Int32 {
        let previousTarget = Straighten.saveTarget
        let previousSize = SaveSize.last
        Straighten.saveTarget = .ask
        SaveSize.last = .original
        defer { Straighten.saveTarget = previousTarget; SaveSize.last = previousSize }

        func check(_ condition: Bool, _ label: String) -> Bool {
            if !condition { NSLog("LIBRARYEDITTEST FAIL folder crop: %@", label) }
            return condition
        }
        func wait(_ ready: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 5)
            while !ready() && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            return ready()
        }
        guard let originalBytes = try? Data(contentsOf: original) else { return 1 }
        let directory = original.deletingLastPathComponent()
        window.makeKeyAndOrderFront(nil)
        func showCropSave() -> NSWindow? {
            folder.straighten(nil)
            folder.rotationBar.debugSelectAspect(.free)
            guard let overlay = folder.imageView.debugCropOverlay else { return nil }
            overlay.onChange?(CropGeometry.Crop(center: .zero, size: CGSize(width: 32, height: 40)))
            folder.finishStraighten(apply: true, explicit: true)
            folder.saveRotation(nil)
            return window.attachedSheet
        }
        guard let copySheet = showCropSave(), let row = SaveSizeRow.current else {
            _ = check(false, "missing save confirmation")
            return 1
        }
        guard check(row.overwriteButton?.title == L10n.t("rot.overwrite", "覆盖原文件") &&
                    row.copyButton?.title == L10n.t("rot.exportCopy", "导出副本"), "confirmation names both write destinations") else {
            window.endSheet(copySheet, returnCode: .alertThirdButtonReturn)
            return 1
        }
        let cropSize = folder.imageView.pixelSize
        let expected = (Int(cropSize.width), Int(cropSize.height))
        window.endSheet(copySheet, returnCode: .alertSecondButtonReturn)
        func files() -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }
        let copied = wait { !folder.imageView.hasPendingRotation && files().count == 2 }
        let copySize = files().first { $0.lastPathComponent != original.lastPathComponent }.map(ExportSelfTest.size)
        guard check(copied && (try? Data(contentsOf: original)) == originalBytes &&
                    ExportSelfTest.size(original) != expected && copySize.map { $0 == expected } == true,
                    "export preserves the source and writes the cropped copy (expected \(expected), got \(String(describing: copySize)))"),
              let overwriteSheet = showCropSave() else { return 1 }
        let overwriteSize = folder.imageView.pixelSize
        window.endSheet(overwriteSheet, returnCode: .alertFirstButtonReturn)
        return check(wait { ExportSelfTest.size(original) == (Int(overwriteSize.width), Int(overwriteSize.height)) } && files().count == 2,
                     "overwrite updates the original file without creating another copy") ? 0 : 1
    }

    private static func testSearchRefreshPreservesDraft(image: CGImage) -> Int32 {
        let source = SearchFakeLibrary(), editing = Editor()
        source.analysisResult = .failure // The real search can still match the synthetic filename.
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editing, details: DraftDetails(), preferences: preferences)
        let window = NSWindow(contentViewController: viewer)
        defer { viewer.stop(); window.orderOut(nil) }
        let album = LibraryAlbum(id: "edit-search", title: "Fixture")
        let first = FakeAssets(count: 2, offset: 2000)
        source.loads.last?.finish([album], first)
        viewer.albums.selectItem(at: 1)
        viewer.albums.sendAction(viewer.albums.action, to: viewer.albums.target)
        source.loads.last?.finish([album], first)
        viewer.showLibraryPhotoSearch(nil)
        viewer.searchController.submit(query: "IMG_002001.JPG", mode: .text)
        let deadline = Date(timeIntervalSinceNow: 5)
        while viewer.debugVisibleIDs != ["2001"], Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        guard viewer.displayedAsset == first.item(at: 1) else { NSLog("LIBRARYEDITTEST FAIL search did not isolate fixture"); return 1 }
        viewer.browseRotateRight()
        editing.prepares.last?.finish(.success(LibraryEditingInput(image: image)))
        guard let draft = viewer.view.subviews.compactMap({ $0 as? SystemPhotoLibraryEditView }).first, draft.canSubmitDraft else { return 1 }
        viewer.revalidateSnapshot()
        source.loads.last?.finish([album], FakeAssets(count: 2002)) // Same version, now beyond the searched first 2,000.
        guard viewer.debugVisibleIDs.isEmpty, draft.superview != nil, draft.canSubmitDraft, viewer.protectsEditDraft else {
            NSLog("LIBRARYEDITTEST FAIL album refresh discarded searchable asset's dirty draft outside current batch"); return 1
        }
        draft.saveEdit()
        guard editing.saves.count == 1, let save = editing.saves.first, save.albumID == album.id,
              save.input.image === image, save.image.width == image.height else {
            NSLog("LIBRARYEDITTEST FAIL could not submit preserved rotated pixels"); return 1
        }
        save.finish(.success(()))
        return 0
    }

    private static func testBrowseGeometryShortcuts(image: CGImage) -> Int32 {
        let source = FakeLibrary()
        let editing = Editor()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editing,
                                                      details: SystemPhotoLibraryToolsSelfTest.Details())
        viewer.leaveDecision = { .discard }
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        defer { viewer.stop(); host.close() }
        let assets = FakeAssets(count: 2)
        let input = LibraryEditingInput(image: image)
        let geometry: [(action: ShortcutAction, selector: Selector, turns: Int, cropping: Bool)] = [
            (.rotateCW, #selector(viewer.rotateCW(_:)), 1, false),
            (.rotateCCW, #selector(viewer.rotateCCW(_:)), 3, false),
            (.straighten, #selector(viewer.straighten(_:)), 0, true),
        ]
        var failures: Int32 = 0
        func check(_ result: Bool, _ label: String) {
            if !result { failures += 1; NSLog("LIBRARYEDITTEST FAIL %@", label) }
        }
        func sendKey(_ combo: KeyCombo, type: NSEvent.EventType = .keyDown, repeating: Bool = false) {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: combo.modifiers,
                                              timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                              characters: combo.chars, charactersIgnoringModifiers: combo.chars,
                                              isARepeat: repeating, keyCode: combo.keyCode) else {
                check(false, "could not construct \(combo.display)")
                return
            }
            if combo.isMenuCombo && type == .keyDown {
                check(NSApp.mainMenu?.performKeyEquivalent(with: event) == true, "menu handles \(combo.display)")
            } else {
                window.sendEvent(event)
            }
        }
        func cancelButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.identifier?.rawValue == "alert.cancel" { return button }
            return view.subviews.lazy.compactMap(cancelButton).first
        }
        func verifyDraft(turns: Int, cropping: Bool, with combo: KeyCombo) {
            source.mainRequest?.finish(.image(image, final: false))
            viewer.focusCanvas()
            let before = editing.prepares.count
            sendKey(combo)
            check(viewer.canvas.rotationTurns == 0 && !viewer.canvas.isCropping, "\(combo.display) leaves the browse canvas unchanged")
            guard editing.prepares.count == before + 1, let request = editing.prepares.last else {
                check(false, "\(combo.display) requests the editable original")
                return
            }
            check(request.item == assets.item(at: 0) && !request.network && editing.saves.isEmpty,
                  "\(combo.display) prepares only the current asset, local-first and without writing")
            if !cropping { sendKey(combo, repeating: true) }
            request.finish(.success(input))
            let draft = window.firstResponder as? ZoomableImageView
            check(draft !== viewer.canvas && draft?.rotationTurns == turns && draft?.isCropping == cropping && editing.saves.isEmpty,
                  "\(combo.display) applies geometry only to the unsaved draft")
            if !cropping {
                sendKey(combo, repeating: true)
                sendKey(combo, repeating: true)
                check(draft?.rotationTurns == turns, "holding \(combo.display) across draft preparation rotates only once")
                sendKey(combo, type: .keyUp)
                let before = draft?.rotationTurns ?? 0
                sendKey(combo)
                check(draft?.rotationTurns == (before + turns) % 4, "pressing \(combo.display) again rotates the open draft")
                sendKey(combo, repeating: true)
                check(draft?.rotationTurns == (before + 2 * turns) % 4, "holding \(combo.display) in the open draft still repeats")
            }
            sendKey(combo, type: .keyUp)
            if let editor = viewer.view.subviews.compactMap({ $0 as? SystemPhotoLibraryEditView }).first,
               let cancel = cancelButton(in: editor) {
                _ = cancel.sendAction(cancel.action, to: cancel.target)
            } else { check(false, "missing draft Cancel for \(combo.display)") }
            source.loads.last?.finish([], assets)
        }
        do {
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                source.loads.last?.finish([], assets)
                for (action, _, turns, cropping) in geometry {
                    guard let combo = action.defaultCombo else { continue }
                    verifyDraft(turns: turns, cropping: cropping, with: combo)
                }
                let custom = KeyCombo(keyCode: 15, mods: [.command, .option], chars: "r")
                let original = Shortcuts.combo(for: .rotateCW)
                Shortcuts.set(custom, for: .rotateCW)
                verifyDraft(turns: 1, cropping: false, with: custom)
                Shortcuts.set(original, for: .rotateCW)

                let before = editing.prepares.count
                source.readOnly[.content] = [assets.item(at: 0).id]
                source.mainRequest?.finish(.image(image, final: false))
                viewer.focusCanvas()
                for (action, selector, _, _) in geometry {
                    let menu = NSMenuItem(title: "Fixture", action: selector, keyEquivalent: "")
                    check(!viewer.validateMenuItem(menu), "read-only still disables \(action)")
                    if let combo = action.defaultCombo { sendKey(combo) }
                    check(editing.prepares.count == before && viewer.canvas.rotationTurns == 0 && !viewer.canvas.isCropping,
                          "read-only still rejects \(action) without changing the canvas")
                }
                source.readOnly[.content] = []
                viewer.toggleCompare(nil)
                if let comparison = viewer.comparison, let grid = comparison.grid {
                    for (action, selector, _, _) in geometry {
                        let menu = NSMenuItem(title: "Fixture", action: selector, keyEquivalent: "")
                        check(!viewer.validateMenuItem(menu), "comparison disables \(action)")
                        _ = NSApp.sendAction(selector, to: viewer, from: menu)
                        if let combo = action.defaultCombo { sendKey(combo) }
                        check(viewer.comparison === comparison && editing.prepares.count == before && editing.saves.isEmpty &&
                              grid.panes.allSatisfy { $0.imageView.rotationTurns == 0 && !$0.imageView.isCropping },
                              "\(action) leaves comparison and its panes intact")
                    }
                } else { check(false, "missing comparison for geometry shortcut test") }
            }
        } catch { check(false, "could not focus geometry shortcut window: \(error)") }
        return failures
    }

    private static func testEditorCommandsAndIncompleteRender(image: CGImage) -> Int32 {
        let source = FakeLibrary(), editing = Editor()
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editing)
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        defer { viewer.stop(); host.close() }
        var failures: Int32 = 0
        func check(_ result: Bool, _ label: String) {
            if !result { failures += 1; NSLog("LIBRARYEDITTEST FAIL %@", label) }
        }
        func visible<T: NSView>(_ type: T.Type, in root: NSView, key: String? = nil) -> T? {
            guard !root.isHidden else { return nil }
            if let match = root as? T, key == nil || match.identifier?.rawValue == key { return match }
            return root.subviews.lazy.compactMap { visible(type, in: $0, key: key) }.first
        }
        let root = viewer.view
        func button(_ key: String) -> NSButton? { visible(NSButton.self, in: root, key: key) }
        func press(_ key: String) { if let b = button(key) { _ = b.sendAction(b.action, to: b.target) } }
        func send(_ action: Selector) -> Bool {
            var sent = false
            try? SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                let item = NSMenuItem(title: "Fixture", action: action, keyEquivalent: "")
                guard NSApp.target(forAction: action, to: nil, from: item) as? SystemPhotoLibraryViewController === viewer else { return }
                sent = NSApp.sendAction(action, to: nil, from: item)
            }
            return sent
        }
        source.loads.last?.finish([], FakeAssets(count: 1))
        SystemPhotoLibrarySelfTest.hoverBar(.bottom, in: viewer)
        press("photoLibrary.browse.edit")
        editing.prepares.last?.finish(.success(LibraryEditingInput(image: image, canRevert: true)))
        guard let draft = visible(ZoomableImageView.self, in: root) else { return failures + 1 }
        let rotated = send(#selector(ViewerViewController.rotateCW(_:)))
        check(rotated && draft.rotationTurns == 1, "Photo menu rotates the active editor")
        if !rotated { press("menu.rotateCW") }
        check(send(Selector(("undo:"))) && draft.rotationTurns == 0 && !viewer.protectsEditDraft,
              "menu Undo restores the prepared photo")
        check(send(Selector(("redo:"))) && draft.rotationTurns == 1 && viewer.protectsEditDraft,
              "menu Redo restores the rotated draft")
        let background = ViewerWindowController()
        defer { background.close() }
        if let folderWindow = background.window {
            try? SystemPhotoLibraryHostSelfTest.withKeyWindow(folderWindow) {
                let item = NSMenuItem(title: "Fixture", action: #selector(ViewerViewController.rotateCCW(_:)), keyEquivalent: "")
                check(NSApp.target(forAction: item.action!, to: nil, from: item) is ViewerViewController &&
                      !viewer.validateMenuItem(item), "folder focus resolves commands to the folder and disables the Photos editor")
                _ = NSApp.sendAction(item.action!, to: viewer, from: item)
                check(draft.rotationTurns == 1, "an explicitly targeted background Photos command cannot change its draft")
            }
        }
        let straightened = send(#selector(ViewerViewController.straighten(_:)))
        check(straightened && draft.isCropping, "Photo menu opens crop and straighten in the editor")
        if !straightened { press("split.mode.crop") }
        check(visible(NSSlider.self, in: root, key: "rot.bar.straighten")?.isEnabled == true,
              "crop session exposes a straighten slider")
        draft.setStraighten(degrees: 8)
        guard let overlay = visible(CropOverlayView.self, in: root) else { return failures + 1 }
        // At this magnitude the pixel rectangle rounds to zero width. Core Image refuses it,
        // but the canvas can still paint the quarter-turn fallback.
        overlay.onChange?(CropGeometry.Crop(center: CGPoint(x: 1e16, y: 0), size: CGSize(width: 1, height: 16)))
        press("rot.bar.done")
        check(draft.unfilteredDisplayImage?.width == image.height, "failed render displays the quarter-turn fallback")
        press("photoLibrary.edit.save")
        _ = send(#selector(ViewerViewController.saveRotation(_:)))
        check(editing.saves.isEmpty && viewer.protectsEditDraft, "incomplete render is never submitted and remains editable")
        check(viewer.view.window?.attachedSheet == nil && button("photoLibrary.edit.exportDraft")?.isEnabled != true,
              "incomplete render is also blocked from draft-copy export")
        if !draft.isCropping { press("split.mode.crop") }
        guard let fixedOverlay = visible(CropOverlayView.self, in: root),
              let slider = visible(NSSlider.self, in: root, key: "rot.bar.straighten") else { return failures + 1 }
        slider.doubleValue = -7.3
        _ = slider.sendAction(slider.action, to: slider.target)
        check(abs(draft.fineDegrees + 7.3) < 0.001, "slider sets the canvas angle")
        fixedOverlay.onChange?(CropGeometry.Crop(center: .zero, size: CGSize(width: 24, height: 40)))
        press("rot.bar.done")
        guard let repaired = draft.unfilteredDisplayImage else { return failures + 1 }
        check(repaired.width == 24 && repaired.height == 40 && button("photoLibrary.edit.exportDraft")?.isEnabled == true,
              "a corrected crop can be exported or saved")
        guard let shortcut = ShortcutAction.exportAs.defaultCombo,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shortcut.modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: shortcut.chars,
                                           charactersIgnoringModifiers: shortcut.chars, isARepeat: false, keyCode: shortcut.keyCode)
        else { return failures + 1 }
        if let editor = root.subviews.compactMap({ $0 as? SystemPhotoLibraryEditView }).first {
            source.readOnly[.content] = [editor.item.id]
            editor.saveEdit()
            check(!editor.canSaveDraft && editor.canSubmitDraft && editing.saves.isEmpty,
                  "losing content permission blocks native save while keeping draft-copy export")
        } else { check(false, "missing current editor") }
        source.readOnly[.content] = []
        draft.keyDown(with: event)
        check(editing.saves.count == 1 && editing.saves.last?.image === repaired,
              "configured Save sends the complete crop and straighten to the prepared edit")
        editing.saves.last?.finish(.failure(LibraryEditingError.notEditable))
        check(draft.unfilteredDisplayImage === repaired && button("photoLibrary.edit.exportDraft")?.isEnabled == true,
              "write-only failure keeps the recoverable draft available for export")
        guard let editor = visible(SystemPhotoLibraryEditView.self, in: root) else { return failures + 1 }
        editor.undo()
        editor.redo()
        check(draft.pixelSize == CGSize(width: 24, height: 40) && draft.fineDegrees == -7.3,
              "crop and straighten redo together")
        editor.beginCrop()
        draft.setStraighten(degrees: 4)
        var quits = 0
        viewer.requestQuit { quits += 1 }
        guard let sheet = window.attachedSheet else { return failures + 1 }
        viewer.requestQuit { quits += 1 }
        editor.saveAsNew()
        check(window.sheets.count == 1 && window.attachedSheet === sheet, "only one decision sheet is presented")
        func dismiss(_ response: NSApplication.ModalResponse) {
            if let active = window.attachedSheet { window.endSheet(active, returnCode: response) }
            let deadline = Date().addingTimeInterval(2)
            repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            while (window.attachedSheet != nil || (editor.window != nil && !editor.canAdjust && !editor.busy)) && Date() < deadline
        }
        func buttons(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        let choices = sheet.contentView.map(buttons) ?? []
        check(choices.contains { $0.hasDestructiveAction } && choices.contains { $0.keyEquivalent == "\u{1b}" },
              "leave sheet offers destructive discard and Escape to keep editing")
        dismiss(.cancel)
        check(quits == 0 && draft.isCropping && editor.acceptsSave, "cancelling quit retains the pending crop")
        editor.revertOriginal()
        editor.revertOriginal()
        check(window.sheets.count == 1 && window.attachedSheet?.contentView.map(buttons)?.contains(where: { $0.hasDestructiveAction }) == true,
              "dirty revert uses one destructive confirmation")
        dismiss(.cancel)
        check(editing.reversions == 0 && draft.isCropping && editor.acceptsSave, "cancelled revert keeps pending edits")
        editor.saveAsNew()
        editor.saveAsNew()
        check(window.sheets.count == 1, "duplicate create requests use one sheet")
        dismiss(.cancel)
        check(editing.creations.isEmpty && draft.isCropping && editor.acceptsSave, "cancelled copy preserves the crop and save action")
        viewer.requestQuit { quits += 1 }
        dismiss(.alertFirstButtonReturn)
        check(!draft.isCropping && editing.saves.count == 2 && editing.recipes.last?.degrees == 4 && quits == 0,
              "quit applies the pending crop and waits for writeback")
        editing.saves.last?.finish(.failure(LibraryEditingError.encoding))
        check(quits == 0 && editor.canSaveDraft, "failed save cancels quit and enables retry")
        editor.leaveDecision = { .save }
        viewer.requestQuit { quits += 1 }
        editing.saves.last?.finish(.success(()))
        check(quits == 1 && !viewer.isEditingLibraryPhoto, "successful retry completes quit once")
        source.loads.last?.finish([], FakeAssets(count: 1))
        viewer.browseRotateRight()
        editing.prepares.last?.finish(.success(LibraryEditingInput(image: image, requiresConfirmation: true)))
        check(window.attachedSheet != nil, "flattened input requires a window-scoped decision")
        dismiss(.alertSecondButtonReturn)
        guard let flattened = visible(SystemPhotoLibraryEditView.self, in: root) else { return failures + 1 }
        check(flattened.canSaveDraft, "accepting the flattened input applies the opening rotation")
        flattened.undo()
        flattened.turnLeft()
        check(!flattened.canRedo && flattened.canSaveDraft, "a new turn replaces the redo branch")
        flattened.leaveDecision = { .save }
        viewer.requestQuit { quits += 1 }
        editing.saves.last?.finish(.failure(LibraryEditingError.changed))
        source.loads.last?.finish([], FakeAssets(count: 1, modificationDate: Date()))
        check(quits == 1 && flattened.canSubmitDraft && !flattened.canSaveDraft && !flattened.canCreateDraft,
              "a write conflict before observer delivery aborts quit and permits recovery only")
        return failures
    }

    private final class DraftDetails: LibraryDetailsProviding {
        struct Validation {
            var checked: [LibraryImageItem] = []
            var checkedAlbums: [String] = []
            var inAlbum = true
            var error: CocoaError?
            var gate: DispatchSemaphore?
        }
        let validation = OSAllocatedUnfairLock(initialState: Validation())
        var renditionRequests = 0
        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void { {} }
        func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
            renditionRequests += 1
            completion(.failure(CocoaError(.fileReadUnknown)))
            return {}
        }
        nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
            try validateCurrent(item)
            if let albumID {
                let member = validation.withLock { state in
                    state.checkedAlbums.append(albumID)
                    return state.inAlbum
                }
                guard member else { throw CocoaError(.fileNoSuchFile) }
            }
        }
        nonisolated func validateCurrent(_ item: LibraryImageItem) throws {
            let (gate, error) = validation.withLock { state in
                state.checked.append(item)
                return (state.gate, state.error)
            }
            if let gate, gate.wait(timeout: .now() + 5) == .timedOut { throw CocoaError(.fileReadUnknown) }
            if let error { throw error }
        }
    }

    private static func testDraftCopy(image: CGImage) -> Int32 {
        let source = FakeLibrary(), editing = Editor(), details = DraftDetails()
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, editing: editing, details: details, preferences: preferences)
        viewer.leaveDecision = { .discard }
        let host = ViewerWindowController()
        guard let window = host.window else { return 1 }
        window.contentViewController = viewer
        host.showWindow(nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("epicz-41-fixture-\(UUID())", isDirectory: true)
        defer { viewer.stop(); host.close(); try? FileManager.default.removeItem(at: directory) }
        var failures: Int32 = 0
        func check(_ result: Bool, _ label: String) {
            if !result { failures += 1; NSLog("LIBRARYEDITTEST FAIL %@", label) }
        }
        func wait(_ ready: () -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !ready() && ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            return ready()
        }
        func find<T: NSView>(_ type: T.Type, in root: NSView, key: String? = nil) -> T? {
            if let match = root as? T, key == nil || match.identifier?.rawValue == key { return match }
            return root.subviews.lazy.compactMap { find(type, in: $0, key: key) }.first
        }
        func press(_ key: String) {
            guard let button = find(NSButton.self, in: viewer.view, key: key), button.isEnabled else {
                check(false, "missing enabled \(key)"); return
            }
            _ = button.sendAction(button.action, to: button.target)
        }
        func openDraft() -> SystemPhotoLibraryEditView? {
            press("photoLibrary.browse.edit")
            let input = LibraryEditingInput(image: image, metadataURL: directory.appendingPathComponent("source.jpg"),
                                            originalFilename: "IMG_0042.HEIC")
            editing.prepares.last?.finish(.success(input))
            press("menu.rotateCW")
            return viewer.view.subviews.compactMap { $0 as? SystemPhotoLibraryEditView }.first
        }
        let exportTitle = L10n.t("photoLibrary.edit.exportDraft", "导出副本…")
        func sheet(for draft: SystemPhotoLibraryEditView, name: String, usingShortcut: Bool = false) throws -> SinglePhotoExportPanel? {
            let destination = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            draft.exportDirectory = destination
            if usingShortcut {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    guard let combo = ShortcutAction.saveRotation.defaultCombo,
                          let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: combo.modifiers,
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: combo.chars, charactersIgnoringModifiers: combo.chars,
                                                       isARepeat: false, keyCode: combo.keyCode) else {
                        throw CocoaError(.featureUnsupported)
                    }
                    draft.focus()
                    check(NSApp.mainMenu?.performKeyEquivalent(with: event) == true,
                          "Option-Command-S opens a copy of the active Photos draft")
                }
            } else {
                press("photoLibrary.edit.exportDraft")
            }
            guard wait({ draft.draftExport?.sheet != nil }), let sheet = draft.draftExport?.sheet else {
                check(false, "draft export did not open the shared save panel"); return nil
            }
            check(sheet.panel.title == exportTitle && sheet.panel.prompt == L10n.t("preset.confirm.export", "导出"),
                  "draft export sheet identifies the copy and labels its confirmation Export")
            sheet.accessory.popup.selectItem(at: BatchExportUI.exportFormats.firstIndex { $0.ext == "jpg" } ?? 0)
            _ = sheet.accessory.popup.sendAction(sheet.accessory.popup.action, to: sheet.accessory.popup.target)
            sheet.accessory.options.apply(ExportOptions(stripGPS: true))
            return sheet
        }
        func confirm(_ sheet: SinglePhotoExportPanel, name: String) throws -> URL {
            let expectedDirectory = directory.appendingPathComponent(name).resolvingSymlinksInPath().path
            guard wait({ window.attachedSheet === sheet.panel && sheet.panel.url?.deletingLastPathComponent().resolvingSymlinksInPath().path == expectedDirectory }),
                  let output = sheet.panel.url else { throw CocoaError(.fileNoSuchFile) }
            try sheet.accessory.panel(sheet.panel, validate: output)
            window.endSheet(sheet.panel, returnCode: .OK)
            return output
        }
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            let original = directory.appendingPathComponent("source.jpg")
            ExportSelfTest.makeSource(original)
            let originalBytes = try Data(contentsOf: original)
            viewer.exportDirectory = directory
            let revision = Date(timeIntervalSinceReferenceDate: 900)
            let snapshot = FakeAssets(count: 2, modificationDate: revision)
            let album = LibraryAlbum(id: "synthetic-album", title: "Fixture album")
            source.loads.last?.finish([album], snapshot)
            guard let albums = find(NSPopUpButton.self, in: viewer.view) else { return failures + 1 }
            albums.selectItem(at: 1)
            _ = albums.sendAction(albums.action, to: albums.target)
            source.loads.last?.finish([album], snapshot)
            guard let draft = openDraft() else { return failures + 1 }
            press("split.mode.crop")
            guard let overlay = find(CropOverlayView.self, in: draft) else { return failures + 1 }
            overlay.onChange?(CropGeometry.Crop(center: .zero, size: CGSize(width: 40, height: 56)))
            press("rot.bar.done")
            guard let cancelled = try sheet(for: draft, name: "cancelled.jpg", usingShortcut: true) else { return failures + 1 }
            cancelled.cancel()
            check(wait { draft.draftExport == nil && window.attachedSheet == nil } && viewer.protectsEditDraft,
                  "cancelling the destination preserves the draft")
            check((try manager.contentsOfDirectory(atPath: directory.appendingPathComponent("cancelled.jpg").path)).isEmpty,
                  "cancelled draft has no output")

            guard let denied = try sheet(for: draft, name: "denied.jpg") else { return failures + 1 }
            details.validation.withLock { $0.error = CocoaError(.fileReadNoPermission) }
            let deniedURL = try confirm(denied, name: "denied.jpg")
            check(wait { draft.draftExport == nil } && !manager.fileExists(atPath: deniedURL.path) && draft.canSubmitDraft,
                  "provider permission failure at publication preserves draft and writes no file")
            details.validation.withLock { $0.error = nil }

            guard let removed = try sheet(for: draft, name: "removed.jpg") else { return failures + 1 }
            details.validation.withLock { $0.inAlbum = false }
            let removedURL = try confirm(removed, name: "removed.jpg")
            check(wait { draft.draftExport == nil } && !manager.fileExists(atPath: removedURL.path) &&
                  details.validation.withLock { $0.checkedAlbums.last == album.id },
                  "removal from the originating album blocks publication before observer delivery")
            details.validation.withLock { $0.inAlbum = true }

            guard let stale = try sheet(for: draft, name: "stale.jpg") else { return failures + 1 }
            let gate = DispatchSemaphore(value: 0)
            let previousChecks = details.validation.withLock { $0.gate = gate; return $0.checked.count }
            let staleURL = try confirm(stale, name: "stale.jpg")
            let reachedPublication = wait { details.validation.withLock { $0.checked.count > previousChecks } }
            check(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .timedOut, "draft publication blocks quit")
            if let cancel = find(NSButton.self, in: draft, key: "photoLibrary.edit.cancelExport") {
                _ = cancel.sendAction(cancel.action, to: cancel.target)
                _ = cancel.sendAction(cancel.action, to: cancel.target)
            } else {
                check(false, "in-flight export has a dedicated cancel control")
                draft.cancelOperation(nil)
            }
            details.validation.withLock { $0.gate = nil }
            gate.signal()
            check(reachedPublication && draft.draftExport == nil && draft.canSubmitDraft && viewer.isEditingLibraryPhoto,
                  "repeated export cancellation preserves the matching draft")

            guard let successful = try sheet(for: draft, name: "confirmed.jpg") else { return failures + 1 }
            let output = try confirm(successful, name: "confirmed.jpg")
            check(wait { draft.draftExport == nil } && !manager.fileExists(atPath: staleURL.path), "cancelled older export cannot publish during retry")
            check(SystemPhotoLibraryEditing.writes.wait(timeout: .now()) == .success, "both publication attempts settled")
            let props = ExportSelfTest.props(output)
            check(ExportSelfTest.size(output) == (40, 56) &&
                  (props[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1 &&
                  (props[kCGImagePropertyProfileName as String] as? String)?.contains("P3") == true &&
                  props[kCGImagePropertyGPSDictionary as String] == nil &&
                  ExportSelfTest.sub(props, kCGImagePropertyTIFFDictionary)[kCGImagePropertyTIFFMake as String] as? String == "TESTCAM",
                  "confirmed draft export uses the edited pixels and carries color and requested metadata")
            check((try Data(contentsOf: original)) == originalBytes && editing.saves.isEmpty && details.renditionRequests == 0 && draft.canSubmitDraft,
                  "export leaves the original and draft intact and never calls Photos writeback or saved-rendition download")
            let unsaved = L10n.t("photoLibrary.edit.unsaved", "未保存的编辑")
            func showsUnsaved(in view: NSView) -> Bool {
                !view.isHidden && ((view as? NSTextField)?.stringValue == unsaved || view.subviews.contains(where: showsUnsaved))
            }
            check(showsUnsaved(in: draft), "exporting the cropped copy still leaves an unsaved edit")
            check(details.validation.withLock { $0.checked.allSatisfy { $0 == snapshot.item(at: 0) } },
                  "each publication validates the original asset identity and revision")

            guard let obsolete = try sheet(for: draft, name: "obsolete.jpg") else { return failures + 1 }
            source.changed?()
            check(draft.draftExport?.sheet === obsolete && !draft.canSubmitDraft,
                  "revalidation suspends draft confirmation while preserving its open destination")
            source.loads.last?.finish([album], snapshot)
            check(draft.draftExport?.sheet === obsolete && viewer.isEditingLibraryPhoto,
                  "the destination stays open when the album and revision still match")
            source.changed?()
            source.loads.last?.finish([album], FakeAssets(count: 2, modificationDate: revision.addingTimeInterval(1)))
            check(wait { window.attachedSheet == nil } && viewer.isEditingLibraryPhoto && draft.draftExport == nil &&
                  draft.canSubmitDraft && !draft.canSaveDraft && !draft.canCreateDraft && !draft.canRevert,
                  "changed revision cancels the stale destination and protects the draft for export")
            check((try manager.contentsOfDirectory(atPath: directory.appendingPathComponent("obsolete.jpg").path)).isEmpty,
                  "obsolete draft has no output")
            _ = obsolete // Keep the retired sheet alive until the stale revision has been processed.

            let revisedSnapshot = FakeAssets(count: 2, modificationDate: revision.addingTimeInterval(1))
            guard let recovery = try sheet(for: draft, name: "recovery.jpg") else { return failures + 1 }
            let recovered = try confirm(recovery, name: "recovery.jpg")
            check(recovered.lastPathComponent == "IMG_0042-draft.jpg", "recovery keeps the original filename stem")
            check(wait { draft.draftExport == nil } && ExportSelfTest.size(recovered) == (40, 56) &&
                  details.validation.withLock { $0.checked.last == revisedSnapshot.item(at: 0) } && editing.saves.isEmpty,
                  "recovery exports the old draft pixels after validating access to the new revision")
            check(ExportSelfTest.sub(ExportSelfTest.props(recovered), kCGImagePropertyTIFFDictionary)[kCGImagePropertyTIFFMake as String] == nil,
                  "recovery omits metadata from the stale revision")
            press("alert.cancel")
            source.loads.last?.finish([album], revisedSnapshot)
            guard let refreshingDraft = openDraft(), let refreshing = try sheet(for: refreshingDraft, name: "refreshing.jpg")
            else { return failures + 1 }
            let refreshGate = DispatchSemaphore(value: 0)
            let firstValidation = details.validation.withLock { $0.gate = refreshGate; return $0.checked.count }
            let refreshOutput = try confirm(refreshing, name: "refreshing.jpg")
            check(wait { details.validation.withLock { $0.checked.count > firstValidation } }, "draft output reaches final validation")
            source.changed?()
            details.validation.withLock { $0.gate = nil }
            refreshGate.signal()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            check(!manager.fileExists(atPath: refreshOutput.path) && refreshingDraft.draftExport != nil,
                  "staged draft waits for a Photos scope refresh before publishing")
            source.loads.last?.finish([album], revisedSnapshot)
            check(wait { refreshingDraft.draftExport == nil } && manager.fileExists(atPath: refreshOutput.path) &&
                  details.validation.withLock { $0.checked.count >= firstValidation + 2 },
                  "a matching snapshot resumes draft publication with a fresh album and revision check")
            press("alert.cancel")
            source.loads.last?.finish([album], revisedSnapshot)

            guard let removedAlbumDraft = openDraft(), let removedAlbumSheet = try sheet(for: removedAlbumDraft, name: "removed-album.jpg")
            else { return failures + 1 }
            source.changed?()
            source.loads.last?.finish([], revisedSnapshot)
            source.loads.last?.finish([], revisedSnapshot)
            check(wait { window.attachedSheet == nil } && removedAlbumDraft.canSubmitDraft && !removedAlbumDraft.canSaveDraft,
                  "falling back to All Photos permits recovery without reviving stale writes")
            press("alert.cancel")
            source.loads.last?.finish([], revisedSnapshot)
            _ = removedAlbumSheet

            guard let publishingDraft = openDraft(), let publishing = try sheet(for: publishingDraft, name: "publishing.jpg")
            else { return failures + 1 }
            let publicationGate = DispatchSemaphore(value: 0)
            let validations = details.validation.withLock { $0.gate = publicationGate; return $0.checked.count }
            let published = try confirm(publishing, name: "publishing.jpg")
            check(wait { details.validation.withLock { $0.checked.count > validations } }, "export reaches the final validation barrier")
            publicationGate.signal()
            details.validation.withLock { $0.gate = nil }
            // Hold the main actor until the worker's atomic rename wins, then invalidate the editor before its callback runs.
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !manager.fileExists(atPath: published.path), ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            source.changed?()
            source.loads.last?.finish([album], FakeAssets(count: 2, modificationDate: revision.addingTimeInterval(2)))
            check(wait { publishingDraft.draftExport == nil } && manager.fileExists(atPath: published.path) &&
                  viewer.isEditingLibraryPhoto && publishingDraft.canSubmitDraft && !publishingDraft.canSaveDraft,
                  "publication that won cancellation still reports an outcome after the originating revision becomes inaccessible")
        } catch {
            check(false, "draft copy fixture failed: \(error)")
        }
        return failures
    }
}
#endif
