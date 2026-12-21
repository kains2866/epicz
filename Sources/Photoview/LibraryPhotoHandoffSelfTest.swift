#if DEBUG
import AppKit
import UniformTypeIdentifiers

@MainActor
enum LibraryPhotoHandoffSelfTest {
    private final class Details: LibraryDetailsProviding {
        let invalid = AtomicFlag()
        var requests: [(LibraryImageItem, (Result<URL, Error>) -> Void)] = []
        var cancellations = 0
        nonisolated func validateCurrent(_ item: LibraryImageItem) throws {
            if invalid.isSet { throw CocoaError(.fileReadNoPermission) }
        }
        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void { {} }
        func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
            requests.append((item, completion))
            return { self.cancellations += 1 }
        }
    }

    static func readback(in root: URL) -> Int32 {
        do {
            let bytes = try Data(contentsOf: root.appendingPathComponent("Saved.jpg"))
            let directory = root.appendingPathComponent("Deliveries")
            for name in ["Camera.jpg", "Camera (3).jpg", "Dropped-Camera.jpg"] {
                guard try Data(contentsOf: directory.appendingPathComponent(name)) == bytes else { return 1 }
            }
            guard try String(contentsOf: directory.appendingPathComponent("Camera (2).jpg"), encoding: .utf8) == "external edit" else { return 1 }
            NSLog("HANDOFFTEST relaunch readback passed")
            return 0
        } catch { NSLog("HANDOFFTEST readback failed: %@", error.localizedDescription); return 1 }
    }

    static func run(in root: URL) -> Int32 {
        let manager = FileManager.default
        var checks = 0, failures: Int32 = 0
        func check(_ value: Bool, _ message: String) {
            checks += 1
            if !value { failures += 1; NSLog("HANDOFFTEST FAIL %@", message) }
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: 4)
            while !condition() && deadline > Date() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            return condition()
        }
        let saved = root.appendingPathComponent("Saved.jpg")
        ExportSelfTest.makeSource(saved)
        func stage() throws -> URL {
            let dir = root.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appendingPathComponent("Camera.jpg")
            try manager.copyItem(at: saved, to: file)
            return file
        }
        let source = FakeLibrary(), details = Details()
        let viewer = SystemPhotoLibraryViewController(source: source, details: details)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        source.loads.last?.finish([], FakeAssets(count: 3, modificationDate: Date(timeIntervalSince1970: 100)))
        let folder = root.appendingPathComponent("Deliveries")
        var chosenFolder: URL? = folder
        viewer.handoffEndpoints.chooseFolder = { _, done in done(chosenFolder); return {} }
        let app = root.appendingPathComponent("Example.app")
        var deliveries: [(LibraryHandoffEndpoints.Action, URL)] = []
        viewer.handoffEndpoints.deliver = { action, url, _, done in deliveries.append((action, url)); done(nil) }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let bytes = try Data(contentsOf: saved)
            let cancelAtPublish = AtomicFlag()
            let cancelledOutput = folder.appendingPathComponent("Cancelled.jpg")
            do {
                try ImageExporter.publishNewCopy(from: saved, to: cancelledOutput, cancelled: { cancelAtPublish.isSet }) {
                    cancelAtPublish.set()
                }
                check(false, "cancel during final validation prevented publication")
            } catch is CancellationError { check(!manager.fileExists(atPath: cancelledOutput.path), "cancel during final validation leaves no copy") }
            let interrupted = folder.appendingPathComponent("Interrupted.jpg")
            var validationCount = 0
            do {
                try ImageExporter.writePromisedCopy(from: saved, to: interrupted) {
                    validationCount += 1
                    if validationCount > 1 { throw CocoaError(.fileReadNoPermission) }
                }
                check(false, "permission change during a drop is reported")
            } catch { check(!manager.fileExists(atPath: interrupted.path), "failed promise removes its own partial file") }
            let openWith = NSMenuItem(title: "Test Editor", action: #selector(viewer.openCopyWith(_:)), keyEquivalent: "")
            openWith.representedObject = app
            for (index, action) in [#selector(viewer.revealInFinder(_:)), #selector(viewer.openCopyWith(_:)),
                                    #selector(viewer.setWallpaper(_:))].enumerated() {
                try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                    check(NSApp.sendAction(action, to: viewer, from: openWith), "dispatched \(action)")
                }
                guard let (item, finish) = details.requests.last, details.requests.count == index + 1 else { return failures + 1 }
                check(item.id == "0" && item.modificationDate == Date(timeIntervalSince1970: 100), "captured saved revision")
                let file = try stage()
                finish(.success(file))
                guard wait({ deliveries.count == index + 1 }) else { check(false, "missing endpoint for \(action)"); return failures }
                let (route, output) = deliveries[index]
                switch route {
                case .reveal: check(index == 0, "Finder endpoint")
                case let .open(target): check(index == 1 && target == app, "selected application endpoint")
                case .wallpaper: check(index == 2, "wallpaper endpoint")
                }
                check(output.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path &&
                      (try? Data(contentsOf: output)) == bytes && !manager.fileExists(atPath: file.path), "persistent independent rendition")
            }
            check(Set(deliveries.map { $0.1 }).count == 3, "same-name handoffs never overwrite previous files")
            let edit = Data("external edit".utf8)
            try edit.write(to: deliveries[1].1)
            check((try? Data(contentsOf: saved)) == bytes && (try? Data(contentsOf: deliveries[2].1)) == bytes,
                  "editing one copy leaves the saved revision and wallpaper intact")
            chosenFolder = nil
            viewer.revealInFinder(nil)
            check(details.requests.count == 3, "cancelled destination never requests a rendition")
            chosenFolder = folder
            viewer.setWallpaper(nil)
            let late = try stage()
            viewer.navigateForward(nil)
            details.requests.last?.1(.success(late))
            check(wait { !manager.fileExists(atPath: late.path) } && details.cancellations == 1 && deliveries.count == 3,
                  "navigation cancels preparation without platform delivery")
            func collection(_ view: NSView) -> FilmstripCollectionView? {
                if let strip = view as? FilmstripCollectionView { return strip }
                return view.subviews.lazy.compactMap(collection).first
            }
            guard let strip = collection(viewer.view), let prepare = strip.prepareDrag else { return failures + 1 }
            let count = details.requests.count
            var promisedFile: NSFilePromiseProvider?
            let cancel = prepare(2) { promisedFile = $0 }
            cancel()
            let abandoned = try stage()
            details.requests.last?.1(.success(abandoned))
            check(promisedFile == nil && !manager.fileExists(atPath: abandoned.path), "abandoned gesture cleans a late source")
            _ = prepare(2) { promisedFile = $0 }
            guard let (dragged, finish) = details.requests.last else { return failures + 1 }
            check(dragged.id == "2" && details.requests.count == count + 2, "explicit drag captures the indicated asset")
            let staged = try stage()
            finish(.success(staged))
            guard let promise = promisedFile, let delegate = promise.delegate else { return failures + 1 }
            let name = delegate.filePromiseProvider(promise, fileNameForType: promise.fileType)
            let output = folder.appendingPathComponent("Dropped-" + name)
            guard let context = strip.onContextMenu?(2) else { return failures + 1 }
            let sub = context.items.compactMap(\.submenu).first
            if let sub { sub.delegate?.menuNeedsUpdate?(sub) }
            let retained = (context.items + (sub?.items ?? [])).filter { $0.action != nil && $0.submenu == nil && !$0.isSeparatorItem }
            guard let reveal = retained.first(where: {
                ($0.representedObject as? LibraryContextTarget)?.action == #selector(viewer.revealInFinder(_:))
            }) else { return failures + 1 }
            check(viewer.validateMenuItem(reveal), "retained Finder copy command is enabled for the current revision")
            var folderPickerRequests = 0
            let chooseFolder = viewer.handoffEndpoints.chooseFolder
            viewer.handoffEndpoints.chooseFolder = { _, done in
                folderPickerRequests += 1
                done(nil)
                return {}
            }
            source.changed?()
            check(!viewer.validateMenuItem(reveal), "retained Finder copy command is disabled while Photos revalidates its revision")
            _ = NSApp.sendAction(reveal.action!, to: reveal.target, from: reveal)
            check(folderPickerRequests == 0, "retained Finder copy command cannot open a destination picker during revalidation")
            viewer.handoffEndpoints.chooseFolder = chooseFolder
            source.loads.last?.finish([], FakeAssets(count: 1, offset: 3))
            let before = details.requests.count
            for command in retained {
                guard let action = command.action else { continue }
                let dispatchedThroughLibrary = action == #selector(viewer.performLibraryContextCommand(_:)) || action == #selector(viewer.openCopyWith(_:))
                let directLibraryCommand = command.representedObject is LibraryBatchScope && !ViewerViewController.instancesRespond(to: action)
                check(dispatchedThroughLibrary || directLibraryCommand, "retained command cannot route through a folder selector")
            }
            for command in retained {
                check(!viewer.validateMenuItem(command), "stale filmstrip command is disabled: " + command.title)
                _ = NSApp.sendAction(command.action!, to: command.target, from: command)
            }
            check(details.requests.count == before && window.attachedSheet == nil, "retained menu cannot prepare or pick a destination for replacement B")
            viewer.revealInFinder(nil)
            check(details.requests.last?.0.id == "3", "main-menu action follows the new current selection")
            viewer.stop()
            func receive(_ url: URL, succeeds: Bool) {
                var completed = false, failed = false
                delegate.filePromiseProvider(promise, writePromiseTo: url) { error in
                    DispatchQueue.main.async {
                        failed = error != nil
                        completed = true
                    }
                }
                check(wait { completed } && failed != succeeds, "promise completion after viewer teardown")
            }
            receive(output, succeeds: true)
            check(promise.fileType == UTType.jpeg.identifier &&
                  ExportSelfTest.corners(output, transform: true) == ExportSelfTest.corners(saved, transform: true), "drop preserves the saved oriented pixels")
            let promised = try Data(contentsOf: output)
            receive(output, succeeds: false)
            check((try? Data(contentsOf: output)) == promised, "an occupied promise destination survives")
            check(promised == bytes && name == "Camera.jpg", "drag preserves the actual saved container, filename and bytes")
            details.invalid.set()
            let denied = folder.appendingPathComponent("Denied.tiff")
            receive(denied, succeeds: false)
            check(!manager.fileExists(atPath: denied.path) && (try? Data(contentsOf: deliveries[2].1)) == bytes,
                  "revocation prevents new delivery and existing wallpaper remains readable")
        } catch { check(false, error.localizedDescription) }
        NSLog("HANDOFFTEST summary %d checks, %d failures", checks, failures)
        return failures
    }
}
#endif
