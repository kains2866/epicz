import AppKit
import XCTest
@testable import Flipic

@MainActor
final class ViewerModeTests: XCTestCase {
    func testPeekSizingClampsChromeAndManualResizeAcrossScales() throws {
        typealias Sizing = ViewerPeekSlideshowCoordinator.PreviewSizing
        let normal = CGSize(width: 1600, height: 900)
        let chrome = CGSize(width: 8, height: 30)
        for scale: CGFloat in [1, 2] {
            let size = try XCTUnwrap(Sizing(pixels: CGSize(width: 1000, height: 500), scale: scale,
                                           visible: normal, chrome: chrome))
            XCTAssertEqual(size.fitted, CGSize(width: 1000 / scale + 8, height: 500 / scale + 30))
            XCTAssertEqual(size.minimum, CGSize(width: 368, height: 210))
            XCTAssertEqual(size.resized(from: size.fitted, to: .zero), size.minimum)
            XCTAssertEqual(size.resized(from: size.fitted, to: CGSize(width: size.fitted.width, height: 330)),
                           CGSize(width: 608, height: 330))
            XCTAssertEqual(size.resized(from: size.fitted, to: CGSize(width: 2200, height: 1500)),
                           CGSize(width: 1600, height: 826))
        }
        let tiny = try XCTUnwrap(Sizing(pixels: CGSize(width: 1, height: 3), scale: 2,
                                        visible: CGSize(width: 270, height: 300), chrome: chrome))
        XCTAssertEqual(tiny.minimum, CGSize(width: 98, height: 300))
        XCTAssertEqual(tiny.fitted, tiny.minimum)
        let panorama = try XCTUnwrap(Sizing(pixels: CGSize(width: 12000, height: 100), scale: 2,
                                            visible: normal, chrome: .zero))
        XCTAssertEqual(panorama.minimum, CGSize(width: 360, height: 3))
        XCTAssertEqual(panorama.fitted, CGSize(width: 1440, height: 12))
        XCTAssertNil(Sizing(pixels: .zero, scale: 1, visible: normal, chrome: chrome))
    }

    func testPeekFitsContentAndMinimumToEachPhoto() throws {
        try withViewer { v, window in
            window.minSize = NSSize(width: 640, height: 420)
            let before = window.frame, minimum = window.minSize
            let screen = try XCTUnwrap(window.screen ?? NSScreen.main)
            for _ in 0..<2 {
                v.imageView.enterPeek()
                XCTAssertTrue(v.isPeeking)
                for pixels in [CGSize(width: 8, height: 12), CGSize(width: 40, height: 4), CGSize(width: 64, height: 48)] {
                    ViewerPeekSlideshowCoordinator.fitPreviewWindow(window, pixels: pixels, anchor: before, screen: screen, animate: false)
                    let minContent = window.contentRect(forFrameRect: NSRect(origin: .zero, size: window.minSize))
                    let scale = 360 / max(pixels.width, pixels.height)
                    XCTAssertEqual(minContent.width, pixels.width * scale, accuracy: 1)
                    XCTAssertEqual(minContent.height, pixels.height * scale, accuracy: 1)
                    XCTAssertEqual(window.frame.width, window.minSize.width, accuracy: 1)
                    XCTAssertEqual(window.frame.height, window.minSize.height, accuracy: 1)
                    XCTAssertTrue(screen.visibleFrame.contains(window.frame))
                }
                v.imageView.endPeek()
                XCTAssertEqual(window.minSize, minimum)
                XCTAssertEqual(window.frame, before)
            }
        }
    }

    func testSlideshowPauseKeysIndicatorAndDeadlines() throws {
        try withViewer { v, window in
            let saved = UserDefaults.standard.object(forKey: "slideshowInterval")
            defer { UserDefaults.standard.set(saved, forKey: "slideshowInterval") }
            v.diagnostics.setSlideshowInterval(1)
            v.diagnostics.scheduleSlideshowTimer()
            let index = v.folder.index
            @MainActor func key(_ code: UInt16, repeated: Bool = false, flags: NSEvent.ModifierFlags = []) throws {
                let text = code == 49 ? " " : "\r"
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                    isARepeat: repeated, keyCode: code))
                v.imageView.keyDown(with: event)
            }
            try key(49)
            try key(49, repeated: true)
            try key(49, flags: .shift)
            XCTAssertTrue(v.diagnostics.slideshowPaused)
            XCTAssertFalse(v.isPeeking)
            guard v.diagnostics.slideshowPaused else { return }
            v.flash("test", seconds: 0.1)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 2.7))
            XCTAssertEqual(v.folder.index, index)
            let badge = try XCTUnwrap(v.view.subviews.first { $0.identifier?.rawValue == "slideshow.paused" })
            XCTAssertFalse(badge.isHiddenOrHasHiddenAncestor)
            XCTAssertFalse(badge.accessibilityLabel()?.isEmpty ?? true)
            let menu = try XCTUnwrap(v.imageView.menu)
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            XCTAssertTrue(v.diagnostics.slideshowPaused)
            let text = NSTextView(frame: .zero)
            v.view.addSubview(text)
            XCTAssertTrue(window.makeFirstResponder(text))
            try key(36)
            XCTAssertTrue(v.diagnostics.slideshowPaused)
            XCTAssertTrue(window.makeFirstResponder(v.imageView))
            text.removeFromSuperview()
            try key(36)
            try key(36, repeated: true)
            XCTAssertTrue(v.diagnostics.slideshowTimerRunning)
            XCTAssertTrue(badge.isHiddenOrHasHiddenAncestor || badge.superview == nil)
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            XCTAssertTrue(v.slideshowHeldByMenu)
            XCTAssertFalse(v.diagnostics.slideshowPaused)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            XCTAssertTrue(v.diagnostics.slideshowTimerRunning)
            try key(76)
            XCTAssertTrue(v.diagnostics.slideshowPaused)
            v.stopSlideshow()
            XCTAssertTrue(badge.isHiddenOrHasHiddenAncestor || badge.superview == nil)
            try key(49)
            XCTAssertTrue(v.isPeeking)
            v.imageView.endPeek()
        }
    }

    func testLibrarySlideshowReplacesDeadlines() {
        let slideshow = LibrarySlideshow()
        slideshow.start()
        var advances = 0
        for _ in 0..<3 { slideshow.schedule(failed: false, interval: 1) { advances += 1 } }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.25))
        XCTAssertEqual(advances, 1)
        slideshow.stop()
    }

    func testHistogramAvoidsControlsAndReturnsAfterPeek() throws {
        try withViewer { v, window in
            v.open(url: try XCTUnwrap(v.folder.current?.url))
            v.toggleHistogram(nil)
            let histogram = v.inspect.histogramView
            let deadline = Date(timeIntervalSinceNow: 5)
            while histogram.histogram == nil && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
            XCTAssertNotNil(histogram.histogram)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(NSSize(width: 600, height: 480))
                v.toolbarForTest.isHidden = false
                v.toolbarForTest.alphaValue = 1
                v.view.layoutSubtreeIfNeeded()
                v.updateInspectLayout()
                v.view.layoutSubtreeIfNeeded()
                XCTAssertFalse(histogram.isHidden)
                XCTAssertFalse(histogram.frame.intersects(v.toolbarForTest.frame))
                XCTAssertTrue(v.imageView.frame.contains(histogram.frame))
                XCTAssertFalse(histogram.frame.intersects(v.filmstrip.frame))
                if let path = ProcessInfo.processInfo.environment["VIEWER_MODE_SCREENSHOTS"] {
                    let bitmap = try XCTUnwrap(v.view.bitmapImageRepForCachingDisplay(in: v.view.bounds))
                    v.view.cacheDisplay(in: v.view.bounds, to: bitmap)
                    let file = URL(fileURLWithPath: path).appendingPathComponent("histogram-\(appearance.rawValue).png")
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
                }
            }
            window.setContentSize(NSSize(width: 480, height: 160))
            v.view.layoutSubtreeIfNeeded()
            XCTAssertTrue(histogram.isHidden)
            window.setContentSize(NSSize(width: 820, height: 600))
            v.toggleFilmstrip(nil)
            v.view.layoutSubtreeIfNeeded()
            XCTAssertFalse(histogram.isHidden)
            XCTAssertTrue(v.imageView.frame.contains(histogram.frame))
            v.imageView.enterPeek()
            XCTAssertTrue(v.isPeeking)
            XCTAssertTrue(histogram.isHidden)
            XCTAssertTrue(v.inspect.showHistogram)
            v.imageView.endPeek()
            v.view.layoutSubtreeIfNeeded()
            XCTAssertFalse(histogram.isHidden)
            XCTAssertTrue(v.imageView.frame.contains(histogram.frame))
        }
    }

    func testCropEscapeAndCancelConfirmOnlyCurrentChanges() throws {
        try withViewer { v, window in
            let target = Straighten.saveTarget
            defer { Straighten.saveTarget = target }
            Straighten.saveTarget = .ask
            let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            v.rotateCW(nil)
            v.straighten(nil)
            v.nudgeStraighten(to: 0.1)
            v.nudgeStraighten(to: 0)
            v.imageView.keyDown(with: esc)
            XCTAssertFalse(v.isStraightening)
            XCTAssertNil(window.attachedSheet)
            v.straighten(nil)
            v.nudgeStraighten(to: 0.1)
            v.imageView.keyDown(with: esc)
            let first = try XCTUnwrap(window.attachedSheet)
            v.rotationBar.onCancel?()
            XCTAssertTrue(window.attachedSheet === first)
            window.endSheet(first, returnCode: .alertFirstButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
            XCTAssertTrue(v.isStraightening)
            XCTAssertEqual(v.imageView.fineDegrees, 0.1)
            v.rotationBar.onCancel?()
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertSecondButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
            XCTAssertFalse(v.isStraightening)
            XCTAssertEqual(v.imageView.fineDegrees, 0)
            XCTAssertEqual(v.imageView.rotationTurns, 1)
            v.straighten(nil)
            v.nudgeStraighten(to: 0.2)
            v.imageView.keyDown(with: esc)
            let stale = try XCTUnwrap(window.attachedSheet)
            v.finishStraighten(apply: false)
            v.imageView.beginCrop(initialAspect: .original)
            v.nudgeStraighten(to: 0.3)
            window.endSheet(stale, returnCode: .alertSecondButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
            XCTAssertTrue(v.isStraightening)
            XCTAssertEqual(v.imageView.fineDegrees, 0.3)
        }
    }

    func testRatioIsBoundToOneCropSession() throws {
        try withViewer { v, window in
            let old = CropMemory.defaults
            let domain = UUID().uuidString
            let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
            CropMemory.defaults = prefs
            defer { CropMemory.defaults = old; prefs.removePersistentDomain(forName: domain) }
            v.straighten(nil)
            for stale in [true, false] {
                v.rotationBar.debugSelectAspect(.custom)
                let alert = try XCTUnwrap(v.rotationBar.customAlert)
                v.rotationBar.debugSelectAspect(.custom)
                XCTAssertTrue(v.rotationBar.customAlert === alert)
                let fields = try XCTUnwrap(alert.accessoryView as? CustomRatioFields)
                fields.widthField.stringValue = "9"
                if stale {
                    // Simulate an editor replacement before the original sheet finishes closing.
                    v.finishStraighten(apply: false)
                    v.imageView.beginCrop(initialAspect: .original)
                    v.rotationBar.showStraighten(degrees: 0)
                }
                window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
                XCTAssertEqual(CropMemory.customWidth, stale ? 5 : 9)
                XCTAssertEqual(v.imageView.cropAspect, stale ? .original : .custom)
                if stale { v.finishStraighten(apply: false); v.straighten(nil) }
            }
        }
    }

    func testRatioRejectsReplacedPhotoAndInactiveTool() throws {
        try withViewer { v, window in
            let old = CropMemory.defaults
            let domain = UUID().uuidString
            let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
            CropMemory.defaults = prefs
            defer { CropMemory.defaults = old; prefs.removePersistentDomain(forName: domain) }
            let initial = CropMemory.customWidth
            v.straighten(nil)
            let before = v.imageView.cropAspect
            v.rotationBar.debugSelectAspect(.custom)
            let alert = try XCTUnwrap(v.rotationBar.customAlert)
            let fields = try XCTUnwrap(alert.accessoryView as? CustomRatioFields)
            fields.widthField.stringValue = "0"
            XCTAssertNil(fields.value)
            fields.widthField.stringValue = initial == 7 ? "8" : "7"
            let url = try XCTUnwrap(v.folder.current?.url)
            try Data(contentsOf: url).write(to: url, options: .atomic)
            window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
            XCTAssertEqual(CropMemory.customWidth, initial)
            XCTAssertEqual(v.imageView.cropAspect, before)
            v.finishStraighten(apply: false)
            v.rotationBar.debugSelectAspect(.custom)
            XCTAssertNil(window.attachedSheet)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        }
    }

    func testComparisonRejectsStalePanesAndRetainsActivePhoto() throws {
        try withViewer { v, _ in
            let count = NSMenuItem()
            count.tag = 9
            v.compareCount(count)
            let grid = try XCTUnwrap(v.compareView)
            let removed = try XCTUnwrap(grid.panes.last)
            removed.imageView.onMouseDown?()
            let original = removed.url
            count.tag = 2
            v.compareCount(count)
            XCTAssertEqual(v.folder.current?.url, original)
            removed.imageView.onNavigate?(1)
            XCTAssertEqual(v.folder.current?.url, original)
            let sync = NSMenuItem(title: "", action: #selector(v.toggleCompareSync(_:)), keyEquivalent: "")
            grid.panes[1].photoIndex = -1
            XCTAssertFalse(v.validateMenuItem(sync))
            v.toggleCompareSync(nil)
            _ = v.validateMenuItem(sync)
            XCTAssertEqual(sync.state, .on)
            grid.setPaneCount(0)
            XCTAssertFalse(v.validateMenuItem(sync))
            v.toggleCompareSync(nil)
            v.filmstripClicked(0, [])
            v.exitCompare()
        }
    }

    func testInfoKeepsTextNavigationUntilEscape() throws {
        try withViewer { v, window in
            v.toggleCompare4(nil)
            let pane = try XCTUnwrap(v.compareView?.panes[2].imageView)
            pane.onMouseDown?()
            let index = v.folder.index
            let info = PhotoInfo(title: "Test caption")
            let url = try XCTUnwrap(v.folder.current?.url)
            v.exifPanel.isHidden = false
            v.exifPanel.show(info, url: url, rating: 0, isVideo: false)
            let text = try XCTUnwrap(v.exifPanel.debugFirstText)
            XCTAssertTrue(window.makeFirstResponder(text))
            text.setSelectedRange(NSRange(location: 1, length: 2))
            v.exifPanel.show(info, url: url, rating: 1, isVideo: false)
            let restored = try XCTUnwrap(window.firstResponder as? InfoTextView)
            XCTAssertEqual(restored.selectedRange(), NSRange(location: 1, length: 2))
            let right = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124))
            restored.keyDown(with: right)
            XCTAssertEqual(v.folder.index, index)
            XCTAssertTrue(window.firstResponder === restored)
            restored.onEscape?()
            XCTAssertTrue(window.firstResponder === pane)
            pane.onNavigate?(1)
            XCTAssertNotEqual(v.folder.index, index)
        }
    }

    func testStartPageCancelsPendingInspection() throws {
        try withViewer { v, _ in
            v.inspect.queue.suspend()
            v.toggleHistogram(nil)
            v.toggleClipping(nil)
            XCTAssertFalse(v.inspect.histogramView.isHidden)
            v.showStartPage()
            v.showStartPage()
            v.inspect.queue.resume()
            v.inspect.queue.sync {}
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            XCTAssertTrue(v.inspect.histogramView.isHidden)
            XCTAssertNil(v.inspect.histogramView.histogram)
            XCTAssertTrue(v.inspect.showHistogram && v.inspect.showClipping)
        }
    }

    func testRejectedComparisonLeavesSingleSearchMatchMounted() throws {
        try withViewer { v, _ in
            let first = try XCTUnwrap(v.folder.current?.url)
            let engine = EpiczPhotoSearch(labelsURL: nil) { url, _ in
                .init(categories: url == first ? ["dog"] : ["cat"])
            }
            let search = try XCTUnwrap(v.mountPhotoSearch(engine: engine))
            search.submit(query: "dog", mode: .content)
            let limit = Date(timeIntervalSinceNow: 10)
            while search.status != .finished(matches: 1) && limit.timeIntervalSinceNow > 0 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
            }
            XCTAssertEqual(v.folder.items.map(\.url), [first])
            v.toggleCompare(nil)
            XCTAssertNil(v.compareView)
            XCTAssertTrue(search.isMounted)
            XCTAssertTrue(v.mountPhotoSearch() === search)
            search.reset()
            XCTAssertEqual(v.folder.count, 10)
        }
    }

    func testTemporaryModesFreezeAndReleaseSearch() throws {
        for compare in [false, true] {
            try withViewer { v, _ in
                let urls = Array(v.folder.items.prefix(3).map(\.url))
                let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
                    .init(categories: urls.contains(url) ? ["dog"] : ["cat"])
                }
                let search = try XCTUnwrap(v.mountPhotoSearch(engine: engine))
                search.submit(query: "dog", mode: .content)
                let limit = Date(timeIntervalSinceNow: 10)
                while v.folder.count != 3 && limit.timeIntervalSinceNow > 0 { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
                XCTAssertEqual(v.folder.count, 3, "compare=\(compare), mounted=\(search.isMounted), status=\(search.status)")
                guard v.folder.count == 3 else { return }
                XCTAssertEqual(v.folder.items.map(\.url), urls)
                v.filmstripClicked(0, []); v.filmstripClicked(1, .command)
                if compare { v.toggleCompare(nil) } else { v.toggleThumbnailGallery(nil) }
                XCTAssertFalse(search.isMounted)
                XCTAssertEqual(v.folder.count, 3)
                let snapshot = v.folder.cleanupSnapshot()
                if compare { v.exitCompare() } else { v.gallery.panel?.onExit?(nil) }
                XCTAssertEqual(v.folder.count, 10)
                XCTAssertEqual(Set(v.stripPicked), Set(urls.prefix(2)))
                XCTAssertEqual(snapshot()?.count, 3)
                if compare {
                    try Data(contentsOf: urls[0]).write(to: urls[0], options: .atomic)
                    XCTAssertEqual(snapshot()?.count, 2)
                }
            }
        }
    }

    func testInactiveCanvasesRejectInspectionAndBorderCommands() throws {
        try withViewer { v, _ in
            @MainActor func verify(_ border: Bool = false) {
                for action in [#selector(v.toggleHistogram(_:)), #selector(v.toggleClipping(_:)),
                               #selector(v.toggleFocusPeaking(_:)), #selector(v.toggleAFPoint(_:)), #selector(v.addBorder(_:))] {
                    XCTAssertEqual(v.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")), border && action == #selector(v.addBorder(_:)))
                }
                v.toggleHistogram(nil); v.toggleClipping(nil); v.toggleFocusPeaking(nil); v.toggleAFPoint(nil)
                XCTAssertFalse(v.inspect.showHistogram || v.inspect.showClipping || v.inspect.showPeaking || v.inspect.showAF)
                v.addBorder(nil)
                XCTAssertNil(v.border)
            }
            v.addBorder(nil)
            XCTAssertNotNil(v.border)
            verify(true)
            v.toggleThumbnailGallery(nil)
            verify()
            v.gallery.panel?.onExit?(nil)
            v.toggleCompare(nil)
            verify()
            v.exitCompare()
            v.toggleHistogram(nil)
            XCTAssertTrue(v.inspect.showHistogram)
        }
    }

    private func withViewer(_ body: (ViewerViewController, NSWindow) throws -> Void) throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        for i in 0..<10 { try jpeg.write(to: dir.appendingPathComponent("\(i).jpg")) }
        let viewer = ViewerViewController()
        let window = NSWindow(contentViewController: viewer)
        window.setContentSize(NSSize(width: 820, height: 600))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { viewer.stopFolderSession(); window.orderOut(nil) }
        XCTAssertTrue(viewer.folder.open(url: dir))
        viewer.filmstrip.collectionView.reloadData()
        viewer.view.layoutSubtreeIfNeeded()
        viewer.imageView.set(image: bitmap.cgImage, resetToFit: true, isNew: true)
        try body(viewer, window)
    }

    func testUpdatePreflightProtectsOpenToolsAndRotationWithoutReminders() throws {
        try withViewer { viewer, window in
            let remind = Straighten.remindUnsaved, target = Straighten.saveTarget
            defer { Straighten.remindUnsaved = remind; Straighten.saveTarget = target }
            Straighten.remindUnsaved = false
            Straighten.saveTarget = .ask
            var resumes = 0
            viewer.addBorder(nil)
            let border = try XCTUnwrap(viewer.border)
            let reviewBorder = try XCTUnwrap(AppDelegate.updateBlocker(in: NSApp)?.resolve)
            reviewBorder { resumes += 1 }
            XCTAssertTrue(viewer.border === border)
            viewer.closeBorder()
            viewer.straighten(nil)
            let reviewCrop = try XCTUnwrap(AppDelegate.updateBlocker(in: NSApp)?.resolve)
            reviewCrop { resumes += 1 }
            XCTAssertTrue(viewer.isStraightening)
            viewer.finishStraighten(apply: false)
            viewer.rotateCW(nil)
            let reviewRotation = try XCTUnwrap(AppDelegate.updateBlocker(in: NSApp)?.resolve)
            reviewRotation { resumes += 1 }
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertThirdButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
            XCTAssertTrue(viewer.imageView.hasPendingRotation)
            XCTAssertEqual(resumes, 0)
            viewer.imageView.resetRotation()
            XCTAssertNil(AppDelegate.updateBlocker(in: NSApp))
        }
    }

    func testCropGuardsMenusAndDirectTransitions() throws {
        try withViewer { v, _ in
            v.straighten(nil)
            XCTAssertTrue(v.isStraightening)
            let current = v.folder.current?.url
            for action in [#selector(v.toggleCompare(_:)), #selector(v.toggleCompare4(_:)),
                           #selector(v.toggleSlideshow(_:)), #selector(v.toggleCleanup(_:)),
                           #selector(v.toggleBeforeAfter(_:)), #selector(v.toggleThumbnailGallery(_:))] {
                XCTAssertFalse(v.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")), "\(action)")
            }
            v.toggleCompare(nil)
            XCTAssertNil(v.compareView)
            v.exitCompare()
            v.imageView.enterPeek()
            XCTAssertFalse(v.isPeeking)
            v.imageView.endPeek()
            v.toggleThumbnailGallery(nil)
            v.toggleBeforeAfter(nil)
            XCTAssertTrue(v.mainViewerActive && !v.gallery.active)
            v.goLast(nil)
            v.navigate(1)
            XCTAssertEqual(v.folder.current?.url, current)
            XCTAssertTrue(v.isStraightening && v.protectsEditDraft)
        }
    }

    func testHiddenImageDoesNotStartCropOrPage() throws {
        try withViewer { v, _ in
            v.toggleCompare(nil)
            XCTAssertNotNil(v.compareView)
            let current = v.folder.current?.url
            v.straighten(nil)
            XCTAssertFalse(v.isStraightening)
            v.navigate(1)
            XCTAssertEqual(v.folder.current?.url, current)
            v.exitCompare()
            v.toggleThumbnailGallery(nil)
            XCTAssertTrue(v.gallery.active)
            v.straighten(nil)
            XCTAssertFalse(v.isStraightening)
            v.gallery.panel?.onExit?(nil)
        }
    }

    func testRotationRequiresDecisionEvenWithRemindersOff() throws {
        try withViewer { v, window in
            let remind = Straighten.remindUnsaved, target = Straighten.saveTarget
            defer { Straighten.remindUnsaved = remind; Straighten.saveTarget = target }
            Straighten.saveTarget = .ask
            Straighten.remindUnsaved = false
            v.rotateCW(nil)
            v.toggleCompare(nil)
            XCTAssertNil(v.compareView)
            let sheet = try XCTUnwrap(window.attachedSheet)
            window.endSheet(sheet, returnCode: .alertThirdButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            XCTAssertTrue(v.imageView.hasPendingRotation)
            XCTAssertNil(v.compareView)
        }
    }

    func testFilmstripProtectsSelectionAndEditor() throws {
        try withViewer { v, window in
            v.filmstripClicked(0, [])
            let prior = v.filmstrip.collectionView.selectionIndexPaths
            v.straighten(nil)
            for flags: NSEvent.ModifierFlags in [[], .command, .shift] {
                v.filmstripClicked(3, flags)
                XCTAssertEqual(v.filmstrip.collectionView.selectionIndexPaths, prior)
                XCTAssertEqual(v.folder.index, 0)
                XCTAssertTrue(v.isStraightening)
            }
            v.finishStraighten(apply: false)
            let search = try XCTUnwrap(v.mountPhotoSearch())
            XCTAssertTrue(search.bar.focusSearchField())
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.string = "sunset"
            editor.setSelectedRange(NSRange(location: 1, length: 3))
            v.filmstripClicked(2, .command)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 3))
            XCTAssertEqual(v.stripPicked.count, 2)
        }
    }

    func testReplacedSourceAbortsQueuedModeAndPreservesDraft() throws {
        try withViewer { v, _ in
            let target = Straighten.saveTarget
            defer { Straighten.saveTarget = target; Straighten.profile = nil }
            Straighten.saveTarget = .copy
            let url = try XCTUnwrap(v.folder.current?.url)
            let replacement = try Data(contentsOf: url)
            Straighten.profile = { stage, _ in
                if stage == "at.2bgStart" { try? replacement.write(to: url, options: .atomic) }
            }
            v.rotateCW(nil)
            v.toggleCompare(nil)
            XCTAssertTrue(v.isProcessing)
            let limit = Date(timeIntervalSinceNow: 3)
            while v.isProcessing && limit.timeIntervalSinceNow > 0 { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
            XCTAssertFalse(v.isProcessing)
            XCTAssertNil(v.compareView)
            XCTAssertTrue(v.imageView.hasPendingRotation)
            XCTAssertEqual(v.folder.current?.url, url)
        }
    }

    func testRotationExplainsReplacementBeforeModeChange() throws {
        try withViewer { v, window in
            let original = try XCTUnwrap(v.folder.current?.url)
            v.rotateCW(nil)
            try Data(contentsOf: original).write(to: original, options: .atomic)
            v.toggleCompare(nil)
            XCTAssertNil(v.compareView)
            XCTAssertNil(window.attachedSheet)
            XCTAssertTrue(v.imageView.hasPendingRotation)
            XCTAssertEqual(v.debugLastFlash, L10n.t("mm.retry", "窗口或文件已变化，请重新检查文件夹。"))
        }
    }

    func testFilmstripRejectsReplacementDuringDecision() throws {
        try withViewer { v, window in
            let old = Straighten.saveTarget
            defer { Straighten.saveTarget = old }
            Straighten.saveTarget = .ask
            v.filmstripClicked(0, [])
            let before = v.filmstrip.collectionView.selectionIndexPaths
            v.rotateCW(nil)
            v.filmstripClicked(0, [])
            XCTAssertNil(window.attachedSheet)
            v.filmstripClicked(2, .shift)
            let sheet = try XCTUnwrap(window.attachedSheet)
            let url = v.folder.items[2].url
            try Data(contentsOf: url).write(to: url, options: .atomic)
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.4))
            XCTAssertFalse(v.imageView.hasPendingRotation)
            XCTAssertEqual(v.folder.index, 0)
            XCTAssertEqual(v.filmstrip.collectionView.selectionIndexPaths, before)
        }
    }
}
