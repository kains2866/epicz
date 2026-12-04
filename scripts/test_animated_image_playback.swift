// Link with the Debug epicz target objects (excluding main.o) and import its module.
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import epicz

@main
@MainActor
struct AnimatedImagePlaybackTests {
    private static var failures = 0
    private static var checks = 0

    static func main() async throws {
        guard QuietTest.on else { fatalError("This test requires FLIPIC_QUIET_TEST=1") }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        QuietTest.installIfNeeded()
        UserDefaults.standard.setVolatileDomain([
            "showRecents": false, "openInPeek": false, "extDiskCacheEnabled": false
        ], forName: UserDefaults.argumentDomain)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("epicz-gif-playback-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try gif("01.gif", width: 32, in: root)
        let second = try gif("02.gif", width: 48, in: root)
        let third = try gif("03.gif", width: 64, in: root)
        let still = root.appendingPathComponent("04.png")
        try write(still, type: .png, width: 80, frames: 1)

        let (viewer, window, canvas) = host(first)
        let (_, otherWindow, otherCanvas) = host(first)
        defer { window.orderOut(nil); otherWindow.close() }
        check(await visible(canvas, width: 32), "first GIF begins playing")
        check(await visible(otherCanvas, width: 32), "second window starts playback independently")
        viewer.show(photo: second)
        check(await visible(canvas, width: 48), "navigation starts the second GIF")
        await checkFrames(canvas, width: 48, context: "GIF 1 to GIF 2")
        viewer.show(photo: third)
        check(await visible(canvas, width: 64), "navigation starts the third GIF")
        await checkFrames(canvas, width: 64, context: "GIF 2 to GIF 3")
        await checkFrames(otherCanvas, width: 32, context: "unchanged second window")
        viewer.show(photo: still)
        check(await wait { canvas.debugImage?.width == 80 && !canvas.isAnimated }, "switching to a still stops animation")
        await checkFrames(canvas, width: 80, context: "GIF to still", animated: false)
        viewer.show(photo: first)
        check(await visible(canvas, width: 32), "revisiting the first GIF starts fresh playback")
        await checkFrames(canvas, width: 32, context: "revisited GIF")
        viewer.showStartPage()
        try await Task.sleep(for: .milliseconds(180))
        check(!canvas.isAnimated && canvas.debugImage == nil, "closing the folder clears playback and blocks late frames")
        viewer.open(url: first)
        check(await visible(canvas, width: 32), "reopening the folder starts playback")
        window.close()
        check(!canvas.isAnimated, "closing its window stops the current playback even while the controller is retained")
        await checkFrames(otherCanvas, width: 32, context: "remaining window after close")

        // Allow the background decoder to queue a completion while the main actor is busy.
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        let pendingFolder = root.appendingPathComponent("pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingFolder, withIntermediateDirectories: false)
        let pending = try gif("pending.gif", width: 96, in: pendingFolder)
        let (pendingViewer, pendingWindow, pendingCanvas) = host(pending)
        usleep(120_000)
        pendingViewer.open(url: empty)
        try await Task.sleep(for: .milliseconds(280))
        check(!pendingCanvas.isAnimated && pendingCanvas.debugImage == nil,
              "opening an empty folder rejects frames from a queued GIF decode")
        pendingWindow.close()

        let sortFolder = root.appendingPathComponent("capture-dates", isDirectory: true)
        try FileManager.default.createDirectory(at: sortFolder, withIntermediateDirectories: false)
        _ = try gif("sorted.gif", width: 112, in: sortFolder)
        pendingViewer.folder.sortKey = .captureDate
        let (sortedViewer, sortedWindow, sortedCanvas) = host(sortFolder)
        check(sortedViewer.folder.needsCaptureDates, "the folder has a capture-date sort pending")
        sortedWindow.close()
        try await Task.sleep(for: .milliseconds(280))
        check(sortedViewer.folder.needsCaptureDates && !sortedCanvas.isAnimated,
              "capture-date sorting cannot restart GIF playback after window close")

        let direct = ZoomableImageView()
        let missing = root.appendingPathComponent("missing.gif")
        direct.startAnimatedPlayback(url: missing)
        direct.startAnimatedPlayback(url: second)
        check(await visible(direct, width: 48), "failure of a superseded playback leaves the new animation active")
        await checkFrames(direct, width: 48, context: "superseded decode failure")
        direct.set(image: nil, resetToFit: true, isNew: true)

        print("GIFPLAYBACK summary checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition { failures += 1 }
        print("GIFPLAYBACK \(condition ? "PASS" : "FAIL") \(message)")
    }

    private static func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(8)) }
        return condition()
    }

    private static func visible(_ canvas: ZoomableImageView, width: Int) async -> Bool {
        await wait { canvas.isAnimated && canvas.debugImage?.width == width }
    }

    private static func checkFrames(_ canvas: ZoomableImageView, width: Int, context: String, animated: Bool = true) async {
        var sizes = Set<Int>()
        var images = [CGImage]()
        for _ in 0..<36 {
            if let image = canvas.debugImage {
                sizes.insert(image.width)
                if !images.contains(where: { $0 === image }) { images.append(image) }
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
        check(sizes == [width] && (animated ? canvas.isAnimated && images.count > 1 : images.count == 1),
              "\(context) draws only the selected image (observed widths: \(sizes.sorted()))")
    }

    private static func host(_ url: URL) -> (ViewerViewController, NSWindow, ZoomableImageView) {
        let viewer = ViewerViewController()
        let window = NSWindow(contentViewController: viewer)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 720, height: 480))
        window.orderBack(nil)
        viewer.open(url: url)
        func find(_ view: NSView) -> ZoomableImageView? {
            (view as? ZoomableImageView) ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        return (viewer, window, find(viewer.view)!)
    }

    private static func gif(_ name: String, width: Int, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try write(url, type: .gif, width: width, frames: 3)
        return url
    }

    private static func write(_ url: URL, type: UTType, width: Int, frames: Int) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let isGIF = type == .gif
        if isGIF { CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary) }
        for index in 0..<frames {
            let canvas = CGContext(data: nil, width: width, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            canvas.setFillColor(CGColor(red: Double(index) * 0.4, green: 0.3, blue: 0.5, alpha: 1))
            canvas.fill(CGRect(x: 0, y: 0, width: width, height: 24))
            let delay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: Double(width) / 1_000 + 0.025]] as CFDictionary
            CGImageDestinationAddImage(destination, canvas.makeImage()!, isGIF ? delay : nil)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}
