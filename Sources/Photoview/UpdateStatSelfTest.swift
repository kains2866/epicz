#if DEBUG
import AppKit

/// `Flipic --updatestattest` checks the packaged update source without making a network request.
enum UpdateStatSelfTest {
    @MainActor static func run() {
        var checks = 0
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            checks += 1
            if !ok { failures += 1 }
            print("UPDATESTAT \(ok ? "ok  " : "FAIL") \(what)")
        }
        let epiczID = "io.github.kains2866.epicz"
        check(Marks.tagName == "epicz", "identity: use the epicz Finder pick tag")
        check(Updater.acceptsIdentity(epiczID, current: epiczID), "identity: exact match")
        check(!Updater.acceptsIdentity("com.xmasdong.photoview", current: epiczID), "identity: reject upstream release")
        check(!Updater.acceptsIdentity("app.flipic.lens", current: epiczID), "identity: reject upstream identifier migration")
        check(!Updater.acceptsIdentity("", current: ""), "identity: reject missing identifiers")
        if ProcessInfo.processInfo.environment["FLIPIC_UPDATE_FEED"] == nil {
            let packaged = Bundle.main.bundleURL.pathExtension == "app"
            let expected = "https://api.github.com/repos/kains2866/epicz/releases/latest"
            check(UpdateChecker.feedURL?.absoluteString == (packaged ? expected : nil), "feed: packaged epicz releases only")
        }
        if ProcessInfo.processInfo.environment["FLIPIC_FEEDBACK_URL"] == nil {
            check(FeedbackWindowController.configuredEndpoint == nil, "feedback: no default submission server")
        }
        let suite = "epicz.update-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        check(UpdateChecker.autoCheckEnabled(defaults), "autoCheck: key unset -> on")
        defaults.set(false, forKey: "autoCheckUpdates")
        check(!UpdateChecker.autoCheckEnabled(defaults), "autoCheck: false -> off")
        defaults.removePersistentDomain(forName: suite)
        let progress = UpdateProgressWindow(version: "2.0.0", onCancel: {})
        func checkWindow(_ state: String, primary: Bool = false) {
            func buttons(_ view: NSView) -> [NSButton] {
                if view.isHidden { return [] }
                if let button = view as? NSButton { return [button] }
                return view.subviews.flatMap(buttons)
            }
            guard let content = progress.contentView else { check(false, "missing update content"); return }
            content.layoutSubtreeIfNeeded()
            let visible = buttons(content)
            check(progress.title.contains(AppInfo.name) && !progress.title.contains("Flipic"), "\(state) uses the packaged name")
            check(visible.allSatisfy { $0.frame.width >= $0.fittingSize.width - 1 }, "\(state) actions fit")
            check(visible.filter { $0.keyEquivalent == "\r" }.count == (primary && progress.isKeyWindow ? 1 : 0),
                  "\(state) default key")
        }
        checkWindow("connecting")
        progress.verifying { _ in }
        checkWindow("verifying")
        progress.ready { _ in }
        checkWindow("ready", primary: true)
        progress.blocked(L10n.f("update.draft", "请先处理「%@」中未保存的修改。", "Fixture"), resolve: {}, recheck: {}, abandon: {})
        checkWindow("blocked")
        progress.installing(reason: nil, resolve: nil, retry: {})
        checkWindow("scheduled")
        var cancelled = false
        progress.ready { cancelled = !$0 }
        func cancelButton(_ view: NSView) -> NSButton? {
            if view.identifier?.rawValue == "update.cancel" { return view as? NSButton }
            return view.subviews.lazy.compactMap(cancelButton).first
        }
        if let button = progress.contentView.flatMap(cancelButton) { _ = button.sendAction(button.action, to: button.target) }
        check(cancelled, "returning to Ready resets the Hide action to Cancel")
        progress.failed("Fixture", dismiss: {}, open: { false })
        checkWindow("failed")
        progress.close()
        if let app = NSApp.delegate as? AppDelegate {
            let controllers = (0..<3).map { _ in app.newViewerWindow() }
            defer { controllers.forEach { $0.close() } }
            let viewers = controllers.compactMap { $0.contentViewController as? ViewerViewController }
            let url = URL(fileURLWithPath: "/unused-update-fixture")
            let offer = UpdateChecker.Release(version: "2.0.0", download: url, notes: url, installation: nil)
            let newer = UpdateChecker.Release(version: "2.0.1", download: url, notes: url, installation: nil)
            let skipped = UpdateChecker.skippedVersion
            for (i, viewer) in viewers.enumerated() { viewer.showUpdateBanner(i == 2 ? newer : offer) }
            app.beginUpdate(offer, start: { _ in false })
            check(viewers.map(\.debugUpdateBannerVisible) == [true, true, true], "failed start preserves all offers")
            app.beginUpdate(offer, start: { _ in true })
            check(viewers.map(\.debugUpdateBannerVisible) == [false, false, true], "only matching offers are dismissed")
            check(skipped == UpdateChecker.skippedVersion, "starting an update never skips a version")
        } else { check(false, "missing application delegate") }
        for group in [ViewerViewController.folderWrites, SystemPhotoLibraryEditing.writes, LibraryFilePromise.writes, Trash.writes] {
            group.enter()
            let blocker = AppUpdate.preflight()
            check(blocker?.reason.isEmpty == false && blocker?.resolve == nil, "pending write prevents installation")
            check(group.wait(timeout: .now()) == .timedOut, "preflight leaves writes untouched")
            group.leave()
            check(AppUpdate.preflight() == nil, "resolved write releases the update gate")
        }
        print("UPDATESTAT checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
