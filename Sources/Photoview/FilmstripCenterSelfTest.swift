#if DEBUG
import AppKit

@MainActor
enum FilmstripCenterSelfTest {
    static func run(in fixtures: URL) -> Int32 {
        var checks = 0, failures: Int32 = 0
        func check(_ ok: Bool, _ message: String) {
            checks += 1
            if !ok { failures += 1; NSLog("FILMSTRIPCENTER FAIL %@", message) }
        }
        func host(_ viewer: NSViewController) -> NSWindow {
            let window = NSWindow(contentViewController: viewer)
            window.setContentSize(NSSize(width: 720, height: 480))
            window.alphaValue = 0
            window.orderBack(nil)
            viewer.view.layoutSubtreeIfNeeded()
            return window
        }
        FilmstripView.thumbSize = 64
        let folder = ViewerViewController()
        let folderWindow = host(folder)
        defer { folderWindow.orderOut(nil) }
        let dir = fixtures.appendingPathComponent("folder-\(UUID().uuidString)")
        ViewerViewController.makeThumbMenuPhotos(workDir: dir.path)
        folder.open(url: dir.appendingPathComponent("photos"))
        if folder.filmstripHeight.constant == 0 { folder.toggleFilmstrip(nil) }
        folder.view.layoutSubtreeIfNeeded()
        exercise("folder", folder.filmstrip, displayed: { folder.folder.index }, refresh: {
            folder.showImage(resetToFit: false)
        }, navigate: { folder.goFirst(nil) }, check: check)

        let source = FakeLibrary()
        let photos = SystemPhotoLibraryViewController(source: source)
        let photosWindow = host(photos)
        defer { photos.stop(); photosWindow.orderOut(nil) }
        let snapshot = FakeAssets(count: 32)
        source.loads.last?.finish([], snapshot)
        photos.view.layoutSubtreeIfNeeded()
        exercise("Photos", photos.strip, displayed: { Int(photos.displayedAsset?.id ?? "") ?? -1 }, refresh: {
            source.changed?()
            source.loads.last?.finish([], snapshot)
        }, navigate: { photos.goFirst(nil) }, check: check)
        source.changed?()
        source.loads.last?.finish([], FakeAssets(count: 3))
        photos.view.layoutSubtreeIfNeeded()
        click(2, in: photos.strip)
        spin(0.35)
        check(photos.displayedAsset?.id == "2" && photos.strip.debugScrollX == 0, "a fitting strip stays in place")
        NSLog("FILMSTRIPCENTER summary %d checks, %d failures", checks, failures)
        return failures
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private static func click(_ index: Int, in strip: FilmstripView, modifiers: NSEvent.ModifierFlags = [], drag: Bool = false) {
        let cv = strip.collectionView
        guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame,
              let window = cv.window else { return }
        let location = cv.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        let events: [NSEvent.EventType] = drag ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in events {
            let point = type == .leftMouseDown ? location : CGPoint(x: location.x + (drag ? 9 : 0), y: location.y)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return }
            switch type {
            case .leftMouseDown: cv.mouseDown(with: event)
            case .leftMouseDragged: cv.mouseDragged(with: event)
            default: cv.mouseUp(with: event)
            }
        }
    }

    private static func exercise(_ name: String, _ strip: FilmstripView, displayed: () -> Int,
                                 refresh: () -> Void, navigate: () -> Void, check: (Bool, String) -> Void) {
        let cv = strip.collectionView
        spin(0.2)
        let last = cv.numberOfItems(inSection: 0) - 1
        guard last >= 20 else { check(false, "\(name) has too few fixtures"); return }
        func target(_ index: Int) -> CGFloat {
            guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return -1 }
            return min(max(frame.midX - strip.contentView.bounds.width / 2, 0), strip.debugMaxScrollX)
        }
        func position(_ x: CGFloat) {
            strip.contentView.scroll(to: NSPoint(x: x, y: strip.contentView.bounds.minY))
            strip.reflectScrolledClipView(strip.contentView)
            cv.layoutSubtreeIfNeeded()
            spin(0.05)
        }
        let index = 15, end = target(index), start = end - 190
        position(start)
        guard let frame = cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else {
            check(false, "\(name) fixture is missing the target's layout attributes"); return
        }
        check(cv.visibleRect.contains(frame), "\(name) target starts fully visible and off-center")
        click(index, in: strip)
        check(displayed() == index && cv.selectionIndexPaths == [IndexPath(item: index, section: 0)],
              "\(name) selects and displays synchronously")
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduced {
            check(abs(strip.debugScrollX - end) <= 1, "\(name) centers immediately under Reduce Motion")
        } else {
            check(abs(strip.debugScrollX - start) <= 2, "\(name) click jumped from \(start) to \(strip.debugScrollX)")
            let deadline = Date().addingTimeInterval(0.5)
            while strip.debugScrollX < start + 8, Date() < deadline { spin(0.005) }
            let mid = strip.debugScrollX
            refresh()
            NSLog("FILMSTRIPCENTER %@ start=%.1f intermediate=%.1f refreshed=%.1f target=%.1f", name, start, mid, strip.debugScrollX, end)
            check(mid > start + 2 && mid < end - 2 && abs(mid - strip.debugScrollX) <= 2,
                  "\(name) refresh during motion: start \(start), intermediate \(mid), refreshed \(strip.debugScrollX), target \(end)")
        }
        spin(0.45)
        check(abs(strip.debugScrollX - end) <= 1, "\(name) settles at \(end), actual \(strip.debugScrollX)")
        click(index + 3, in: strip)
        spin(0.045)
        let turn = strip.debugScrollX
        click(index - 2, in: strip)
        if !reduced { check(abs(turn - strip.debugScrollX) <= 2, "\(name) retarget starts at current position") }
        spin(0.45)
        check(displayed() == index - 2 && abs(strip.debugScrollX - target(index - 2)) <= 1,
              "\(name) latest click wins")
        click(index, in: strip)
        spin(0.04)
        navigate()
        spin(0.45)
        check(displayed() == 0 && abs(strip.debugScrollX) <= 1, "\(name) navigation supersedes the click")
        click(2, in: strip, modifiers: .command)
        click(4, in: strip, modifiers: .shift)
        let group = Set([2, 3, 4].map { IndexPath(item: $0, section: 0) })
        check(cv.selectionIndexPaths == group, "\(name) modified clicks preserve range selection")
        let beforeDrag = strip.debugScrollX
        // Intercept the drag handoff before it opens a real system dragging session.
        let prepare = cv.prepareDrag
        var pressed: Int?
        cv.prepareDrag = { index, _ in pressed = index; return {} }
        click(3, in: strip, drag: true)
        cv.prepareDrag = prepare
        spin(0.35)
        check(pressed == 3 && cv.selectionIndexPaths == group && abs(strip.debugScrollX - beforeDrag) <= 1,
              "\(name) dragging a selected group preserves its selection and position")
        for edge in [0, last] {
            let limit = edge == 0 ? 0 : strip.debugMaxScrollX
            position(edge == 0 ? 22 : limit - 22)
            click(edge, in: strip)
            spin(0.4)
            check(displayed() == edge && abs(strip.debugScrollX - limit) <= 1, "\(name) clamps at item \(edge)")
        }
    }
}
#endif
