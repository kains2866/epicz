import AppKit
import AVKit

@MainActor
final class LibraryVideoPlayback {
    private let source: SystemLibraryProviding
    private weak var canvas: ZoomableImageView?
    private var request: Int32?
    private var generation = 0
    private var observation: NSKeyValueObservation?
    private var playbackError: NSObjectProtocol?
    private var keyMonitor: Any?
    private var playerView: LibraryVideoPlayerView?
    private(set) var status: LibraryImageStatus? { didSet { onChange?() } }
    var onChange: (() -> Void)?
    var onPlayerKey: ((NSEvent) -> Bool)?

    init(source: SystemLibraryProviding, canvas: ZoomableImageView) {
        self.source = source
        self.canvas = canvas
    }

    var isSupported: Bool { source is LibraryVideoProviding }

    func toggle(_ item: LibraryImageItem, isCurrent: @escaping () -> Bool) {
        if let player = playerView?.player {
            if player.timeControlStatus == .paused {
                let duration = player.currentItem?.duration.seconds ?? 0
                if duration > 0, player.currentTime().seconds >= duration { player.seek(to: .zero) }
                player.play()
            } else {
                player.pause()
            }
        } else if status != nil {
            stop()
        } else {
            prepare(item, network: false, isCurrent: isCurrent)
        }
    }

    func performStatusAction(for item: LibraryImageItem, isCurrent: @escaping () -> Bool) {
        switch status {
        case .cloud: prepare(item, network: true, isCurrent: isCurrent)
        case .failure(let network): prepare(item, network: network, isCurrent: isCurrent)
        case .loading, .downloading: stop()
        default: break
        }
    }

    private func prepare(_ item: LibraryImageItem, network: Bool, isCurrent: @escaping () -> Bool) {
        guard let provider = source as? LibraryVideoProviding else { return }
        stop()
        let generation = generation
        status = network ? .downloading(0) : .loading
        let token = provider.requestVideo(item, network: network) { [weak self] value in
            guard let self, self.generation == generation, network, value.isFinite, isCurrent() else { return }
            self.status = .downloading(Int((min(1, max(0, value)) * 100).rounded()))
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
        view.menu = canvas.menu
        view.translatesAutoresizingMaskIntoConstraints = false
        view.controlsStyle = .inline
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
                  let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                  self.onPlayerKey?(event) == true else { return event }
            return nil
        }
        status = .ready
        player.play()
    }

    func stop() {
        generation += 1
        if let token = request {
            request = nil
            source.cancel(token)
        }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let playbackError { NotificationCenter.default.removeObserver(playbackError) }
        playbackError = nil
        observation = nil
        if let view = playerView {
            playerView = nil
            if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) {
                window.makeFirstResponder(canvas)
            }
            view.player?.pause()
            view.player?.replaceCurrentItem(with: nil)
            view.player = nil
            view.removeFromSuperview()
        }
        if status != nil { status = nil }
    }
}

private final class LibraryVideoPlayerView: AVPlayerView {
    weak var canvas: ZoomableImageView?

    override func menu(for event: NSEvent) -> NSMenu? { menu }
    override func scrollWheel(with event: NSEvent) { canvas?.scrollWheel(with: event) }
}
