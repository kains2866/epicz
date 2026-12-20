#if DEBUG
import AppKit

@MainActor enum VolumeRecoverySelfTest {
    private static let env = ProcessInfo.processInfo.environment
    private static var step = 0
    private static let output = URL(fileURLWithPath: env["EPICZ_OUTPUT"]!, isDirectory: true)

    static func barrier(_ command: String) async throws {
        let n = step
        step += 1
        try command.write(to: output.appendingPathComponent("\(n).request"), atomically: true, encoding: .utf8)
        let ack = output.appendingPathComponent("\(n).ack").path
        try await expect("barrier \(n) \(command)", within: 15) { FileManager.default.fileExists(atPath: ack) }
    }

    static func expect(_ name: String, within seconds: Double = 1, _ test: () -> Bool) async throws {
        let start = CACurrentMediaTime()
        while !test() {
            if CACurrentMediaTime() - start > seconds {
                throw NSError(domain: "Recovery", code: 1, userInfo: [NSLocalizedDescriptionKey: name])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        print("PASS", name, CACurrentMediaTime() - start)
        fflush(stdout)
    }

    static func run() async -> Never {
        do {
            let slot = URL(fileURLWithPath: env["EPICZ_SLOT"]!, isDirectory: true)
            let other = URL(fileURLWithPath: env["EPICZ_OTHER"]!, isDirectory: true)
            let window = ViewerWindowController()
            let viewer = window.contentViewController as! ViewerViewController
            window.window?.alphaValue = 0
            window.window?.orderBack(nil)
            var frames = 0
            viewer.soakAdopted = { frames += 1 }
            viewer.open(url: slot.appendingPathComponent("photos/2.jpg"))
            try await expect("initial frame", within: 5) { frames > 0 && viewer.folder.items.count == 5 }
            for cycle in 0..<Int(env["EPICZ_CYCLES"]!)! {
                let before = frames
                viewer.zoomActual(nil)
                try await barrier("unplug")
                try await expect("preserved list") { viewer.volumeOffline && viewer.folder.items.count == 5 }
                try await barrier("wrong")
                try await expect("wrong device rejected") { viewer.volumeOffline && viewer.folder.current?.url.lastPathComponent == "2.jpg" }
                let alternate = cycle.isMultiple(of: 2)
                try await barrier(alternate ? "other" : "slot")
                NotificationCenter.default.post(name: VolumeRecovery.found,
                                                object: alternate ? other : slot)
                let expected = (alternate ? other : slot).appendingPathComponent("photos/2.jpg")
                try await expect("new frame on original device", within: 5) {
                    viewer.folder.current?.url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path && frames > before
                }
            }
            viewer.stopFolderSession()
            window.close()
            exit(0)
        } catch {
            fputs("FAIL \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
#endif
