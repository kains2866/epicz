import AppKit
import ImageIO

/// 导出窗口（⌘S 面板、批量转换）里的预览：照片按现在的选项（长边、胶片、水印、sRGB）导出后的样子。
/// LUT 和胶片都通过 ExportOptions.effect 交给导出渲染流程。
/// 普通预览使用缩小的底图。LUT 按导出尺寸处理，再缩小显示。

/// 小小的加锁计数：后台渲染线程用它看自己是不是已经过期
private final class Counter {
    private var value = 0
    private let lock = NSLock()
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    var current: Int { lock.lock(); defer { lock.unlock() }; return value }
}

enum ExportPreviewRender {
    /// 预览底图的长边上限
    static let maxBase = 1400

    /// 这些选项里只有和画面有关的几项会影响预览；别的（元数据、文件大小）变了不用重画
    static func key(_ o: ExportOptions) -> ExportOptions {
        var k = o
        k.keepMetadata = true
        k.stripGPS = false
        k.stripSerial = false
        k.maxBytes = nil
        return k
    }

    static func image(base: CGImage, options: ExportOptions, fileName: String?, source: URL?) -> CGImage {
        (try? render(base: base, options: options, fileName: fileName, source: source)) ?? placeholder
    }

    static func render(base: CGImage, options: ExportOptions, fileName: String?, source: URL?,
                       lutStore: EpiczLUTStore? = nil, cancelled: () -> Bool = { false }) throws -> CGImage {
        guard !cancelled() else { throw CancellationError() }
        if let effect = options.effect, EpiczLUTRendering.handlesExportToken(effect) {
            let (prepared, remaining) = try ImageExporter.prepareForStages(base, options: options, source: source,
                                                                           lutStore: lutStore, preview: true, cancelled: cancelled)
            let rendered = try ImageExporter.applyStages(prepared, options: remaining, source: source,
                                                         fileName: fileName, lutStore: lutStore, preview: true, cancelled: cancelled)
            guard let display = ImageExporter.scaled(rendered.image, longEdge: maxBase) else {
                throw ExportPreviewFailure(.geometry, CocoaError(.fileWriteUnknown))
            }
            return display
        }
        let hasStage = options.effect != nil || options.watermark != nil
        var img = base
        if !hasStage, options.toSRGB, let s = ImageExporter.converted(img) { img = s }
        if let b = options.border {
            let exif = b.showExif ? (source.map(BorderExif.read) ?? BorderExif.sample) : nil
            let previewEdge = min(maxBase, options.maxLongEdge ?? maxBase)
            guard let result = b.render(img, choice: .preset(previewEdge), exif: exif) else {
                throw ExportPreviewFailure(.geometry, CocoaError(.fileWriteUnknown))
            }
            img = result
        } else if let edge = options.maxLongEdge, edge < max(img.width, img.height) {
            guard let result = ImageExporter.scaled(img, longEdge: edge) else {
                throw ExportPreviewFailure(.geometry, CocoaError(.fileWriteUnknown))
            }
            img = result
        }
        guard hasStage else { return img }
        return try ImageExporter.applyStages(img, options: options, source: source, fileName: fileName,
                                            lutStore: lutStore, preview: true, cancelled: cancelled).image
    }

    /// 真正导出的像素尺寸（按底图的比例换算到原图，再套长边限制）
    static func outputSize(base: CGSize, fullScale: Double, maxLongEdge: Int?) -> (w: Int, h: Int) {
        var w = (Double(base.width) * fullScale).rounded(), h = (Double(base.height) * fullScale).rounded()
        if let edge = maxLongEdge, Double(edge) < max(w, h) {
            let s = Double(edge) / max(w, h)
            w = (w * s).rounded(); h = (h * s).rounded()
        }
        return (max(1, Int(w)), max(1, Int(h)))
    }

    /// 没有照片时的底图（和水印编辑窗口一样的示意图）
    static var placeholder: CGImage { WatermarkEditor.placeholderImage() }
}

final class ExportPreviewPane: NSView {
    struct Encoding: Equatable {
        let uti: String
        let quality: Double
        let batchIndex: Int?
    }

    struct PhotoSource {
        let url: URL
        let turns: Int
        let degrees: Double
        let crop: Straighten.CropSpec?
        let version: Straighten.SaveSource?

        init(url: URL, turns: Int = 0, degrees: Double = 0, crop: Straighten.CropSpec? = nil) {
            self.url = url
            self.turns = turns
            self.degrees = degrees
            self.crop = crop
            version = Straighten.SaveSource(url)
        }

        func decode(maxPixel: CGFloat? = nil) throws -> (image: CGImage, decodedLongEdge: Int) {
            guard let decoded = ImageLoader.decodedFull(url: url, maxPixel: maxPixel) else {
                try ExportPreviewFailure.during(.read) { try FileHandle(forReadingFrom: url).close() }
                throw ExportPreviewFailure(.decode, CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url]))
            }
            guard let image = Straighten.applied(to: decoded, turns: turns, degrees: degrees, crop: crop) else {
                throw ExportPreviewFailure(.geometry, CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url]))
            }
            return (image, max(decoded.width, decoded.height))
        }
    }

    /// Capture the panel's selected look at open time, with the photo version pinned at export start.
    struct WatermarkSource {
        let photo: PhotoSource
        let options: ExportOptions
        let lutStore: @Sendable () throws -> EpiczLUTStore?

        init(photo: PhotoSource, options: ExportOptions = ExportOptions(),
             lutStore: @escaping @Sendable () throws -> EpiczLUTStore? = { nil }) {
            self.photo = photo
            self.options = options
            self.lutStore = lutStore
        }

        func base(cancelled: () -> Bool) throws -> CGImage? {
            let usesLUT = options.effect.map(EpiczLUTRendering.handlesExportToken) == true
            guard !cancelled(), photo.version?.stillMatches == true, WatermarkEligibility.isStill(photo.url) else { return nil }
            let decoded = try photo.decode(maxPixel: usesLUT ? nil : CGFloat(ExportPreviewRender.maxBase))
            guard !cancelled(), photo.version?.stillMatches == true else { return nil }
            var unmarked = options
            unmarked.watermark = nil
            // The final sRGB conversion belongs after the editor's own mark.
            unmarked.toSRGB = false
            return try ExportPreviewRender.render(base: decoded.image, options: unmarked, fileName: nil,
                                                  source: photo.url, lutStore: usesLUT ? try lutStore() : nil,
                                                  cancelled: cancelled)
        }
    }

    var watermarkSource: WatermarkSource? {
        guard !closed, let photo else { return nil }
        return WatermarkSource(photo: photo, options: optionsProvider()) { [lutStoreProvider] in try lutStoreProvider() }
    }

    private let canvas = WatermarkPreviewView()
    private let caption = NSTextField(labelWithString: "")
    private let queue = DispatchQueue(label: "app.flipic.export.preview", qos: .userInitiated)
    private let generation = Counter()
    private let lutStoreProvider: @Sendable () throws -> EpiczLUTStore?
    private var debounce: DispatchWorkItem?

    /// 现在要用的选项（每次渲染前取）
    var optionsProvider: () -> ExportOptions = { ExportOptions() }
    var inputError: () -> ExportConfirmationError? = { nil }
    var encodingProvider: () -> Encoding? = { nil }
    /// 防抖
    var delay: TimeInterval = 0.1
    /// 照片的底图（缩小过、转好、裁好）；nil = 还在读，或者没有照片（用示意图）
    private var base: CGImage?
    private var fullScale = 1.0
    private var photo: PhotoSource?
    private var hasSource = false
    private var lastKey: (options: ExportOptions, encoding: Encoding?)?
    private var sourceLoad: AtomicFlag?
    private var sourceError: ExportPreviewFailure?
    private var sourceIsCMYK = false
    private var closed = false
    private var inflight = 0
    private var debounceScheduled = false

    // 自测用
    private(set) var lastImage: CGImage?
    private(set) var lastMillis: Double = 0
    private(set) var deliveredCount = 0
    private(set) var droppedCount = 0
    var renderHook: (() -> Void)?
    var onDelivered: (() -> Void)?
    var debugCaption: String { caption.stringValue }
    var debugCanvas: NSView { canvas }
    var debugBaseReady: Bool { base != nil }
    var debugOutputSize: (w: Int, h: Int)?
    var debugIsIdle: Bool { sourceLoad == nil && !debounceScheduled && inflight == 0 }

    /// height：预览区固定高度（nil = 随所在那一列的高度伸缩）
    convenience init(width: CGFloat, height: CGFloat? = nil, lutStore: EpiczLUTStore? = nil) {
        self.init(width: width, height: height, lutStoreProvider: { lutStore })
    }

    init(width: CGFloat, height: CGFloat? = nil, lutStoreProvider: @escaping @Sendable () throws -> EpiczLUTStore?) {
        self.lutStoreProvider = lutStoreProvider
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.plain = true
        canvas.setAccessibilityLabel(L10n.t("wm.preview", "预览"))
        canvas.setAccessibilityRole(.image)
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingTail
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.stringValue = L10n.t("wm.preview", "预览")
        addSubview(canvas)
        addSubview(caption)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            // 「预览」两个字在上面当小标题，照片紧跟在下面靠上放
            caption.topAnchor.constraint(equalTo: topAnchor),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvas.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 6),
            canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if let height { canvas.heightAnchor.constraint(equalToConstant: height).isActive = true }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 底图

    /// 设预览用的照片：旋转、拉直、裁剪按「导出为…」会用的那一份。在后台读，读完自动画一次
    func setSource(url: URL, turns: Int = 0, degrees: Double = 0, crop: Straighten.CropSpec? = nil) {
        guard !closed else { return }
        load(PhotoSource(url: url, turns: turns, degrees: degrees, crop: crop))
    }

    private func load(_ photo: PhotoSource) {
        let url = photo.url
        hasSource = true
        self.photo = photo
        base = nil
        sourceError = nil
        clearResult(L10n.t("wm.preview", "预览"))
        sourceLoad?.set()
        let load = AtomicFlag()
        sourceLoad = load
        _ = generation.next()
        queue.async { [weak self] in
            guard !load.isSet else { return }
            let props = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, CGImageSourceGetPrimaryImageIndex($0), nil) as? [String: Any] }
            let fullLong = max(props?["PixelWidth"] as? Int ?? 0, props?["PixelHeight"] as? Int ?? 0)
            guard !load.isSet else { return }
            let decoded = Result { try photo.decode(maxPixel: CGFloat(ExportPreviewRender.maxBase)) }
            let cmyk = (props?[kCGImagePropertyColorModel as String] as? String) == (kCGImagePropertyColorModelCMYK as String)
            DispatchQueue.main.async {
                guard let self, self.sourceLoad === load else { return }
                self.sourceIsCMYK = cmyk
                switch decoded {
                case .success(let value):
                    self.base = value.image
                    self.fullScale = max(1, Double(fullLong) / Double(value.decodedLongEdge))
                case .failure(let error):
                    self.sourceError = error as? ExportPreviewFailure ?? .init(.decode, error)
                }
                self.sourceLoad = nil
                self.lastKey = nil
                self.render()
            }
        }
    }

    func cancel() {
        closed = true
        _ = generation.next()
        debounce?.cancel()
        debounce = nil
        debounceScheduled = false
        sourceLoad?.set()
        sourceLoad = nil
    }

    func resume() {
        guard closed else { return }
        closed = false
        if let photo, hasSource, base == nil {
            load(photo)
        } else {
            scheduleUpdate()
        }
    }

    // MARK: - 渲染

    /// 选项变了：防抖之后重画
    func scheduleUpdate() {
        guard !closed else { return }
        _ = generation.next()
        debounce?.cancel()
        if let error = inputError() {
            debounceScheduled = false
            clearResult(error.localizedDescription)
            return
        }
        debounceScheduled = true
        let work = DispatchWorkItem { [weak self] in self?.render() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clearResult(_ message: String) {
        lastKey = nil
        lastImage = nil
        canvas.image = nil
        debugOutputSize = nil
        caption.stringValue = message
        caption.toolTip = message
    }

    private func showFailure(_ failure: ExportPreviewFailure) {
        clearResult(failure.localizedDescription)
        caption.toolTip = failure.localizedDescription + "\n" + failure.underlying.localizedDescription
    }

    /// 马上画一次（跳过防抖）。画面相关的选项没变就什么都不做
    func render(force: Bool = false) {
        guard !closed else { return }
        debounce?.cancel()
        debounce = nil
        debounceScheduled = false
        guard sourceLoad == nil else { return }
        let gen = generation.next()
        if let error = inputError() { clearResult(error.localizedDescription); return }
        if let sourceError { showFailure(sourceError); return }
        let opts = optionsProvider()
        let photo = photo
        let usesLUT = opts.effect.map(EpiczLUTRendering.handlesExportToken) == true
        if usesLUT && sourceIsCMYK { showFailure(.init(.color, EpiczLUTError.unsupportedColorSpace)); return }
        let encoding = photo != nil && usesLUT && opts.maxBytes != nil
            ? encodingProvider().flatMap { ImageExporter.isLossy($0.uti) ? $0 : nil } : nil
        let keyOptions = encoding == nil ? ExportPreviewRender.key(opts) : opts
        if !force, lastKey?.options == keyOptions, lastKey?.encoding == encoding, lastImage != nil { return }
        let source = base ?? ExportPreviewRender.placeholder
        let url = hasSource ? photo?.url : nil
        let scale = hasSource ? fullScale : 1
        let counter = generation
        let cancelled = { counter.current != gen }
        let lutStoreProvider = lutStoreProvider
        let renderHook = renderHook
        inflight += 1
        queue.async { [weak self] in
            // 排在后面的已经有新的了：这一张不用画
            if !cancelled() { renderHook?() }
            guard !cancelled() else {
                DispatchQueue.main.async { self?.droppedCount += 1; self?.inflight -= 1 }
                return
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            let result = Result {
                let input: CGImage
                let inputURL: URL?
                let captionScale: Double
                if let photo, usesLUT {
                    let decoded = try photo.decode()
                    guard !cancelled() else { throw CancellationError() }
                    input = decoded.image
                    inputURL = photo.url
                    captionScale = 1
                } else {
                    input = source
                    inputURL = url
                    captionScale = scale
                }
                let lutStore = usesLUT ? try ExportPreviewFailure.during(.filter, lutStoreProvider) : nil
                if let encoding, let inputURL {
                    var failure: ExportPreviewFailure?
                    guard let outcome = ImageExporter.encode(input, source: inputURL, uti: encoding.uti,
                                                             quality: encoding.quality, options: opts,
                                                             batchIndex: encoding.batchIndex, lutStore: lutStore,
                                                             onLUTError: { failure = .init(.filter, $0) },
                                                             onPreparationError: { failure = $0 },
                                                             preview: true, cancelled: cancelled) else {
                        throw failure ?? ExportPreviewFailure(.encode, CocoaError(.fileWriteUnknown))
                    }
                    guard !cancelled() else { throw CancellationError() }
                    let image = try ExportPreviewFailure.during(.encode) { try Self.decodePreview(outcome) }
                    return (image: image, outputSize: Optional((w: outcome.width, h: outcome.height)))
                }
                let name = inputURL?.deletingPathExtension().lastPathComponent ?? "IMG_0421"
                let image = try ExportPreviewFailure.during(.filter) {
                    try ExportPreviewRender.render(base: input, options: opts, fileName: name,
                                                   source: inputURL, lutStore: lutStore, cancelled: cancelled)
                }
                let outputSize = inputURL == nil ? nil : opts.maxLongEdge.map { edge in
                    ExportPreviewRender.outputSize(base: CGSize(width: input.width, height: input.height),
                                                   fullScale: captionScale, maxLongEdge: edge)
                }
                return (image: image, outputSize: outputSize)
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            DispatchQueue.main.async {
                guard let self else { return }
                self.inflight -= 1
                guard !cancelled() else { self.droppedCount += 1; return }
                switch result {
                case .success(let rendered):
                    self.lastKey = (keyOptions, encoding)
                    self.lastImage = rendered.image
                    self.lastMillis = ms
                    self.deliveredCount += 1
                    self.canvas.image = NSImage(cgImage: rendered.image, size: .zero)
                    self.updateCaption(outputSize: rendered.outputSize)
                    self.onDelivered?()
                case .failure(let error):
                    guard !(error is CancellationError) else { return }
                    self.showFailure(error as? ExportPreviewFailure ?? .init(.encode, error))
                }
            }
        }
    }

    private static func decodePreview(_ outcome: ImageExporter.Outcome) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(outcome.data as CFData, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let edge = min(ExportPreviewRender.maxBase, max(outcome.width, outcome.height))
        let properties: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, properties as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }

    private func updateCaption(outputSize: (w: Int, h: Int)?) {
        var text = L10n.t("wm.preview", "预览")
        debugOutputSize = outputSize
        if let outputSize {
            text += " · \(outputSize.w) × \(outputSize.h) " + L10n.t("exp.pixels", "像素")
        }
        caption.stringValue = text
        caption.toolTip = nil
    }

    /// 自测用：等到底图读完、防抖到点、排队的渲染都送到
    func debugFlush(timeout: Double = 8) {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        } while Date() < end && !debugIsIdle
    }
}

// MARK: - 多行文字框

/// 导出窗口里「本次文字」用的多行输入：约三行高，再多就滚动。回车是换行（不会触发面板上的默认按钮），Tab 跳到下一个控件
final class MultilineTextField: NSScrollView, NSTextViewDelegate {
    let textView = PlainTextView()
    /// 用户打字（或粘贴、撤销）改了内容。程序设值不触发
    var onTextChange: (() -> Void)?

    var stringValue: String {
        get { textView.string }
        set { textView.string = newValue; textView.needsDisplay = true }
    }
    var placeholderString: String? {
        get { textView.placeholder }
        set { textView.placeholder = newValue; textView.needsDisplay = true }
    }

    init(font: NSFont = .systemFont(ofSize: 13), visibleLines: Int = 3, width: CGFloat) {
        super.init(frame: .zero)
        textView.font = font
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.delegate = self
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.backgroundColor = .textBackgroundColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        let height = ceil(lineHeight * CGFloat(visibleLines)) + 8 + 4
        textView.minSize = NSSize(width: 0, height: height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        documentView = textView
        hasVerticalScroller = true
        autohidesScrollers = true
        borderType = .bezelBorder
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setAccessibilityLabel(_ label: String?) {
        super.setAccessibilityLabel(label)
        textView.setAccessibilityLabel(label)
    }

    /// 自测用：当作用户打了这些字
    func debugType(_ s: String) {
        textView.string = s
        textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
    }

    func textDidChange(_ notification: Notification) {
        textView.needsDisplay = true
        onTextChange?()
    }
}

final class PlainTextView: NSTextView {
    var placeholder: String?
    private var savedDefault: NSButtonCell?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), let placeholder, !placeholder.isEmpty else { return }
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 5)
        let rect = NSRect(x: x, y: textContainerInset.height, width: max(0, bounds.width - 2 * x), height: max(0, bounds.height - textContainerInset.height))
        NSAttributedString(string: placeholder, attributes: [.font: font ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.placeholderTextColor]).draw(in: rect)
    }

    // 回车插入换行：它是文字输入，不是「确定」
    private func isPlainReturn(_ e: NSEvent) -> Bool {
        (e.keyCode == 36 || e.keyCode == 76) && e.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, isPlainReturn(event) {
            insertNewline(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func insertNewline(_ sender: Any?) { insertNewlineIgnoringFieldEditor(sender) }
    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }

    // 编辑时让窗口暂时没有默认按钮，回车只会换行；离开再还回去
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let w = window, let cell = w.defaultButtonCell {
            savedDefault = cell
            w.defaultButtonCell = nil
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let cell = savedDefault {
            window?.defaultButtonCell = cell
            savedDefault = nil
        }
        return ok
    }
}
