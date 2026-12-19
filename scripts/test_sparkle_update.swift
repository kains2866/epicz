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
            try! Data("reopened".utf8).write(to: root.appendingPathComponent("reopened"), options: .withoutOverwriting)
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
        if mode == "blocked" { exerciseCallbacks(update, url: base) }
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
        if mode == "blocked", !declined {
            precondition(blockers == ["Pending write"])
            declined = true
            return .terminateCancel
        }
        if mode == "retry", !declined {
            declined = true
            AppUpdate.quitDeclined()
            return .terminateCancel
        }
        if mode == "retry" { precondition(retried) }
        return .terminateNow
    }

    // Drive callbacks in a deterministic order before starting the real signed upgrade.
    private func exerciseCallbacks(_ update: UpdateChecker.Installation, url: URL) {
        let preflight = AppUpdate.preflight
        defer { AppUpdate.preflight = preflight }
        var cancels = 0, skips = 0, acknowledgements = 0, installs = 0, retries = 0
        func button(_ id: String) -> NSButton {
            func find(_ view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.identifier?.rawValue == id { return button }
                return view.subviews.lazy.compactMap(find).first
            }
            let windows = NSApp.windows.compactMap { $0 as? UpdateProgressWindow }.filter(\.isVisible)
            precondition(windows.count == 1)
            return find(windows[0].contentView!)!
        }
        let verify = SparkleUpdate.fixture(update, url)
        verify.showUserInitiatedUpdateCheck { cancels += 1 }
        verify.showDownloadInitiated { cancels += 1 }
        verify.showDownloadDidStartExtractingUpdate()
        button("update.quitAfterVerification").performClick(nil)
        button("update.cancel").performClick(nil) // Stay in the app, but still cancel the update.
        verify.showReady { choice in precondition(choice == .skip); skips += 1 }
        precondition(AppUpdate.deferQuitForConfirmation() && skips == 1 && cancels == 0)
        verify.dismissUpdateInstallation()
        let failure = SparkleUpdate.fixture(update, url)
        verify.dismissUpdateInstallation()
        failure.showUpdaterError(CocoaError(.fileReadCorruptFile)) {
            precondition(SparkleUpdate.active === failure)
            acknowledgements += 1
            failure.dismissUpdateInstallation()
        }
        precondition(acknowledgements == 0)
        button("update.dismiss").performClick(nil)
        precondition(acknowledgements == 1 && !AppUpdate.inProgress)
        let download = SparkleUpdate.fixture(update, url)
        download.showUserInitiatedUpdateCheck { cancels += 1 }
        download.showDownloadInitiated { cancels += 1 }
        let cancel = button("update.cancel")
        cancel.performClick(nil)
        cancel.performClick(nil)
        download.showUpdaterError(CocoaError(.userCancelled)) { acknowledgements += 1 }
        download.dismissUpdateInstallation()
        precondition(cancels == 1 && acknowledgements == 2)
        let pending = SparkleUpdate.fixture(update, url)
        AppUpdate.preflight = { .init(reason: "Final draft", resolve: nil) }
        pending.showReady { choice in precondition(choice == .install); installs += 1 }
        button("update.restart").performClick(nil)
        let recheck = button("update.recheck")
        AppUpdate.preflight = { nil }
        recheck.performClick(nil)
        recheck.performClick(nil)
        precondition(installs == 0, "Rechecking a draft must never consent to installation")
        button("update.restart").performClick(nil)
        AppUpdate.preflight = { .init(reason: "Late write", resolve: nil) }
        pending.showInstallingUpdate(withApplicationTerminated: false) { retries += 1 }
        precondition(button("update.hide").isEnabled)
        AppUpdate.quitDeferred()
        precondition(button("update.hide").isEnabled)
        precondition(!button("update.restart").isEnabled)
        pending.quitDeclined()
        let retry = button("update.restart")
        retry.performClick(nil)
        precondition(retries == 0)
        AppUpdate.preflight = { nil }
        retry.performClick(nil)
        retry.performClick(nil)
        pending.showInstallingUpdate(withApplicationTerminated: true) { retries += 1 }
        pending.quitDeclined()
        precondition(!retry.isEnabled && retries == 1 && installs == 1)
        pending.dismissUpdateInstallation()
        NSLog("Fixture counts: skip=%d install=%d acknowledge=%d retry=%d cancellation=%d", skips, installs, acknowledgements, retries, cancels)
    }

    private func exerciseBrowserFailure() {
        let test = UpdateProgressWindow(version: "2.0.0", onCancel: {})
        var attempts = 0, dismissals = 0
        let originalHeight = test.frame.height
        test.failed(String(repeating: "Fixture failure with a long description. ", count: 9),
                    dismiss: { dismissals += 1 }, open: { attempts += 1; return false })
        precondition(test.frame.height > originalHeight)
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
                precondition(applicationShouldTerminate(NSApp) == .terminateCancel)
                precondition(!AppUpdate.inProgress && declined && blockers == ["Pending write"])
                blockers.removeAll()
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
            precondition(window.title.contains(AppInfo.name) && !buttons.contains { $0.keyEquivalent == "\r" })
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
                precondition(restart.keyEquivalent.isEmpty)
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
        precondition(window.title.contains(AppInfo.name) && window.title.contains("2.0.0"))
        precondition(restart.keyEquivalent == (window.isKeyWindow ? "\r" : ""))
        let repeated = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, characters: "\r",
                                       charactersIgnoringModifiers: "\r", isARepeat: true, keyCode: 36)!
        window.sendEvent(repeated)
        precondition(restart.isEnabled && !declined)
        if let output = ProcessInfo.processInfo.environment["EPICZ_FIXTURE_SCREENSHOTS"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let url = URL(fileURLWithPath: output).appendingPathComponent("\(mode).png")
            try! bitmap.representation(using: .png, properties: [:])!.write(to: url)
        }
        NSLog("Verified, ready for user choice: %@", mode)
        if mode == "blocked" {
            restart.performClick(nil)
            precondition(restart.keyEquivalent.isEmpty)
            let resolve = views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "update.resolve" }!
            for reason in blockers.dropLast() {
                precondition(!resolve.isHidden && views.compactMap { ($0 as? NSTextField)?.stringValue }.contains(reason))
                resolve.performClick(nil)
            }
            precondition(blockers == ["Pending write"] && applicationShouldTerminate(NSApp) == .terminateCancel)
            let recheck = descendants(content).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "update.recheck" }!
            recheck.performClick(nil)
            precondition(cancel?.isEnabled == true, "An unresolved blocker must leave Cancel available")
            cancel!.performClick(nil)
            staleResolution?()
        } else if mode == "cancel" {
            cancel!.performClick(nil)
        } else { restart.performClick(nil) }
    }
}
