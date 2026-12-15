import AppKit

// Exercise the packaged executable through its normal file-open path, without AX or screen recording.
let app = URL(fileURLWithPath: CommandLine.arguments[1]).absoluteURL.standardizedFileURL
let fm = FileManager.default
let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try fm.createDirectory(at: home.appendingPathComponent("Library/Preferences"), withIntermediateDirectories: true)
let temp = home.appendingPathComponent("tmp", isDirectory: true)
try fm.createDirectory(at: temp, withIntermediateDirectories: true)
let sample = home.appendingPathComponent("launch sample.tiff")
// Fitting the window requires the normal viewer to adopt a decoded image.
let image = NSImage(size: NSSize(width: 720, height: 360), flipped: false) { rect in
    NSColor.blue.setFill()
    rect.fill()
    return true
}
guard let data = image.tiffRepresentation else { fatalError("Cannot create launch fixture") }
try data.write(to: sample)

func launch(arguments: [String], preview: Bool) throws -> Bool {
    let viewer = Process()
    viewer.executableURL = app.appendingPathComponent("Contents/MacOS/Flipic")
    viewer.arguments = arguments
    viewer.environment = ProcessInfo.processInfo.environment.merging([
        "CFFIXED_USER_HOME": home.path, "TMPDIR": temp.path, "FLIPIC_QUIET_TEST": "1"
    ]) { _, new in new }
    try viewer.run()
    defer {
        if viewer.isRunning { viewer.terminate(); viewer.waitUntilExit() }
    }
    let start = ProcessInfo.processInfo.systemUptime
    var stableSince: TimeInterval?
    while viewer.isRunning && ProcessInfo.processInfo.systemUptime - start < 15 {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let sizes = windows.compactMap { window -> CGSize? in
            guard window[kCGWindowOwnerPID as String] as? Int32 == viewer.processIdentifier,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let width = bounds["Width"], let height = bounds["Height"], width >= 300, height >= 150 else { return nil }
            return CGSize(width: width, height: height)
        }
        let now = ProcessInfo.processInfo.systemUptime
        if sizes.count == 1, let size = sizes.first,
           preview ? abs(size.width - 2 * size.height) <= 3 : size.width >= 640 && size.height >= 420 {
            if stableSince == nil { stableSince = now }
            if now - (stableSince ?? now) >= (preview ? 0.3 : 1.5) {
                print("Release \(preview ? "image preview" : "start screen") visible at \(size)")
                return true
            }
        } else { stableSince = nil }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return false
}

let startVisible = try launch(arguments: [], preview: false)
let previewVisible = try launch(arguments: [sample.path, "-openInPeek", "YES"], preview: true)
try fm.removeItem(at: home)
guard startVisible && previewVisible else { exit(1) }
