import AppKit

// Exercise the packaged executable through its normal file-open path, without AX or screen recording.
let app = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try fm.createDirectory(at: home.appendingPathComponent("Library/Preferences"), withIntermediateDirectories: true)
let temp = home.appendingPathComponent("tmp", isDirectory: true)
try fm.createDirectory(at: temp, withIntermediateDirectories: true)
let sample = home.appendingPathComponent("launch sample.tiff")
let icon = app.appendingPathComponent("Contents/Resources/Flipic.icns")
guard let data = NSImage(contentsOf: icon)?.tiffRepresentation else { fatalError("Missing app icon") }
try data.write(to: sample)

let viewer = Process()
viewer.executableURL = app.appendingPathComponent("Contents/MacOS/Flipic")
viewer.arguments = [sample.path]
viewer.environment = ProcessInfo.processInfo.environment.merging([
    "CFFIXED_USER_HOME": home.path, "TMPDIR": temp.path, "FLIPIC_QUIET_TEST": "1",
    "BENCH_TRACE": "1", "NSUnbufferedIO": "YES"
]) { _, new in new }
let trace = temp.appendingPathComponent("trace")
try Data().write(to: trace)
let output = try FileHandle(forWritingTo: trace)
viewer.standardOutput = output
let start = ProcessInfo.processInfo.systemUptime
try viewer.run()
func checkLaunch() throws -> Bool {
    while viewer.isRunning && ProcessInfo.processInfo.systemUptime - start < 15 {
        let log = try String(contentsOf: trace, encoding: .utf8)
        if log.split(separator: "\n").contains(where: { $0.hasPrefix("BENCHTRACE") && $0.hasSuffix(" sharp") }) {
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
            if windows?.contains(where: { $0[kCGWindowOwnerPID as String] as? Int32 == viewer.processIdentifier }) == true {
                print("Release window and sharp image in \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
                return true
            }
        }
        Thread.sleep(forTimeInterval: 0.025)
    }
    return false
}
let passed = (try? checkLaunch()) == true
if !passed {
    let log = (try? String(contentsOf: trace, encoding: .utf8)) ?? ""
    let sharp = log.split(separator: "\n").contains { $0.hasPrefix("BENCHTRACE") && $0.hasSuffix(" sharp") }
    let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
    let onscreen = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let ownWindows = all.filter { $0[kCGWindowOwnerPID as String] as? Int32 == viewer.processIdentifier }
    let ownOnscreen = onscreen.filter { $0[kCGWindowOwnerPID as String] as? Int32 == viewer.processIdentifier }
    print("No viewer window with a sharp image. Running: \(viewer.isRunning), sharp: \(sharp), trace lines: \(log.split(separator: "\n").count), windows: \(ownWindows.count), on screen: \(ownOnscreen.count), desktop windows: \(onscreen.count)")
    for line in log.split(separator: "\n") where line.hasPrefix("BENCHTRACE") {
        print(line)
    }
}
if viewer.isRunning { viewer.terminate(); viewer.waitUntilExit() }
try output.close()
try fm.removeItem(at: home)
guard passed, viewer.terminationReason == .uncaughtSignal, viewer.terminationStatus == SIGTERM else { exit(1) }
