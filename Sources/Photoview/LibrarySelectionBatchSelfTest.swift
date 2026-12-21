#if DEBUG
import AppKit

@MainActor
enum LibrarySelectionBatchSelfTest {
    private final class Provider: LibraryDetailsProviding {
        struct Request {
            let item: LibraryImageItem
            let reply: (Result<URL, Error>) -> Void
        }
        var requests = [Request]()
        var cancelled = Set<Int>()
        var info = [String]()
        let reject = AtomicFlag()

        func details(item: LibraryImageItem, completion: @escaping (LibraryPhotoDetails?) -> Void) -> () -> Void {
            info.append(item.id)
            completion(LibraryPhotoDetails(filename: item.id + ".jpg", pixelSize: .zero, captureDate: nil, modificationDate: nil))
            return {}
        }

        func prepareCurrentFile(item: LibraryImageItem, completion: @escaping (Result<URL, Error>) -> Void) -> () -> Void {
            let index = requests.count
            requests.append(Request(item: item, reply: completion))
            return { self.cancelled.insert(index) }
        }

        nonisolated func validateCurrent(_ item: LibraryImageItem) throws {
            if item.id == "1", reject.isSet { throw CocoaError(.fileNoSuchFile) }
        }

        nonisolated func validateCurrent(_ item: LibraryImageItem, albumID: String?) throws {
            guard albumID == nil || albumID == "trip" else { throw CocoaError(.fileNoSuchFile) }
            try validateCurrent(item)
        }
    }

    private struct Failure: Error { let message: String }

    static func run() -> Int32 {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) throws {
            checks += 1
            if !condition { throw Failure(message: message) }
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let end = Date(timeIntervalSinceNow: 5)
            while !condition(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            return condition()
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("epicz-batch-test-" + UUID().uuidString, isDirectory: true)
        let source = FakeLibrary(), provider = Provider()
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, editing: SystemPhotoLibraryEditing(),
                                                      details: provider, preferences: preferences)
        let window = NSWindow(contentViewController: viewer)
        let board = NSPasteboard.withUniqueName()
        viewer.clipboard.pasteboard = board
        let oldFormat = UserDefaults.standard.object(forKey: "export.format")
        defer {
            viewer.stop(); window.orderOut(nil); board.releaseGlobally()
            UserDefaults.standard.set(oldFormat, forKey: "export.format")
            try? manager.removeItem(at: directory)
        }
        func fixture() throws -> URL {
            let parent = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false)
            let url = parent.appendingPathComponent("Camera.jpg")
            ExportSelfTest.makeSource(url)
            return url
        }
        func confirm() throws {
            guard let sheet = window.attachedSheet else { throw Failure(message: "Missing native confirmation") }
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }
        var presented = [URL](), releaseFiles: (() -> Void)?, dismissals = 0
        viewer.presentShare = { files, _, done in
            presented = files.urls; releaseFiles = { withExtendedLifetime(files) { done() } }
            return { dismissals += 1 }
        }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try SystemPhotoLibraryHostSelfTest.withKeyWindow(window) {
                let album = LibraryAlbum(id: "trip", title: "Synthetic Trip")
                source.loads.last?.finish([album], FakeAssets(count: 4))
                let strip = viewer.strip
                let popup = viewer.albums
                let exportAction = #selector(viewer.exportAs(_:))
                let previousAlbumCommand = strip.collectionView.onContextMenu?(0)?.items.first {
                    LibraryContextTarget.command(exportAction, in: $0)
                }
                popup.selectItem(at: 1); _ = popup.sendAction(popup.action, to: popup.target)
                source.loads.last?.finish([album], FakeAssets(count: 4))
                try expect(previousAlbumCommand.map { !viewer.validateMenuItem($0) } == true,
                           "A retained single-photo command is disabled in another album containing the same revision")
                guard let single = strip.collectionView.onContextMenu?(0)?.items.first(where: {
                    LibraryContextTarget.command(exportAction, in: $0)
                }) else { throw Failure(message: "Missing single-photo export command") }
                viewer.selectAll(nil)
                viewer.exportAs(single)
                try expect(!viewer.validateMenuItem(single) && window.attachedSheet == nil && provider.requests.isEmpty,
                           "A retained single-photo command cannot become a batch when the display stays put")
                strip.collectionView.onClick?(0, [])
                // A version change outside the displayed cell still invalidates the menu's group.
                strip.collectionView.onClick?(1, .command)
                let staleRevision = strip.collectionView.onContextMenu?(1)?.items.first {
                    LibraryContextTarget.command(#selector(viewer.exportAs(_:)), in: $0)
                }
                source.changed?()
                source.loads.last?.finish([album], FakeAssets(count: 4, modificationDate: Date()))
                if let command = staleRevision { viewer.exportAs(command) }
                try expect(staleRevision != nil && window.attachedSheet == nil && provider.requests.isEmpty, "Changed revision invalidates a retained export menu")
                viewer.selectAll(nil)
                let retained = strip.collectionView.onContextMenu?(1)
                source.changed?()
                source.loads.last?.finish([album], FakeAssets(count: 3))
                let actions = [#selector(viewer.exportAs(_:)), #selector(viewer.shareCurrent(_:)),
                               #selector(viewer.copyFileNames(_:)), #selector(viewer.copySelectedNames(_:))]
                let commands = retained?.items.filter { command in
                    actions.contains { LibraryContextTarget.command($0, in: command) }
                } ?? []
                try expect(commands.count == 4, "Batch and single-item context commands")
                for command in commands {
                    try expect(!viewer.validateMenuItem(command), "Stale command disabled")
                    _ = NSApp.sendAction(command.action!, to: command.target, from: command)
                }
                try expect(window.attachedSheet == nil && provider.requests.isEmpty && provider.info.isEmpty, "Retained commands cannot act on the refreshed selection")
                let cancelSource = try fixture()
                let cancelDestination = directory.appendingPathComponent("stop-at-publication")
                let flag = AtomicFlag()
                let cancelResult = BatchConvert.run([cancelSource], settings: .init(uti: "public.jpeg", ext: "jpg", quality: 85, options: ExportOptions(), outDir: cancelDestination, forceReencode: true),
                                                    validateSource: { flag.set() }, isCancelled: { flag.isSet })
                try expect(cancelResult.cancelled && cancelResult.outputs.isEmpty, "Cancellation during validation prevents publication")
                let output = directory.appendingPathComponent("outputs", isDirectory: true)
                try manager.createDirectory(at: output, withIntermediateDirectories: false)
                try Data("keep".utf8).write(to: output.appendingPathComponent("Camera.jpg"))
                viewer.exportDirectory = output
                var lateValidation: ((Bool) -> Void)?
                let validation = DispatchWorkItem {}
                source.galleryValidator = { _, reply in lateValidation = reply; return validation }
                viewer.shareCurrent(nil)
                try confirm()
                try expect(wait { lateValidation != nil }, "Share reaches asset preflight")
                viewer.batch?.stop()
                try expect(wait { viewer.batch == nil } && validation.isCancelled, "Stop releases preflight without a reply")
                source.galleryValidator = nil
                lateValidation?(true)
                try expect(provider.requests.isEmpty, "Late validation cannot prepare files")
                UserDefaults.standard.set(0, forKey: "export.format")
                let watermarkPreferences = WatermarkMemory.defaults
                let watermarkKey = WatermarkMemory.exportKey
                let savedWatermark = watermarkPreferences.object(forKey: watermarkKey)
                defer { watermarkPreferences.set(savedWatermark, forKey: watermarkKey) }
                WatermarkMemory.remember(nil, key: watermarkKey)
                viewer.exportWithWatermark(nil)
                guard let watermarkSheet = window.attachedSheet, let content = watermarkSheet.contentView,
                      let row = watermarkRow(in: content), let expected = WatermarkMemory.preselectForMenu() else {
                    throw Failure(message: "Missing Photos batch watermark controls")
                }
                try expect(row.active?.id == expected && provider.requests.isEmpty,
                           "Photos batch watermark export preselects the menu style before requesting renditions")
                window.endSheet(watermarkSheet, returnCode: .alertSecondButtonReturn)
                try expect(wait { viewer.batch == nil && window.attachedSheet == nil } && provider.requests.isEmpty,
                           "Cancelling Photos batch watermark export does not request renditions")
                viewer.exportAs(nil)
                let ordinaryWatermark = window.attachedSheet?.contentView.flatMap(watermarkRow(in:))
                try expect(ordinaryWatermark?.popup.indexOfSelectedItem == 0 && ordinaryWatermark?.active == nil,
                           "Ordinary Photos batch export does not inherit the cancelled watermark preselection")
                let labels = window.attachedSheet?.contentView.map(textFields) ?? []
                try expect(labels.contains { $0.contains(album.title) && $0.contains("3") } && provider.requests.isEmpty, "Album and count appear before any rendition request")
                try confirm()
                for index in 0..<3 {
                    try expect(wait { provider.requests.count == index + 1 } && provider.requests[index].item.id == String(index), "Export requests one rendition at a time in album order")
                    try expect(AppDelegate.updateBlocker(in: NSApp) != nil, "An export batch blocks installation between files")
                    if index < 2 {
                        let file = try fixture()
                        provider.requests[index].reply(.success(file))
                        try expect(wait { !manager.fileExists(atPath: file.path) }, "Export releases each stage before advancing")
                    }
                }
                let moved = directory.appendingPathComponent("renamed", isDirectory: true)
                try manager.moveItem(at: output, to: moved)
                try manager.createDirectory(at: output, withIntermediateDirectories: false)
                viewer.batch?.stop()
                try expect(wait { viewer.batch == nil } && provider.cancelled.contains(2), "Stop cancels the active download")
                try expect(AppDelegate.updateBlocker(in: NSApp) == nil, "Stopped batch releases its write after cleanup")
                let late = try fixture()
                provider.requests[2].reply(.success(late))
                let exported = ["Camera 2.jpg", "Camera 3.jpg"].map(moved.appendingPathComponent)
                try expect(!manager.fileExists(atPath: late.path) && (try? Data(contentsOf: moved.appendingPathComponent("Camera.jpg"))) == Data("keep".utf8)
                           && exported.allSatisfy { ExportSelfTest.size($0).0 > 0 }, "Stopping preserves completed collision-safe exports and cleans late files")
                let summary = textFields(viewer.view)
                try expect(summary.contains { $0.contains(L10n.f("photoLibrary.batch.result", "", 2, 3, 0)) && $0.contains(L10n.t("bc.sum.cancelled", "")) }, "Cancellation reports completed and remaining work")
                try expect(summary.contains { $0.contains(L10n.t("bc.sum.outputDirectoryChanged", "")) }, "Stop after a failed or pending final download reports a changed destination")
                viewer.shareCurrent(nil)
                try confirm()
                for index in 0..<3 {
                    try expect(wait { provider.requests.count == 4 + index }, "Share prepares one file at a time")
                    let file = try fixture()
                    provider.requests[3 + index].reply(.success(file))
                    if index == 2 { provider.reject.set() }
                }
                try expect(wait { presented.count == 2 } && presented.map(\.lastPathComponent) == ["Camera.jpg", "Camera 3.jpg"], "Picker receives only still-current revisions with distinct ordered names")
                try expect(textFields(viewer.view).contains(L10n.f("photoLibrary.batch.result", "", 2, 3, 1)), "Partial preparation reports the rejected revision")
                source.changed?()
                try expect(dismissals == 1, "Library changes dismiss the picker before a stale handoff")
                viewer.stop()
                try expect(presented.allSatisfy { manager.fileExists(atPath: $0.path) }, "Handed-off files outlive the viewer")
                releaseFiles?(); releaseFiles = nil
                try expect(wait { presented.allSatisfy { !manager.fileExists(atPath: $0.path) } }, "Service completion releases all prepared files")
                let names = LibrarySelectionBatch()
                var copied: [String]?
                Task { @MainActor in
                    let items = (0..<3).map { LibraryImageItem(id: String($0), pixelSize: .zero, modificationDate: nil) }
                    copied = await names.run(.names, items: items, provider: provider) { _ in }.names.map(\.1)
                }
                try expect(wait { copied != nil } && copied == ["0.jpg", "2.jpg"], "Names revalidate every saved revision before writing")
                try expect(!names.copyingNames && !names.validatingHandoff, "Completed batch clears its phase flags")
                let destination = try BatchConvert.OutputDirectory(output)
                let settings = BatchConvert.Settings(uti: "public.jpeg", ext: "jpg", quality: 85, options: ExportOptions(), outDir: output, forceReencode: true)
                let replacement = directory.appendingPathComponent("replacement", isDirectory: true)
                var failedDownload: LibrarySelectionBatch.Result?
                let requestCount = provider.requests.count
                Task { @MainActor in
                    let items = ["a", "b"].map { LibraryImageItem(id: $0, pixelSize: .zero, modificationDate: nil) }
                    failedDownload = await LibrarySelectionBatch().run(.export(settings, destination), items: items, provider: provider) { _ in }
                }
                try expect(wait { provider.requests.count == requestCount + 1 }, "First export request starts")
                provider.requests[requestCount].reply(.success(try fixture()))
                try expect(wait { provider.requests.count == requestCount + 2 }, "First export finishes before final download")
                try manager.moveItem(at: output, to: replacement)
                provider.requests[requestCount + 1].reply(.failure(CocoaError(.fileReadUnknown)))
                try expect(wait { failedDownload != nil } && failedDownload?.directoryChanged == true && failedDownload?.completed == 1 && failedDownload?.failed == 1,
                           "Final download failure retains the completed count and reports a renamed destination")
            }
            NSLog("LIBRARYBATCHTEST summary %d checks, 0 failures", checks)
            return 0
        } catch {
            NSLog("LIBRARYBATCHTEST FAIL %@", String(describing: error)); return 1
        }
    }

    private static func watermarkRow(in view: NSView) -> WatermarkRowView? {
        (view as? WatermarkRowView) ?? view.subviews.lazy.compactMap(watermarkRow(in:)).first
    }

    private static func textFields(_ view: NSView) -> [String] {
        if let field = view as? NSTextField { return [field.stringValue] }
        return view.subviews.flatMap(textFields)
    }
}
#endif
