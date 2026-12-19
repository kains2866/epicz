import AppKit
#if EPICZ_SPARKLE
import Sparkle
#endif

/// GitHub discovery owns the schedule and skip preference. Sparkle runs only after consent.
@MainActor
enum AppUpdate {
    struct Blocker {
        let reason: String
        let resolve: ((@escaping () -> Void) -> Void)?
    }

    // The standalone signed fixture injects its own blockers without linking the viewer.
    static var preflight: () -> Blocker? = { nil }

    static func quitDeclined() {
        #if EPICZ_SPARKLE
        SparkleUpdate.active?.quitDeclined()
        #endif
    }

    static var enabled: Bool {
        #if EPICZ_SPARKLE
        return true
        #else
        return false
        #endif
    }

    static func title(for release: UpdateChecker.Release) -> String {
        enabled && release.installation != nil ? L10n.t("update.now", "立即更新") : L10n.t("update.download", "下载新版")
    }

    static var inProgress: Bool {
        #if EPICZ_SPARKLE
        return SparkleUpdate.active != nil
        #else
        return false
        #endif
    }

    static func focusCurrent() -> Bool {
        #if EPICZ_SPARKLE
        if let active = SparkleUpdate.active {
            active.showUpdateInFocus()
            return true
        }
        #endif
        return false
    }

    // Sparkle can install a prepared update on any termination. Keep a normal
    // Quit from accepting it while the user is still deciding or cancelling.
    static func deferQuitForConfirmation() -> Bool {
        #if EPICZ_SPARKLE
        if SparkleUpdate.active?.waitingForConsent == true { return focusCurrent() }
        #endif
        return false
    }

    @discardableResult
    static func start(_ release: UpdateChecker.Release) -> Bool {
        if focusCurrent() { return true }
        #if EPICZ_SPARKLE
        if let installation = release.installation {
            SparkleUpdate.start(installation, manualDownload: release.download)
            return true
        }
        #endif
        return NSWorkspace.shared.open(release.download)
    }
}

#if EPICZ_SPARKLE
/// One explicit installation. The feed URL is versioned, never a mutable Latest redirect.
@MainActor
final class SparkleUpdate: NSObject, SPUUpdaterDelegate, SPUUserDriver {
    static private(set) var active: SparkleUpdate?
    private let offer: UpdateChecker.Installation
    private let manualDownload: URL
    private var updater: SPUUpdater?
    private var cancelDownload: (() -> Void)?
    private var received: UInt64 = 0
    private var expected: UInt64 = 0
    private var cancelled = false
    private var readyReply: ((SPUUserUpdateChoice) -> Void)?
    private var attempt = UUID()
    private var retryQuit: (() -> Void)?
    private var committed = false
    private var quitPending = false
    private var terminated = false
    private(set) var waitingForConsent = false
    private lazy var window = UpdateProgressWindow(version: offer.version) { [weak self] in
        guard let self, let cancel = self.cancelDownload else { return }
        self.cancelled = true
        self.cancelDownload = nil
        cancel()
    }

    private init(_ offer: UpdateChecker.Installation, manualDownload: URL) {
        self.offer = offer
        self.manualDownload = manualDownload
    }

    static func start(_ offer: UpdateChecker.Installation, manualDownload: URL) {
        if let active { active.showUpdateInFocus(); return }
        let driver = SparkleUpdate(offer, manualDownload: manualDownload)
        active = driver
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: driver)
        driver.updater = updater
        updater.userAgentString = "epicz"
        do {
            try updater.start()
            updater.checkForUpdates()
        } catch {
            driver.fail(error.localizedDescription)
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { offer.feed.absoluteString }
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool { false }
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        cancelDownload = cancellation
        window.show()
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancelDownload = nil
        guard !cancelled, state.userInitiated, item.signingValidationStatus == .succeeded,
              !item.isInformationOnlyUpdate, !item.isDeltaUpdate, item.installationType == "application",
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              offer.accepts(version: item.displayVersionString, build: item.versionString, currentBuild: build,
                            url: item.fileURL, size: item.contentLength) else {
            reply(state.stage == .installing ? .skip : .dismiss)
            if !cancelled { fail(L10n.t("update.errSignature", "更新验证失败，未安装新版。")) }
            return
        }
        if state.stage == .installing {
            showReady(toInstallAndRelaunch: reply)
        } else {
            reply(.install)
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        showUpdaterError(error, acknowledgement: acknowledgement)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if !cancelled { fail(error.localizedDescription) }
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        received = 0
        expected = offer.bytes
        cancelDownload = cancellation
        window.progress(done: 0, total: Int64(clamping: expected))
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {
        if length > 0 { expected = length }
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        window.progress(done: Int64(clamping: received), total: Int64(clamping: expected))
    }

    func showDownloadDidStartExtractingUpdate() {
        waitingForConsent = true
        cancelDownload = nil
        window.endDownload()
        window.status(L10n.t("update.verifying", "正在验证更新…"))
    }

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard Self.active === self, !cancelled, !committed, readyReply == nil else { reply(.skip); return }
        waitingForConsent = true
        readyReply = reply
        presentChoice()
    }

    private func presentChoice() {
        guard let reply = readyReply else { return }
        attempt = UUID()
        window.ready { [weak self, attempt] install in
            guard let self, self.attempt == attempt, self.readyReply != nil else { return }
            if !install { self.cancelInstallation(); return }
            // Resolve drafts before consuming Sparkle's last cancellable reply.
            if let blocker = AppUpdate.preflight() { self.showBlocker(blocker); return }
            self.readyReply = nil
            self.committed = true
            self.waitingForConsent = false
            self.quitPending = true
            reply(.install)
        }
    }

    private func cancelInstallation() {
        guard let reply = readyReply else { return }
        readyReply = nil
        attempt = UUID()
        cancelled = true
        // .dismiss could install on a later normal quit. Remain gated until teardown.
        reply(.skip)
    }

    private func showBlocker(_ blocker: AppUpdate.Blocker) {
        attempt = UUID()
        window.blocked(blocker.reason, resolve: resolution(for: blocker), recheck: { [weak self] in
            self?.recheck()
        }, abandon: { [weak self] in self?.cancelInstallation() })
    }

    private func resolution(for blocker: AppUpdate.Blocker?) -> (() -> Void)? {
        guard let resolve = blocker?.resolve else { return nil }
        return { [weak self, attempt] in
            guard let self, self.attempt == attempt else { return }
            resolve { [weak self] in
                guard let self, self.attempt == attempt, Self.active === self else { return }
                if self.committed { self.showRetry() } else { self.recheck() }
            }
        }
    }

    private func recheck() {
        guard readyReply != nil else { return }
        if let blocker = AppUpdate.preflight() { showBlocker(blocker) } else { presentChoice() }
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication retry: @escaping () -> Void) {
        guard Self.active === self, committed, !self.terminated else { return }
        self.terminated = terminated
        retryQuit = terminated ? nil : retry
        showRetry()
    }

    func quitDeclined() {
        guard committed, !terminated else { return }
        quitPending = false
        showRetry()
    }

    private func showRetry() {
        attempt = UUID()
        guard !quitPending, !terminated, let retry = retryQuit else {
            window.installing(reason: nil, resolve: nil, retry: nil)
            return
        }
        let blocker = AppUpdate.preflight()
        window.installing(reason: blocker?.reason, resolve: resolution(for: blocker)) { [weak self, attempt] in
            guard let self, self.attempt == attempt, !self.quitPending, !self.terminated else { return }
            if AppUpdate.preflight() != nil { self.showRetry(); return }
            self.quitPending = true
            self.showRetry()
            retry()
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() { window.makeKeyAndOrderFront(nil) }

    func dismissUpdateInstallation() {
        attempt = UUID()
        readyReply = nil
        retryQuit = nil
        window.close()
        cancelDownload = nil
        if Self.active === self { Self.active = nil }
        updater = nil
    }

    private func fail(_ message: String) {
        waitingForConsent = false
        window.orderOut(nil)
        let alert = NSAlert()
        alert.messageText = L10n.t("update.failedTitle", "没能自动更新")
        alert.informativeText = message
        alert.addButton(withTitle: L10n.t("update.later", "以后再说"))
        alert.addButton(withTitle: L10n.t("update.useBrowser", "用浏览器下载"))
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(manualDownload) }
        dismissUpdateInstallation()
    }
}
#endif
