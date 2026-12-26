#if DEBUG && !FLIPIC_PRO
import AppKit

@MainActor
enum ProjectDeskTest {
    static func run() async -> Int32 {
        let fm = FileManager.default
        guard let path = ProcessInfo.processInfo.environment["TMPDIR"], path.hasPrefix("/") else { return 2 }
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: root) }
            let folder = root.appendingPathComponent("shoot", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = root.appendingPathComponent("projects.json")
            var catalog = try ProjectCatalog(file: file)
            let project = try DeskProject(folder: DeskProject.reference(folder), group: "旅拍", color: .orange, status: .culling)
            try catalog.save([project])
            var stale = try ProjectCatalog(file: file)
            guard stale.projects == [project], try DeskPhoto.scan(project.folder).isEmpty else { throw Failure("round trip or empty folder") }
            do { try catalog.save([project, project]); throw Failure("duplicate accepted") } catch is CocoaError {}
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 40, bitsPerSample: 8,
                                         samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            for index in 0..<12 {
                let url = folder.appendingPathComponent("IMG_\(index).jpg")
                try image.representation(using: .jpeg, properties: [:])!.write(to: url)
                if index == 2 { guard Rating.write(4, to: url) else { throw Failure("fixture rating") } }
            }
            let photos = try DeskPhoto.scan(project.folder)
            if ProcessInfo.processInfo.environment["EPICZ_DESK_SCALE"] == "1" {
                let sample = try Data(contentsOf: photos[0].url)
                let scale = root.appendingPathComponent("scale", isDirectory: true)
                try fm.createDirectory(at: scale, withIntermediateDirectories: false)
                for i in 0..<10_000 { try sample.write(to: scale.appendingPathComponent("p\(i).jpg")) }
                var cancellations = 0
                for pass in 0..<10 {
                    let result = try await Task.detached {
                        var listings = 0
                        let start = ContinuousClock.now
                        let rows = try DeskPhoto.scan(scale) { url, keys in
                            listings += 1
                            guard keys.contains(.isRegularFileKey) else { throw Failure("missing file type prefetch") }
                            let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
                            if pass < 9 { withUnsafeCurrentTask { $0?.cancel() } }
                            return files
                        }
                        print("S4 files=\(rows.count) listings=\(listings) elapsed=\(start.duration(to: .now))")
                        return rows.count == 10_000 && listings == 1
                    }.result
                    do {
                        guard try result.get(), pass == 9 else { throw Failure("unexpected project scan") }
                    } catch is CancellationError { cancellations += 1 }
                }
                guard cancellations == 9 else { throw Failure("project cancellation count") }
                print("S4 cancelled=\(cancellations)")
            }
            guard photos.count == 12, photos.filter({ $0.stars == 4 }).count == 1 else { throw Failure("rating scan") }
            let urls = photos.map(\.url)
            var selection = DeskSelection(selected: [urls[1], urls[4], urls[8]], focus: urls[4])
            selection.reconcile(urls.reversed())
            guard selection.focus == urls[4], selection.comparison(in: urls) == [urls[1], urls[4], urls[8]] else { throw Failure("reorder") }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                try await checkBrowser(photos, selection: selection, catalog: catalog, appearance: appearance)
            }
            selection.reconcile([urls[8], urls[0]])
            guard selection.focus == urls[8], selection.selected == [urls[8]] else { throw Failure("selection after removal") }
            let moved = root.appendingPathComponent("moved", isDirectory: true)
            try fm.moveItem(at: folder, to: moved)
            do { _ = try DeskPhoto.scan(project.folder); throw Failure("missing folder accepted") } catch is CocoaError {}
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            do { _ = try project.scan(); throw Failure("replacement folder accepted") } catch is CocoaError {}
            var relocated = project
            try relocated.relocate(to: moved)
            guard try relocated.scan().count == 12 else { throw Failure("relocation") }
            guard try ProjectCatalog(file: file).projects == [project] else { throw Failure("offline reference lost") }
            try catalog.save([])
            do { try stale.save([project]); throw Failure("stale write") } catch is CocoaError {}
            let corrupt = Data("{bad".utf8)
            try corrupt.write(to: file)
            do { _ = try ProjectCatalog(file: file); throw Failure("corruption ignored") } catch is DecodingError {}
            guard try Data(contentsOf: file) == corrupt, try DeskPhoto.scan(moved).count == 12 else { throw Failure("data loss") }
            print("PASS ProjectDesk: 12 JPEGs, XMP, 5 layouts, URL focus, offline reference, duplicate/stale/corrupt storage")
            return 0
        } catch {
            print("FAIL ProjectDesk: \(error)")
            return 1
        }
    }

    private static func checkBrowser(_ photos: [DeskPhoto], selection: DeskSelection, catalog: ProjectCatalog, appearance: NSAppearance.Name) async throws {
        guard NSApp.mainMenu?.items.contains(where: { $0.submenu?.items.contains(where: { $0.action == #selector(AppDelegate.showProjectDesk(_:)) }) == true }) == true,
              let window = ProjectDesk.shared.window,
              let browser = window.contentView?.subviews.compactMap({ $0 as? DeskBrowser }).first,
              let preview = browser.subviews.compactMap({ $0 as? CompareView }).first,
              let scroll = browser.subviews.compactMap({ $0 as? NSScrollView }).first,
              let grid = scroll.documentView as? NSCollectionView else { throw Failure("menu or window") }
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(appearance == .aqua ? NSSize(width: 880, height: 510) : NSSize(width: 1120, height: 740))
        window.contentView?.layoutSubtreeIfNeeded()
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        await ProjectDesk.shared.loadFixture(catalog)
        guard grid.numberOfItems(inSection: 0) == photos.count else { throw Failure("project sidebar load") }
        // Verify sidebar project rows sit cleanly inside the 8pt-inset selection pill.
        if let table = findView(NSTableView.self, in: window.contentView!),
           let rowView = table.rowView(atRow: 0, makeIfNecessary: false),
           let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSTableCellView,
           let icon = cell.imageView {
            rowView.layoutSubtreeIfNeeded()
            cell.layoutSubtreeIfNeeded()
            let iconRect = icon.convert(icon.bounds, to: rowView)
            guard iconRect.minX >= 16, iconRect.maxX < rowView.bounds.width - 16 else {
                throw Failure("sidebar icon inset \(iconRect)")
            }
        }
        browser.display(photos, selection: selection, message: "")
        for mode in DeskBrowser.Mode.allCases {
            browser.show(mode)
            window.contentView?.layoutSubtreeIfNeeded()
            for _ in 0..<100 {
                let ready = scroll.isHidden || grid.visibleItems().contains(where: { $0.imageView?.image != nil })
                if ready && preview.panes.allSatisfy({ $0.imageView.currentImage != nil }) { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            if let shotDir = ProcessInfo.processInfo.environment["EPICZ_DESK_SHOT_DIR"],
               mode == .grid || mode == .gridPreview,
               let contentView = window.contentView {
                window.displayIfNeeded()
                let bounds = contentView.bounds
                if let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) {
                    contentView.cacheDisplay(in: bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        let tag = appearance == .aqua ? "light" : "dark"
                        let out = URL(fileURLWithPath: shotDir).appendingPathComponent("desk-\(tag)-\(mode).png")
                        try? png.write(to: out)
                    }
                }
            }
            let expected = mode == .grid ? 0 : mode == .compare ? 3 : 1
            guard browser.selection.focus == selection.focus, preview.panes.count == expected,
                  preview.panes.allSatisfy({ $0.frame.width > 0 && $0.imageView.currentImage != nil && $0.url.map(selection.selected.contains) == true }) else { throw Failure("preview \(mode)") }
            if !scroll.isHidden {
                guard grid.selectionIndexPaths.count == 3, grid.visibleItems().contains(where: { $0.imageView?.image != nil }) else { throw Failure("thumbnails \(mode)") }
                if mode == .filmstrip && grid.frame.width <= scroll.contentSize.width { throw Failure("horizontal filmstrip") }
            }
        }
        browser.show(.single)
        browser.navigate(1)
        guard browser.selection.focus == photos[5].url else { throw Failure("navigation") }
    }

    private static func findView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let found = findView(type, in: child) { return found } }
        return nil
    }

    private struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }
}
#endif
