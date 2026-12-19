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

    static func quitDeferred() {
        #if EPICZ_SPARKLE
        SparkleUpdate.active?.quitDeferred()
        #endif
    }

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
        if let driver = SparkleUpdate.active, driver.holdsQuit {
            driver.showUpdateInFocus()
            return true
        }
        #endif
        return false
    }

    @discardableResult
    static func start(_ release: UpdateChecker.Release) -> Bool {
        if focusCurrent() { return false }
        #if EPICZ_SPARKLE
        if let installation = release.installation {
            return SparkleUpdate.start(installation, manualDownload: release.download)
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
    private enum Phase { case checking, downloading, verifying, ready, cancelling, installing, failed, finished }
    private enum Cancellation { case stay, quit }
    private var phase = Phase.checking
    private var cancellation: Cancellation?
    private var cancelled: Bool { cancellation != nil }
    var holdsQuit: Bool { phase == .verifying || phase == .ready || phase == .cancelling }
    private var readyReply: ((SPUUserUpdateChoice) -> Void)?
    private var attempt = UUID()
    private var retryQuit: (() -> Void)?
    private var errorAcknowledgement: (() -> Void)?
    private var showingError = false
    private enum QuitState { case available, retrySent, deferred }
    private var quitState = QuitState.available
    private var terminated = false
    private lazy var window = UpdateProgressWindow(version: offer.version) { [weak self] in
        self?.cancelTransfer()
    }

    private func cancelTransfer() {
        guard phase == .checking || phase == .downloading else { return }
        let cancel = cancelDownload
        cancellation = .stay
        phase = .cancelling
        cancelDownload = nil
        window.cancelling()
        cancel?()
    }

    private init(_ offer: UpdateChecker.Installation, manualDownload: URL) {
        self.offer = offer
        self.manualDownload = manualDownload
    }

    #if EPICZ_UPDATE_FIXTURE
    static func fixture(_ offer: UpdateChecker.Installation, _ url: URL) -> SparkleUpdate {
        precondition(active == nil)
        let driver = SparkleUpdate(offer, manualDownload: url)
        active = driver
        return driver
    }
    #endif

    static func start(_ offer: UpdateChecker.Installation, manualDownload: URL) -> Bool {
        if let active { active.showUpdateInFocus(); return false }
        let driver = SparkleUpdate(offer, manualDownload: manualDownload)
        active = driver
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: driver)
        driver.updater = updater
        updater.userAgentString = "epicz"
        do {
            try updater.start()
            updater.checkForUpdates()
            return true
        } catch {
            driver.fail(error.localizedDescription)
            return false
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { offer.feed.absoluteString }
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem) -> Bool { false }
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        guard phase == .checking else { return }
        cancelDownload = cancellation
        window.show()
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard Self.active === self, phase == .checking || phase == .cancelling else {
            reply(state.stage == .installing ? .skip : .dismiss)
            return
        }
        cancelDownload = nil
        guard !cancelled, state.userInitiated, item.signingValidationStatus == .succeeded,
              !item.isInformationOnlyUpdate, !item.isDeltaUpdate, item.installationType == "application",
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              offer.accepts(version: item.displayVersionString, build: item.versionString, currentBuild: build,
                            url: item.fileURL, size: item.contentLength) else {
            if !cancelled { fail(L10n.t("update.errSignature", "更新验证失败，未安装新版。")) }
            reply(state.stage == .installing ? .skip : .dismiss)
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
        guard Self.active === self, !cancelled, !showingError else { acknowledgement(); return }
        errorAcknowledgement = acknowledgement
        fail(error.localizedDescription)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        // A cancel can arrive after accepting the offer but before this callback.
        if phase == .cancelling { cancellation(); return }
        guard phase == .checking else { return }
        phase = .downloading
        received = 0
        expected = offer.bytes
        cancelDownload = cancellation
        window.progress(done: 0, total: Int64(clamping: expected))
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {
        guard phase == .downloading else { return }
        if length > 0 { expected = length }
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard phase == .downloading else { return }
        received += min(length, UInt64.max - received)
        window.progress(done: Int64(clamping: received), total: Int64(clamping: expected))
    }

    func showDownloadDidStartExtractingUpdate() {
        guard Self.active === self, phase == .checking || phase == .downloading else { return }
        phase = .verifying
        cancelDownload = nil
        window.verifying { [weak self] quit in
            guard let self, self.phase == .verifying else { return }
            self.cancellation = quit ? .quit : .stay
            self.window.verificationCancelled(quit: quit) { [weak self] in self?.cancellation = .stay }
        }
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        guard phase == .verifying, !cancelled else { return }
        window.verificationProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard Self.active === self, phase == .verifying || phase == .checking || phase == .downloading else {
            reply(.skip)
            return
        }
        phase = .ready
        readyReply = reply
        if cancelled { cancelInstallation(); return }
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
            self.phase = .installing
            self.showRetry()
            reply(.install)
        }
    }

    private func cancelInstallation() {
        guard let reply = readyReply else { return }
        readyReply = nil
        attempt = UUID()
        phase = .cancelling
        if cancellation == nil { cancellation = .stay }
        window.cancelling()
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
                if self.phase == .installing { self.showRetry() } else { self.recheck() }
            }
        }
    }

    private func recheck() {
        guard readyReply != nil else { return }
        if let blocker = AppUpdate.preflight() { showBlocker(blocker) } else { presentChoice() }
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication retry: @escaping () -> Void) {
        guard Self.active === self, phase == .installing, !self.terminated else { return }
        self.terminated = terminated
        retryQuit = terminated ? nil : retry
        if quitState == .retrySent { quitState = .available }
        showRetry()
    }

    func quitDeferred() {
        guard phase == .installing, !terminated else { return }
        quitState = .deferred
        showRetry()
    }

    func quitDeclined() {
        guard phase == .installing, !terminated else { return }
        quitState = .available
        showRetry()
    }

    private func showRetry() {
        attempt = UUID()
        guard !terminated else {
            window.installing(reason: nil, resolve: nil, retry: nil)
            return
        }
        let blocker = AppUpdate.preflight()
        guard quitState == .available, let retry = retryQuit else {
            window.installing(reason: blocker?.reason, resolve: resolution(for: blocker), retry: nil, waiting: true)
            return
        }
        window.installing(reason: blocker?.reason, resolve: resolution(for: blocker)) { [weak self, attempt] in
            guard let self, self.attempt == attempt, self.quitState == .available, !self.terminated else { return }
            if AppUpdate.preflight() != nil { self.showRetry(); return }
            self.quitState = .retrySent
            self.showRetry()
            // A quit Apple event can be intercepted before AppKit calls the delegate.
            // Only unlock a lost signal. A deferred AppKit reply owns its entire wait.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, attempt = self.attempt] in
                guard let self, self.attempt == attempt, self.quitState == .retrySent else { return }
                self.quitDeclined()
            }
            retry()
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() { window.makeKeyAndOrderFront(nil) }

    func dismissUpdateInstallation() {
        guard Self.active === self, phase != .finished else { return }
        // Rejecting an offer can synchronously end the Sparkle session before
        // the user has read the error. Keep only our error presentation alive.
        if showingError {
            if errorAcknowledgement == nil { updater = nil }
            return
        }
        phase = .finished
        attempt = UUID()
        readyReply = nil
        retryQuit = nil
        window.close()
        cancelDownload = nil
        Self.active = nil
        updater = nil
        if cancellation == .quit {
            DispatchQueue.main.async {
                guard Self.active == nil else { return }
                NSApp.terminate(nil)
            }
        }
    }

    private func fail(_ message: String) {
        guard Self.active === self, !showingError else { return }
        phase = .failed
        attempt = UUID()
        readyReply = nil
        cancelDownload = nil
        retryQuit = nil
        showingError = true
        window.failed(message) { [weak self] in
            guard let self, self.showingError else { return }
            self.showingError = false
            let acknowledge = self.errorAcknowledgement
            self.errorAcknowledgement = nil
            if let acknowledge {
                self.window.orderOut(nil)
                acknowledge() // Sparkle owns dismissal, including synchronous reentry.
            } else {
                self.dismissUpdateInstallation()
            }
        } open: { [manualDownload] in
            // Use only the DMG that passed UpdateChecker's exact release validation.
            NSWorkspace.shared.open(manualDownload)
        }
    }
}
#endif
