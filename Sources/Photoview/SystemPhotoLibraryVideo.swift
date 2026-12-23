import AppKit
import AVKit

@MainActor
final class LibraryVideoPlayback {
    private let source: SystemLibraryProviding
    private weak var canvas: ZoomableImageView?
    private weak var titleBar: NSView?
    private var request: Int32?
    private var generation = 0
    let bar = VideoBar()
    private var posterDuration: Double = 0
    private var posterPosition: Double = 0
    private var volume: Float = 1
    private var timeObserver: Any?
    private var rateObservation: NSKeyValueObservation?
    private var observation: NSKeyValueObservation?
    private var playbackError: NSObjectProtocol?
    private var keyMonitor: Any?
    private var playerView: LibraryVideoPlayerView?
    func pauseForGallery() -> Bool {
        guard let player = playerView?.player else { stop(); return false }
        let resume = player.timeControlStatus != .paused
        player.pause()
        return resume
    }
    private(set) var status: LibraryImageStatus? {
        didSet {
            let showedStatusAction = bar.showsStatusAction
            switch status {
            case .loading:
                bar.showStatus((L10n.t("photoLibrary.videoLoading", "正在准备视频…"), L10n.t("alert.cancel", "取消")))
            case .cloud:
                bar.showStatus((L10n.t("photoLibrary.videoCloud", "此视频储存在 iCloud 中。"), L10n.t("photoLibrary.download", "下载以查看")))
            case .downloading(let progress):
                bar.showStatus((L10n.f("photoLibrary.downloading", "正在下载… %d%%", progress), L10n.t("alert.cancel", "取消")))
            case .failure:
                let message: String
                if case .downloading = oldValue { message = LibraryImageStatus.downloadFailureMessage }
                else { message = L10n.t("photoLibrary.videoFailure", "无法播放此视频。") }
                bar.showStatus((message, L10n.t("photoLibrary.retry", "重试")))
            default: bar.showStatus(nil)
            }
            refreshTransport()
            if (status == nil) != (oldValue == nil) || bar.showsStatusAction != showedStatusAction {
                onActivityChanged?()
            }
        }
    }
    var onActivityChanged: (() -> Void)?
    var onPlayerKey: ((NSEvent) -> Bool)?

    deinit {
        // A final reference can be released off-main. Never enqueue a dying self.
        let cleanup: @MainActor () -> Void = { [source, request, keyMonitor, playbackError, timeObserver, playerView] in
            if let request { source.cancel(request) }
            Self.detach(playerView, keyMonitor: keyMonitor, playbackError: playbackError, timeObserver: timeObserver, canvas: nil)
        }
        if Thread.isMainThread { MainActor.assumeIsolated { cleanup() } }
        else { DispatchQueue.main.async { cleanup() } }
    }

    init(source: SystemLibraryProviding, canvas: ZoomableImageView, titleBar: NSView) {
        self.titleBar = titleBar
        self.source = source
        self.canvas = canvas
        bar.isHidden = true
        bar.onSeek = { [weak self] fraction in
            guard let self else { return }
            if let player = playerView?.player { seek(player, fraction: fraction) }
            else { posterPosition = fraction }
            refreshTransport()
        }
        bar.onVolume = { [weak self] value in
            guard let self else { return }
            volume = value
            VideoPlayback.muted = false
            playerView?.player?.volume = value
            playerView?.player?.isMuted = false
            refreshTransport()
        }
        bar.onMute = { [weak self] in
            guard let self else { return }
            VideoPlayback.muted.toggle()
            playerView?.player?.isMuted = VideoPlayback.muted
            refreshTransport()
        }
    }

    func setPosterDuration(_ duration: Double?) {
        posterDuration = duration.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        if duration != nil { refreshTransport() }
    }

    private func refreshTransport() {
        let player = playerView?.player
        let duration = player?.currentItem?.duration.seconds ?? .nan
        let total = duration.isFinite ? duration : posterDuration
        let time = player?.currentTime().seconds ?? total * posterPosition
        bar.update(time: time.isFinite ? time : 0, duration: total, playing: (player?.rate ?? 0) != 0,
                   muted: player?.isMuted ?? VideoPlayback.muted, volume: volume)
    }

    private func seek(_ player: AVPlayer, fraction: Double) {
        let duration = player.currentItem?.duration.seconds ?? .nan
        let seconds = (duration.isFinite ? duration : posterDuration) * fraction
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    var isSupported: Bool { source is LibraryVideoProviding }

    func toggle(_ item: LibraryImageItem, fromTransport: Bool, isCurrent: @escaping () -> Bool) {
        if let player = playerView?.player {
            if player.timeControlStatus == .paused {
                let duration = player.currentItem?.duration.seconds ?? 0
                if duration > 0, player.currentTime().seconds >= duration { player.seek(to: .zero) }
                player.play()
            } else {
                player.pause()
            }
            refreshTransport()
        } else if status != nil {
            if fromTransport { performStatusAction(for: item, isCurrent: isCurrent) }
            else { stop() }
        } else {
            prepare(item, network: false, isCurrent: isCurrent)
        }
    }

    private func performStatusAction(for item: LibraryImageItem, isCurrent: @escaping () -> Bool) {
        switch status {
        case .cloud: prepare(item, network: true, isCurrent: isCurrent)
        case .failure(let network): prepare(item, network: network, isCurrent: isCurrent)
        case .loading, .downloading: stop()
        default: break
        }
    }

    private func prepare(_ item: LibraryImageItem, network: Bool, isCurrent: @escaping () -> Bool) {
        guard let provider = source as? LibraryVideoProviding else { return }
        generation += 1
        let generation = generation
        status = network ? .downloading(0) : .loading
        let token = provider.requestVideo(item, network: network) { [weak self] value in
            guard let self, self.generation == generation, network, isCurrent(),
                  let next = self.status?.advancingDownload(to: value) else { return }
            self.status = next
        } completion: { [weak self] result in
            guard let self, self.generation == generation, isCurrent() else { return }
            self.generation += 1
            self.request = nil
            switch result {
            case .item(let playerItem):
                if self.source.isCurrent(item) { self.present(playerItem, network: network, isCurrent: isCurrent) }
                else { self.stop() }
            case .cloud: self.status = network ? .failure(network: true) : .cloud
            case .failure: self.status = .failure(network: network)
            }
        }
        if self.generation == generation { request = token } else { source.cancel(token) }
    }

    private func present(_ item: AVPlayerItem, network: Bool, isCurrent: @escaping () -> Bool) {
        guard let canvas, let container = canvas.superview else { stop(); return }
        let player = AVPlayer(playerItem: item)
        let view = LibraryVideoPlayerView(frame: .zero)
        view.canvas = canvas
        view.titleBar = titleBar
        view.menu = canvas.menu
        view.translatesAutoresizingMaskIntoConstraints = false
        view.controlsStyle = .none
        player.volume = volume
        player.isMuted = VideoPlayback.muted
        player.actionAtItemEnd = .pause
        view.allowsVideoFrameAnalysis = false
        view.showsSharingServiceButton = false
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        view.player = player
        container.addSubview(view, positioned: .above, relativeTo: canvas)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: canvas.topAnchor),
            view.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        playerView = view
        let failed: @MainActor () -> Void = { [weak self, weak view] in
            guard let self, let view, self.playerView === view, isCurrent() else { return }
            self.stop()
            self.status = .failure(network: network)
        }
        observation = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .failed { DispatchQueue.main.async { failed() } }
        }
        playbackError = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                                 object: item, queue: .main) { _ in
            DispatchQueue.main.async { failed() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
            guard let self, let view, let window = view.window, event.window === window,
                  let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) else { return event }
            if ContextHelpPanel.dismissForKey(event, in: window) { return nil }
            return self.onPlayerKey?(event) == true ? nil : event
        }
        // The final time tick can precede AVPlayer's automatic pause at the end.
        rateObservation = player.observe(\.rate, options: .new) { [weak self, weak player] _, _ in
            DispatchQueue.main.async {
                guard let self, let player, self.playerView?.player === player else { return }
                self.refreshTransport()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.playerView?.player === player else { return }
                self.refreshTransport()
            }
        }
        if posterPosition > 0 { seek(player, fraction: posterPosition) }
        status = .ready
        player.play()
        refreshTransport()
    }

    func stop() {
        generation += 1
        if let token = request {
            request = nil
            source.cancel(token)
        }
        let view = playerView
        playerView = nil
        observation = nil
        rateObservation = nil
        Self.detach(view, keyMonitor: keyMonitor, playbackError: playbackError, timeObserver: timeObserver, canvas: canvas)
        keyMonitor = nil
        playbackError = nil
        posterPosition = 0
        timeObserver = nil
        if status != nil { status = nil }
    }

    private static func detach(_ view: LibraryVideoPlayerView?, keyMonitor: Any?, playbackError: NSObjectProtocol?,
                               timeObserver: Any?, canvas: ZoomableImageView?) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let playbackError { NotificationCenter.default.removeObserver(playbackError) }
        if let timeObserver { view?.player?.removeTimeObserver(timeObserver) }
        if let view {
            if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) {
                window.makeFirstResponder(canvas)
            }
            view.player?.pause()
            view.player?.replaceCurrentItem(with: nil)
            view.player = nil
            view.removeFromSuperview()
        }
    }
}

private final class LibraryVideoPlayerView: AVPlayerView {
    weak var canvas: ZoomableImageView?
    weak var titleBar: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let titleBar, !titleBar.isHiddenOrHasHiddenAncestor,
           titleBar.bounds.contains(titleBar.convert(point, from: superview)) { return nil }
        return super.hitTest(point)
    }

    override func menu(for event: NSEvent) -> NSMenu? { menu }
    override func scrollWheel(with event: NSEvent) { canvas?.scrollWheel(with: event) }
}
