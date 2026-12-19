#if DEBUG
import AppKit

@MainActor
enum SystemPhotoLibrarySortProgressSelfTest {
    static func run() -> Int32 {
        let source = FakeLibrary()
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { return 1 }
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = SystemPhotoLibraryViewController(source: source, preferences: preferences)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = viewer
        defer { viewer.stop(); window.orderOut(nil) }
        window.setContentSize(NSSize(width: 640, height: 420))
        let root = viewer.view
        func find<T: NSView>(_ type: T.Type, in view: NSView, id: String? = nil) -> T? {
            if let match = view as? T, id == nil || match.identifier?.rawValue == id { return match }
            for child in view.subviews {
                if let match = find(type, in: child, id: id) { return match }
            }
            return nil
        }
        func sort(_ tag: Int) {
            let item = NSMenuItem()
            item.tag = tag
            viewer.setSortKey(item)
        }
        var failures: Int32 = 0
        var checks = 0
        func check(_ result: Bool, _ description: String) {
            checks += 1
            if !result {
                failures += 1
                NSLog("LIBRARYSORTPROGRESSTEST FAIL %@", description)
            }
        }
        let albums = [LibraryAlbum(id: "album", title: String(repeating: "Album ", count: 24))]
        let assets = FakeAssets(count: 40_000)
        source.loads.last?.finish(albums, assets)
        guard let canvas = find(ZoomableImageView.self, in: root),
              let album = find(NSPopUpButton.self, in: root),
              let sortButton = find(NSButton.self, in: root, id: "menu.sort"),
              let image = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { NSLog("LIBRARYSORTPROGRESSTEST FAIL missing browser fixture"); return 1 }
        source.mainRequest?.finish(.image(image, final: true))
        func spinner() -> NSProgressIndicator? {
            find(NSProgressIndicator.self, in: root, id: "photoLibrary.nameSortProgress")
        }
        func busy() -> Bool { spinner()?.isHiddenOrHasHiddenAncestor == false }

        check(!busy(), "idle library order hides filename progress")
        preferences.set(SortKey.modified.rawValue, forKey: "sortKey")
        SettingsWindowController.notify(.sort)
        check(source.loads.last?.sort.key == .modificationDate, "supported shared sort applies to a following window")
        source.loads.last?.finish(albums, assets)
        let requests = source.requests.count
        SettingsWindowController.notify(.backdrop)
        SettingsWindowController.notify(.hdr)
        check(canvas.allowsBackdrop && viewer.displayedAsset?.id == "0" && source.requests.dropFirst(requests).allSatisfy { !$0.network },
              "backdrop and display settings preserve the photo and never download")
        preferences.set(SortKey.size.rawValue, forKey: "sortKey")
        SettingsWindowController.notify(.sort)
        check(source.loads.last?.sort.key == .modificationDate, "folder-only criteria do not reorder an album")
        sort(SortKey.name.rawValue)
        let first = source.loads.last
        preferences.set(SortKey.captureDate.rawValue, forKey: "sortKey")
        SettingsWindowController.notify(.sort)
        check(source.loads.last?.sort.key == .name, "explicit pending name sort wins over a shared setting")
        check(busy() && spinner()?.accessibilityLabel()?.isEmpty == false, "pending filename sort shows accessible progress")
        check(sortButton.isEnabled && canvas.unfilteredDisplayImage === image, "sort leaves controls and current photo available")
        root.layoutSubtreeIfNeeded()
        if let spinner = spinner() {
            let frame = spinner.convert(spinner.bounds, to: root)
            let bezels = [album as NSView, sortButton].compactMap { control in
                control.superview?.convert(control.alignmentRect(forFrame: control.frame), to: root)
            }
            check(root.bounds.width == 640 && !frame.isEmpty && root.bounds.contains(frame) &&
                  bezels.count == 2 && bezels.allSatisfy { !frame.intersects($0) },
                  "spinner fits beside controls at 640 points")
        }
        viewer.navigateForward(nil)
        check(source.mainRequest?.asset == "1" && busy(), "navigation remains interactive during indexing")
        sort(SortKey.captureDate.rawValue)
        let capture = source.loads.last
        check(!busy(), "switching to capture date clears filename progress")
        sort(SortKey.name.rawValue)
        let pending = source.loads.last
        first?.finish(albums, assets)
        capture?.finish(albums, assets)
        check(busy(), "out-of-order callbacks cannot clear the current name-sort progress")
        album.selectItem(at: 1)
        _ = album.sendAction(album.action, to: album.target)
        check(source.loads.last?.album == "album" && busy(), "album change starts its own filename index")
        pending?.finish(albums, assets)
        check(busy(), "previous album cannot end the new album's progress")
        source.loads.last?.finish(albums, assets)
        check(!busy(), "current completion hides progress")
        viewer.toggleSortReversed(nil)
        check(busy(), "reverse name order tracks its pending load")
        viewer.stop()
        source.loads.last?.finish(albums, assets)
        check(!busy(), "stop clears progress permanently")
        NSLog("LIBRARYSORTPROGRESSTEST summary %d checks, %d failures", checks, failures)
        return failures
    }
}
#endif
