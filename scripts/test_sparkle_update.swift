import AppKit

// Compiled only into the disposable test host. Production has no local URL or signing key override.
@main @MainActor
final class UpdateFixture: NSObject, NSApplicationDelegate {
    private let root = Bundle.main.bundleURL.deletingLastPathComponent()
    private var pressed = false
    private var declined = false
    private var retried = false
    private var observedError = false
    private lazy var other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    private var readySince: Date?
    private var mode = ""
    private var blockers = ["Folder edit", "Photos draft", "Live Photo", "Cleanup", "Pending write"]
    private var staleResolution: (() -> Void)?

    static func main() {
        let delegate = UpdateFixture()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Bundle.main.bundleIdentifier?.hasPrefix("org.epicz.UpdateFixture.") == true else { exit(2) }
        if UpdateChecker.currentVersion == "2.0.0" {
            precondition(UserDefaults.standard.string(forKey: "preserved") == "fixture")
            UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)
            try! Data("reopened".utf8).write(to: root.appendingPathComponent("reopened"))
            NSApp.terminate(nil)
            return
        }
        let args = CommandLine.arguments
        mode = args[1]
        if mode == "wrong-feed" { exerciseBrowserFailure() }
        if mode == "blocked" {
            AppUpdate.preflight = { [weak self] in
                guard let self, let first = self.blockers.first else { return nil }
                return AppUpdate.Blocker(reason: first) { done in
                    self.blockers.removeFirst()
                    self.staleResolution = done
                    done()
                }
            }
        }
        UserDefaults.standard.set("fixture", forKey: "preserved")
        NSApp.appearance = NSAppearance(named: mode == "cancel" ? .darkAqua : .aqua)
        let base = URL(string: args[2])!
        let archive = base.appendingPathComponent("epicz-2.0.0.zip")
        let update = UpdateChecker.Installation(version: "2.0.0", feed: base.appendingPathComponent("appcast.xml"),
                                                archive: archive, bytes: UInt64(args[3])!)
        let release = UpdateChecker.Release(version: update.version, download: base, notes: base, installation: update)
        precondition(AppUpdate.start(release))
        precondition(AppUpdate.focusCurrent())
        precondition(!AppUpdate.start(release), "Focusing a session must not accept another offer")
        let timer = Timer(timeInterval: mode == "verify-quit" ? 0.005 : 0.1, target: self, selector: #selector(inspect), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AppUpdate.deferQuitForConfirmation() { return .terminateCancel }
        if mode == "verify-quit" { precondition(pressed && !AppUpdate.inProgress) }
        if mode == "blocked", AppUpdate.inProgress { fatalError("Installed before resolving blockers") }
        if mode == "retry", !declined {
            declined = true
            AppUpdate.quitDeclined()
            return .terminateCancel
        }
        if mode == "retry" { precondition(retried) }
        return .terminateNow
    }

    private func exerciseBrowserFailure() {
        let test = UpdateProgressWindow(version: "2.0.0", onCancel: {})
        var attempts = 0, dismissals = 0
        test.failed("Fixture failure", dismiss: { dismissals += 1 }, open: { attempts += 1; return false })
        func button(_ id: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.identifier?.rawValue == id { return button }
            return view.subviews.compactMap { button(id, in: $0) }.first
        }
        let browser = button("update.browser", in: test.contentView!)!
        browser.performClick(nil)
        precondition(browser.isEnabled && attempts == 1 && dismissals == 0)
        let dismiss = button("update.dismiss", in: test.contentView!)!
        dismiss.performClick(nil)
        precondition(dismissals == 1 && !dismiss.isEnabled)
        test.close()
    }

    @objc private func inspect() {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        precondition(NSApp.modalWindow == nil, "An update must not block the application")
        if !AppUpdate.inProgress {
            if mode == "verify-quit" { return } // Only the driver's deferred quit may finish this run.
            if mode == "blocked" && pressed {
                precondition(applicationShouldTerminate(NSApp) == .terminateNow)
                NSApp.terminate(nil)
                return
            }
            guard (pressed && ["cancel", "interrupt"].contains(mode)) || observedError else { exit(4) }
            exit(0)
        }
        let windows = NSApp.windows.compactMap { $0 as? UpdateProgressWindow }.filter(\.isVisible)
        guard let window = windows.first, let content = window.contentView else { return }
        precondition(windows.count == 1)
        let views = descendants(content)
        let buttons = views.compactMap { $0 as? NSButton }.filter { !$0.isHidden && $0.isEnabled }
        let cancel = buttons.first(where: { $0.identifier?.rawValue == "update.cancel" })
        if let dismiss = buttons.first(where: { $0.identifier?.rawValue == "update.dismiss" }) {
            precondition(!observedError && ["tamper", "wrong-feed", "downgrade", "wrong-app", "broken-app"].contains(mode))
            precondition(buttons.contains { $0.identifier?.rawValue == "update.browser" })
            other.makeKeyAndOrderFront(nil)
            precondition(other.isVisible && NSApp.modalWindow == nil)
            observedError = true
            dismiss.performClick(nil)
            precondition(!window.isVisible)
            return
        }
        let indicators = views.compactMap { $0 as? NSProgressIndicator }.filter { !$0.isHidden }
        if mode == "verify-quit", !pressed,
           views.contains(where: { ($0 as? NSTextField)?.stringValue == L10n.t("update.verifying", "") }) {
            precondition(applicationShouldTerminate(NSApp) == .terminateCancel)
            let quit = views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "update.quitAfterVerification" }
            precondition(quit?.isEnabled == true && cancel?.isEnabled == true, "No choice during verification")
            pressed = true
            quit!.performClick(nil)
            precondition(applicationShouldTerminate(NSApp) == .terminateCancel)
            return
        }
        if mode == "interrupt", !pressed, let bar = indicators.first,
           !bar.isIndeterminate, bar.doubleValue > 0, bar.doubleValue < 1 {
            pressed = true
            let driver = SparkleUpdate.active!
            cancel!.performClick(nil)
            driver.showDownloadDidReceiveData(ofLength: 1024)
            driver.showDownloadDidReceiveExpectedContentLength(1)
            precondition(cancel?.isEnabled == false && bar.isHidden)
            precondition(views.contains { ($0 as? NSTextField)?.stringValue == L10n.t("update.cancelling", "Cancelling…") })
            return
        }
        guard let restart = buttons.first(where: { $0.identifier?.rawValue == "update.restart" }) else { return }
        if pressed {
            if declined && !retried {
                retried = true
                restart.performClick(nil)
                precondition(!restart.isEnabled, "Retry rearmed while an attempt was in flight")
            }
            return
        }
        guard ["cancel", "retry", "blocked"].contains(mode) else { exit(5) }
        guard let readySince else { readySince = Date(); return }
        guard Date().timeIntervalSince(readySince) > 0.35 else { return }
        precondition(indicators.count == 1)
        let bar = indicators[0]
        precondition(!bar.isIndeterminate && bar.doubleValue == bar.maxValue)
        pressed = true
        precondition(applicationShouldTerminate(NSApp) == .terminateCancel && !declined)
        precondition(!content.hasAmbiguousLayout && restart.frame.width >= restart.fittingSize.width - 1)
        if let output = ProcessInfo.processInfo.environment["EPICZ_FIXTURE_SCREENSHOTS"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let url = URL(fileURLWithPath: output).appendingPathComponent("\(mode).png")
            try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
        NSLog("Verified, ready for user choice: %@", mode)
        if mode == "blocked" {
            restart.performClick(nil)
            let resolve = views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "update.resolve" }!
            for reason in blockers.dropLast() {
                precondition(!resolve.isHidden && views.compactMap { ($0 as? NSTextField)?.stringValue }.contains(reason))
                resolve.performClick(nil)
            }
            precondition(blockers == ["Pending write"] && applicationShouldTerminate(NSApp) == .terminateCancel)
            restart.performClick(nil)
            precondition(cancel?.isEnabled == true, "An unresolved blocker must leave Cancel available")
            cancel!.performClick(nil)
            staleResolution?()
        } else if mode == "cancel" {
            cancel!.performClick(nil)
        } else { restart.performClick(nil) }
    }
}
