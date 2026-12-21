import AppKit
import AVFoundation
import os

/// 文件夹里的视频：只认系统自己能播的 MP4 / MOV / M4V，用 AVFoundation 播放，不带任何解码库。
/// 实况照片配套的同名 MOV 不单独显示
enum Video {
    static let extensions: Set<String> = ["mp4", "mov", "m4v"]

    static func isVideo(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
    static func isVideoName(_ name: String) -> Bool { extensions.contains((name as NSString).pathExtension.lowercased()) }

    /// 设置里「在文件夹里显示视频」，默认开
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "showVideos") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showVideos") }
    }

    struct Meta {
        let size: CGSize
        let duration: Double
        let playable: Bool
    }

    private struct MetadataCache {
        final class Entry {
            let value: Meta
            init(_ value: Meta) { self.value = value }
        }
        let values = NSCache<NSURL, Entry>()
        init() { values.countLimit = 4000 }
        var generation: UInt64 = 0
    }
    private static let metas = OSAllocatedUnfairLock(initialState: MetadataCache())
    private static let readTimeout: TimeInterval = 30

    static func cachedMeta(_ url: URL) -> Meta? {
        metas.withLock { $0.values.object(forKey: url as NSURL)?.value }
    }

    static func forget(_ url: URL) {
        guard isVideo(url) else { return }
        metas.withLock {
            $0.generation &+= 1
            $0.values.removeObject(forKey: url as NSURL)
        }
    }

    /// 画面尺寸（按拍摄方向转正）、时长、这台 Mac 能不能播。会读文件头，别在主线程调
    ///
    /// 调用方都在 GCD 后台队列上（`ImageLoader` 的缩略图、首屏、全图入口）。同步的 `tracks`、`duration`、
    /// `isPlayable` 自 macOS 13 弃用，Swift 没有非弃用的同步替代，所以在调用方线程上等待一个
    /// detached task 跑异步 `load`。等待发生在 GCD 线程，不占 Swift 协作池。
    static func meta(_ url: URL) -> Meta? {
        if let hit = cachedMeta(url) { return hit }
        return blockingMeta(url, timeout: readTimeout, load: { url in await loadMeta(url) })
    }

    static func blockingMeta(_ url: URL, timeout: TimeInterval, load: @escaping @Sendable (URL) async -> Meta?) -> Meta? {
        let semaphore = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Meta?>(initialState: nil)
        let task = Task.detached(priority: .userInitiated) {
            let meta = await load(url)
            result.withLock { $0 = meta }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            task.cancel()
            return nil
        }
        return result.withLock { $0 }
    }

    /// Asynchronous `meta(_:)` for callers on a Swift concurrency path. Shares the cache.
    static func meta(_ url: URL) async -> Meta? {
        if let hit = cachedMeta(url) { return hit }
        return await loadMeta(url)
    }

    private static func loadMeta(_ url: URL) async -> Meta? {
        let generation = metas.withLock { $0.generation }
        let asset = AVURLAsset(url: url)
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first else { return nil }
        guard let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let duration = try? await asset.load(.duration) else { return nil }
        let assetPlayable = (try? await asset.load(.isPlayable)) ?? false
        let trackPlayable = (try? await track.load(.isPlayable)) ?? false
        let r = CGRect(origin: .zero, size: natural).applying(transform)
        let m = Meta(size: CGSize(width: abs(r.width).rounded(), height: abs(r.height).rounded()),
                     duration: duration.seconds.isFinite ? duration.seconds : 0,
                     playable: assetPlayable && trackPlayable)
        guard !Task.isCancelled else { return nil }
        metas.withLock {
            if $0.generation == generation { $0.values.setObject(MetadataCache.Entry(m), forKey: url as NSURL) }
        }
        return m
    }

    /// 第一帧（按拍摄方向转正）；maxPixel 为 nil 时原尺寸。会解码，别在主线程调
    ///
    /// 调用方都在 GCD 后台队列上（胶片条 OperationQueue、DiskIO、导出）。`copyCGImage(at:)` 自 macOS 15
    /// 弃用，改用回调式生成并在同一个 GCD 线程上等待；不占用 Swift 协作线程池。
    static func poster(_ url: URL, maxPixel: CGFloat?, isCancelled: () -> Bool = { false }) -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        if let maxPixel { gen.maximumSize = CGSize(width: maxPixel, height: maxPixel) }
        // 第一帧常是全黑，往后取一点；短视频取不到就回到开头
        let deadline = DispatchTime.now() + readTimeout
        for t in [0.1, 0] {
            guard !isCancelled() else {
                gen.cancelAllCGImageGeneration()
                return nil
            }
            let semaphore = DispatchSemaphore(value: 0)
            let result = OSAllocatedUnfairLock<CGImage?>(initialState: nil)
            gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: t, preferredTimescale: 600))]) { _, image, _, _, _ in
                result.withLock { $0 = image }
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + 0.05) != .success {
                if isCancelled() || DispatchTime.now() >= deadline {
                    gen.cancelAllCGImageGeneration()
                    return nil
                }
            }
            guard !isCancelled() else { return nil }
            if let image = result.withLock({ $0 }) { return image }
        }
        return nil
    }

    /// 文件名列表里去掉实况照片配套的 MOV（同名的 HEIC / JPG 在，这个 MOV 就跟着照片走）
    static func dropLiveCompanions(_ urls: [URL]) -> [URL] {
        let stills = Set(urls.filter { ["heic", "heif", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .map { $0.deletingPathExtension().path.lowercased() })
        return urls.filter { !($0.pathExtension.lowercased() == "mov" && stills.contains($0.deletingPathExtension().path.lowercased())) }
    }

    static func timeText(_ s: Double) -> String {
        let t = Int(exactly: s.rounded(.down)).map { max($0, 0) } ?? 0
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

private final class VideoTransportButton: NSButton {
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, [36, 49, 76].contains(event.keyCode) {
            if !event.isARepeat { performClick(self) }
        } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
        return sendAction(action, to: target)
    }
}

/// 看视频时屏幕底部的细控制条：播放 / 暂停、进度（可拖）、时间、静音。画面放在照片图层里，缩放和平移跟照片一样
final class VideoBar: NSVisualEffectView {
    weak var focusFallback: NSView?
    var onToggle: (() -> Void)?
    var onSeek: ((Double) -> Void)?
    var onMute: (() -> Void)?
    var onVolume: ((Float) -> Void)?
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)

    private let playButton = VideoTransportButton()
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let muteButton = VideoTransportButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var playIconWidth = playButton.widthAnchor.constraint(equalToConstant: 22)

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        for b in [playButton, muteButton] {
            b.isBordered = false
            b.bezelStyle = .regularSquare
            b.imagePosition = .imageOnly
            b.contentTintColor = .labelColor
            b.target = self
        }
        playButton.action = #selector(togglePressed)
        muteButton.action = #selector(mutePressed)
        playButton.toolTip = L10n.t("video.playTip", "播放 / 暂停（回车）")
        muteButton.toolTip = L10n.t("video.muteTip", "静音")
        playButton.identifier = NSUserInterfaceItemIdentifier("video.play")
        playButton.setAccessibilityLabel(playButton.toolTip)
        muteButton.setAccessibilityLabel(muteButton.toolTip)
        slider.identifier = NSUserInterfaceItemIdentifier("video.position")
        slider.setAccessibilityLabel(L10n.t("video.position", "播放位置"))
        volumeSlider.identifier = NSUserInterfaceItemIdentifier("video.volume")
        volumeSlider.toolTip = L10n.t("video.volume", "音量")
        volumeSlider.setAccessibilityLabel(volumeSlider.toolTip)
        volumeSlider.controlSize = .small
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeMoved)
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.isContinuous = true
        slider.controlSize = .small
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor

        statusLabel.isHidden = true
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.maximumNumberOfLines = 2
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [playButton, statusLabel, slider, timeLabel, muteButton, volumeSlider])
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 34),
            widthAnchor.constraint(equalToConstant: 420),
            playIconWidth,
            muteButton.widthAnchor.constraint(equalToConstant: 22),
            volumeSlider.widthAnchor.constraint(equalToConstant: 64),
        ])
        update(time: 0, duration: 0, playing: false, muted: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isHidden: Bool {
        willSet {
            if newValue, let window, let focused = window.firstResponder as? NSView, focused.isDescendant(of: self) {
                window.makeFirstResponder(focusFallback)
            }
        }
    }

    private var dragging = false

    private var shownIcons: (Bool, Bool)?

    var showsStatusAction: Bool { !statusLabel.isHidden }

    func showStatus(_ status: (message: String, action: String)?) {
        let playback = status == nil
        if statusLabel.isHidden != playback {
            if !playback, let window, let focused = window.firstResponder as? NSView, focused.isDescendant(of: self), focused !== playButton {
                window.makeFirstResponder(playButton)
            }
            for view in [slider, timeLabel, muteButton, volumeSlider] as [NSView] { view.isHidden = !playback }
            statusLabel.isHidden = playback
            playIconWidth.isActive = playback
            playButton.imagePosition = playback ? .imageOnly : .noImage
            playButton.bezelStyle = playback ? .regularSquare : .rounded
            playButton.isBordered = !playback
        }
        statusLabel.stringValue = status?.message ?? ""
        statusLabel.toolTip = status?.message
        playButton.title = status?.action ?? ""
        playButton.toolTip = status?.action ?? L10n.t("video.playTip", "播放 / 暂停（回车）")
        playButton.setAccessibilityLabel(playButton.toolTip)
    }

    func update(time: Double, duration: Double, playing: Bool, muted: Bool, volume: Float = 1) {
        slider.isEnabled = duration > 0
        volumeSlider.floatValue = muted ? 0 : volume
        if shownIcons.map({ $0 != (playing, muted) }) ?? true {
            shownIcons = (playing, muted)
            playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: nil)
            muteButton.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: nil)
        }
        if !dragging { slider.doubleValue = duration > 0 ? time / duration : 0 }
        let text = Video.timeText(time) + " / " + Video.timeText(duration)
        if timeLabel.stringValue != text { timeLabel.stringValue = text }
    }

    @objc private func togglePressed() { onToggle?() }
    @objc private func mutePressed() { onMute?() }
    @objc private func volumeMoved() { onVolume?(volumeSlider.floatValue) }

    @objc private func sliderMoved() {
        let type = NSApp.currentEvent?.type
        dragging = type == .leftMouseDragged || type == .leftMouseDown
        onSeek?(slider.doubleValue)
        if type == .leftMouseUp { dragging = false }
    }
}

/// 看图窗口里当前这段视频：翻到视频时先挂上暂停的播放器（画面是第一帧，不自动播），回车播放 / 暂停。
/// 画面图层放进照片图层里，缩放、平移和照片一样；翻走、进对比或清理时拆掉
final class VideoPlayback {
    private weak var imageView: ZoomableImageView?
    let bar = VideoBar()
    private(set) var url: URL?
    private var player: AVPlayer?
    private var metadataDuration: Double = 0
    private var volume: Float = 1
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var atEnd = false
    private var readyObservation: NSKeyValueObservation?
    /// 控制条上次显示的内容：没变就不碰它（播放时每 0.1 秒来一次，别每次都换图标、重排文字）
    private var lastBarState: (Int, Double, Int, Bool, Bool)?
    /// 这台 Mac 播放不了：提示一次，回车也只是再提示
    private(set) var unplayable = false
    var onMessage: ((String) -> Void)?
    /// 挂上或拆掉播放器、开始或停止播放：看图界面据此换工具栏、收放缩略图栏
    var onActiveChange: (() -> Void)?

    static var muted: Bool {
        get { UserDefaults.standard.bool(forKey: "videoMuted") }
        set { UserDefaults.standard.set(newValue, forKey: "videoMuted") }
    }

    private let loadMetadata: @MainActor (URL) async -> Video.Meta?

    init(imageView: ZoomableImageView, loadMetadata: @escaping @MainActor (URL) async -> Video.Meta? = { await Video.meta($0) }) {
        self.loadMetadata = loadMetadata
        self.imageView = imageView
        bar.focusFallback = imageView
        bar.isHidden = true
        bar.onToggle = { [weak self] in self?.toggle() }
        bar.onSeek = { [weak self] f in self?.seek(fraction: f) }
        bar.onMute = { [weak self] in self?.toggleMute() }
        bar.onVolume = { [weak self] volume in
            guard let self, let player else { return }
            self.volume = volume
            Self.muted = false
            player.isMuted = false
            player.volume = volume
            lastBarState = nil
            refresh()
        }
    }

    /// 有视频正在播放（任何一个看图窗口）：后台的缩略图预热据此先停一停，不和视频抢盘、抢解码器。哪个线程都能读
    static var anyPlaying: Bool {
        playingLock.lock(); defer { playingLock.unlock() }
        return !playingNow.isEmpty
    }
    private static let playingLock = NSLock()
    private static var playingNow = Set<ObjectIdentifier>()
    private func setPlayingFlag(_ on: Bool) {
        Self.playingLock.lock()
        if on { Self.playingNow.insert(ObjectIdentifier(self)) } else { Self.playingNow.remove(ObjectIdentifier(self)) }
        Self.playingLock.unlock()
    }

    deinit { releasePlayer() }

    var isActive: Bool { player != nil }
    private var metadataTask: Task<Void, Never>?
    var isPlaying: Bool { (player?.rate ?? 0) != 0 }

    /// 换到 url：是视频就挂上播放器，不是就拆掉
    func show(_ url: URL?) {
        guard url != self.url else { return }
        // 视频翻到视频：中间不通知，缩略图栏和工具栏不来回闪
        let next = url.flatMap { Video.isVideo($0) ? $0 : nil }
        clear(notify: next == nil)
        // 封面还没解出来之前就定下来：视频的底不按封面颜色做
        imageView?.showingVideo = next != nil
        guard let url = next else { return }
        self.url = url
        let slow = Volumes.isSlowStorage(url)
        metadataTask = Task { @MainActor [weak self, loadMetadata] in
            guard !Task.isCancelled else { return }
            let meta = await loadMetadata(url)
            guard !Task.isCancelled else { return }
            self?.metadataTask = nil
            self?.attach(url, meta: meta, slowStorage: slow)
        }
    }

    private func attach(_ url: URL, meta: Video.Meta?, slowStorage: Bool) {
        assert(Thread.isMainThread)
        guard self.url == url, player == nil else { return }
        guard let meta, meta.playable else {
            unplayable = true
            onActiveChange?()
            onMessage?(L10n.t("video.unplayable", "这台 Mac 播放不了这个视频，可以在访达里用别的软件打开"))
            return
        }
        let item = AVPlayerItem(url: url)
        // 存储卡、移动硬盘、网络盘：多缓冲一些，读盘偶尔慢一下不卡画面（本机 SSD 用系统默认）
        if slowStorage { item.preferredForwardBufferDuration = 8 }
        let p = AVPlayer(playerItem: item)
        p.isMuted = Self.muted
        p.volume = volume
        p.actionAtItemEnd = .pause
        let layer = AVPlayerLayer(player: p)
        layer.videoGravity = .resizeAspect
        // 位置和大小跟着照片图层同一个动画走（放大的动画里不会先跳过去）；不动画的时候外面已经关了动画
        layer.actions = ["contents": NSNull(), "backgroundColor": NSNull()]
        // 第一帧真画出来之前图层是透明的，下面的封面照常显示，不闪空底；画出来以后图层不透明，封面再也露不出来
        readyObservation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { l, _ in
            DispatchQueue.main.async {
                guard l.isReadyForDisplay, l.backgroundColor == nil else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                l.backgroundColor = NSColor.black.cgColor
                CATransaction.commit()
            }
        }
        imageView?.setOverlayLayer(layer)
        metadataDuration = max(0, meta.duration)
        player = p
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] _ in
            self?.refresh()
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { [weak self, weak p] _ in
            guard let p, self?.player === p else { return }
            self?.atEnd = true
            self?.refresh()
            self?.onActiveChange?()
        }
        onActiveChange?()
        refresh()
        if playWhenReady {
            playWhenReady = false
            toggle()
        }
    }

    private func releasePlayer() {
        metadataTask?.cancel()
        metadataTask = nil
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        readyObservation = nil
        lastBarState = nil
        setPlayingFlag(false)
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    func clear(notify: Bool = true) {
        releasePlayer()
        metadataDuration = 0
        url = nil
        playWhenReady = false
        atEnd = false
        unplayable = false
        imageView?.setOverlayLayer(nil)
        bar.isHidden = true
        if notify { onActiveChange?() }
    }

    /// 视频还在后台读信息、播放器没接上时就按了播放：记下来，接上后马上播。
    /// 以前这一下被悄悄吞掉，慢一点的 Mac 或外置硬盘上第一次按播放没反应
    private var playWhenReady = false

    func toggle() {
        guard let p = player else {
            if unplayable { onMessage?(L10n.t("video.unplayable", "这台 Mac 播放不了这个视频，可以在访达里用别的软件打开")) }
            else if url != nil { playWhenReady.toggle() }
            return
        }
        if isPlaying {
            p.pause()
        } else {
            if atEnd { p.seek(to: .zero) }
            atEnd = false
            p.play()
        }
        refresh()
        onActiveChange?()
    }

    func pause() { playWhenReady = false; player?.pause(); refresh(); onActiveChange?() }

    /// 播放器暂停加载时可能还没有时长，先用后台已读到的文件时长。
    private var duration: Double {
        guard let seconds = player?.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else { return metadataDuration }
        return seconds
    }

    func seek(by seconds: Double) {
        guard let p = player else { return }
        let dur = duration
        var t = p.currentTime().seconds + seconds
        if dur > 0 { t = min(t, dur) }
        atEnd = false
        p.seek(to: CMTime(seconds: max(t, 0), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        refresh()
    }

    private func seek(fraction: Double) {
        guard let p = player else { return }
        let dur = duration
        guard dur > 0 else { return }
        atEnd = false
        p.seek(to: CMTime(seconds: dur * fraction, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        refresh()
    }

    private func toggleMute() {
        Self.muted.toggle()
        player?.isMuted = Self.muted
        refresh()
    }

    private func refresh() {
        guard let p = player else { return }
        setPlayingFlag(isPlaying)
        let dur = duration
        let seconds = p.currentTime().seconds
        let time = seconds.isFinite && seconds >= 0 && seconds < Double(Int.max) ? seconds : 0
        // 进度条按 420 点宽，千分之一足够；时间按秒显示
        let state = (Int(time), dur, dur > 0 ? Int(min(1, time / dur) * 1000) : 0, isPlaying, p.isMuted)
        if let last = lastBarState, last == state { return }
        lastBarState = state
        bar.update(time: time, duration: dur, playing: isPlaying, muted: p.isMuted, volume: p.volume)
    }

    /// 测试用：当前播放位置（秒）
    var debugTime: Double { player?.currentTime().seconds ?? -1 }
    /// 测试用：播放器（数丢帧、看缓冲设置）
    var debugPlayer: AVPlayer? { player }
}

/// 信息面板（I）里的视频信息：从文件头读，不解码画面。别在主线程调
enum VideoInfo {
    static func read(url: URL) async -> [ExifEntry] {
        let asset = AVURLAsset(url: url)
        var out: [ExifEntry] = []
        func add(_ key: String, _ zh: String, _ v: String?) {
            if let v, !v.isEmpty { out.append(ExifEntry(label: L10n.t(key, zh), value: v)) }
        }
        let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []
        let metadata = commonMetadata + ((try? await asset.load(.metadata)) ?? [])
        func string(_ ids: [String]) async -> String? {
            for id in ids {
                if let item = metadata.first(where: { $0.identifier?.rawValue == id || ($0.key as? String) == id }),
                   let value = try? await item.load(.stringValue) {
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }

        // 设备：手机和不少相机写 QuickTime 的 make / model
        let make = await string(["mdta/com.apple.quicktime.make", "com.apple.quicktime.make"])
        let model = await string(["mdta/com.apple.quicktime.model", "com.apple.quicktime.model"])
        if let model {
            add("exif.camera", "相机", (make.map { model.hasPrefix($0) } ?? false) ? model : [make, model].compactMap { $0 }.joined(separator: " "))
        }
        if let creation = try? await asset.load(.creationDate), let date = try? await creation.load(.dateValue) {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            add("exif.date", "拍摄时间", f.string(from: date))
        }
        if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
            add("video.duration", "时长", Video.timeText(duration.seconds))
        }

        if let video = (try? await asset.loadTracks(withMediaType: .video))?.first {
            if let (size, transform) = try? await video.load(.naturalSize, .preferredTransform) {
                let r = CGRect(origin: .zero, size: size).applying(transform)
                let w = Int(abs(r.width).rounded()), h = Int(abs(r.height).rounded())
                var res = "\(w) × \(h)"
                if let label = resolutionLabel(w, h) { res += " · " + label }
                add("exif.size", "尺寸", res)
            }
            if let rate = try? await video.load(.nominalFrameRate), rate > 0 {
                add("video.fps", "帧率", fpsText(Double(rate)))
            }
            if let fd = (try? await video.load(.formatDescriptions))?.first {
                var parts = [codecName(CMFormatDescriptionGetMediaSubType(fd))]
                let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
                if let bits = ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? Int, bits > 8 { parts.append(L10n.f("exif.bits", "%d 位", bits)) }
                let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String
                if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { parts.append("HDR (PQ)") }
                else if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { parts.append("HDR (HLG)") }
                add("video.codec", "视频编码", parts.joined(separator: " · "))
            }
            if let rate = try? await video.load(.estimatedDataRate), rate > 0 {
                add("video.bitrate", "码率", String(format: "%.1f Mbps", Double(rate) / 1_000_000))
            }
        }
        if let audio = (try? await asset.loadTracks(withMediaType: .audio))?.first,
           let fd = (try? await audio.load(.formatDescriptions))?.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
            var parts = [codecName(CMFormatDescriptionGetMediaSubType(fd))]
            if asbd.mSampleRate > 0 { parts.append(String(format: "%.1f kHz", asbd.mSampleRate / 1000)) }
            if asbd.mChannelsPerFrame == 1 { parts.append(L10n.t("video.mono", "单声道")) }
            else if asbd.mChannelsPerFrame == 2 { parts.append(L10n.t("video.stereo", "立体声")) }
            else if asbd.mChannelsPerFrame > 2 { parts.append(L10n.f("video.channels", "%d 声道", Int(asbd.mChannelsPerFrame))) }
            add("video.audio", "音频", parts.joined(separator: " · "))
        } else {
            add("video.audio", "音频", L10n.t("video.noAudio", "无"))
        }
        if let iso = await string(["mdta/com.apple.quicktime.location.ISO6709", "com.apple.quicktime.location.ISO6709"]),
           let entry = location(iso) { out.append(entry) }
        if let sw = await string(["mdta/com.apple.quicktime.software", "com.apple.quicktime.software"]) { add("exif.software", "软件", sw) }
        let fileSize: Int? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                continuation.resume(returning: attributes?[.size] as? Int)
            }
        }
        if let bytes = fileSize {
            out.append(ExifEntry(label: L10n.t("exif.file", "文件"),
                                 value: url.lastPathComponent + " · " + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))
        }
        return out
    }

    private static func resolutionLabel(_ w: Int, _ h: Int) -> String? {
        let short = min(w, h), long = max(w, h)
        if long >= 7600 { return "8K" }
        if long >= 3800 || short >= 2100 { return "4K" }
        if short >= 1440 { return "1440p" }
        if short >= 1080 { return "1080p" }
        if short >= 720 { return "720p" }
        return nil
    }

    private static func fpsText(_ f: Double) -> String {
        // 29.97、59.94 这类按两位小数，整数帧率不带小数
        abs(f - f.rounded()) < 0.01 ? String(format: "%.0f fps", f) : String(format: "%.2f fps", f)
    }

    private static func codecName(_ t: FourCharCode) -> String {
        let s = String(bytes: [24, 16, 8, 0].map { UInt8((t >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
        switch s {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC (H.265)"
        case "apch": return "ProRes 422 HQ"
        case "apcn": return "ProRes 422"
        case "apcs": return "ProRes 422 LT"
        case "apco": return "ProRes 422 Proxy"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        case "mp4v": return "MPEG-4"
        case "jpeg": return "Motion JPEG"
        case "aac ": return "AAC"
        case "lpcm", "sowt", "twos", "in24", "in32": return "PCM"
        case "alac": return "ALAC"
        case "ac-3": return "AC-3"
        case ".mp3": return "MP3"
        default: return s.trimmingCharacters(in: .whitespaces).uppercased()
        }
    }

    /// ISO 6709：+24.4797+118.0819+012.000/
    private static func location(_ iso: String) -> ExifEntry? {
        // 按正负号切开：每段是一个数
        var nums: [Double] = []
        var cur = ""
        for ch in iso {
            if ch == "+" || ch == "-" || ch == "/" {
                if let v = Double(cur) { nums.append(v) }
                cur = ch == "/" ? "" : String(ch)
            } else { cur.append(ch) }
        }
        if let v = Double(cur) { nums.append(v) }
        guard nums.count >= 2, abs(nums[0]) <= 90, abs(nums[1]) <= 180, !(nums[0] == 0 && nums[1] == 0) else { return nil }
        let lat = nums[0], lon = nums[1]
        var text = String(format: "%.5f° %@, %.5f° %@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W")
        if nums.count >= 3 { text += String(format: " · %.0f m", nums[2]) }
        // 在中国大陆要先换成地图用的坐标，不然「地图」里偏几百米（见 ChinaCoordinate）
        let link = ChinaCoordinate.mapsURL(latitude: lat, longitude: lon)
        return ExifEntry(label: L10n.t("exif.location", "拍摄地点"), value: text, link: link, coordinate: (lat, lon))
    }
}
