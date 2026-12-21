import AppKit

/// 底部横向缩略图胶片条
final class FilmstripView: NSScrollView {
    let collectionView = FilmstripCollectionView()
    /// 常驻的细滚动条：系统的浮动滚动条不动就藏起来，看不出这一张在文件夹里大概的位置
    private let scrollBar = FilmstripScrollBar()
    /// 鼠标前进 / 后退侧键在缩略图栏上翻页：-1 上一张，+1 下一张
    var onWheelNavigate: ((Int) -> Void)?
    /// 高速甩滚缩略图栏时暂缓未命中缓存的缩略图解码，慢下来或停住后触发，只解当前可见的格子（控内存、免排队）
    var onScrollSettled: (() -> Void)?
    /// Called when a date marker on the filmstrip timeline is activated.
    var onTimelineNavigate: ((Int) -> Void)?
    private(set) var timelineGroups: [FolderDateGroup] = []
    private(set) var isFastScrolling = false
    private var lastScrollX: CGFloat = 0
    private var lastScrollTime: CFTimeInterval = 0
    // Even when programmatic scrolling resumes decoding, deliver the pending reload for skipped cells.
    private var scrollSettleWork: DispatchWorkItem?
    private var programmaticScroll = false
    private var centering: FilmstripCenterAnimation?
    private var observers: [NSObjectProtocol] = []

    // NSCollectionView asks its enclosing scroll view to enable a native scroller on layout.
    // The filmstrip already supplies the horizontal control, including in Always mode.
    override var hasHorizontalScroller: Bool {
        get { super.hasHorizontalScroller }
        set { if !newValue { super.hasHorizontalScroller = false } }
    }

    override func accessibilityHorizontalScrollBar() -> Any? {
        scrollBar.isAccessibilityElement() ? scrollBar : nil
    }

    private static let scrollBarHeight: CGFloat = 6
    /// 缩略图大小（点），设置里可选；格子是正方形。
    static let thumbSizes: [CGFloat] = [48, 64, 96, 128]
    static var thumbSize: CGFloat {
        get {
            let v = CGFloat(UserDefaults.standard.double(forKey: "thumbSize"))
            return thumbSizes.contains(v) ? v : 64
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: "thumbSize") }
    }
    static var stripHeight: CGFloat { thumbSize + 6 + scrollBarHeight }
    /// 解码缩略图用的像素尺寸：Retina 两倍，最少 128
    static var thumbPixel: CGFloat { max(128, thumbSize * 2) }

    func applyThumbSize(height: NSLayoutConstraint) {
        guard let layout = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let size = Self.thumbSize
        let item = NSSize(width: size, height: size)
        // AppKit can lay out synchronously on either change. Shrink the cells first,
        // but grow the viewport before asking the flow layout for larger cells.
        if size < layout.itemSize.height { layout.itemSize = item }
        if height.constant > 0 { height.constant = Self.stripHeight }
        superview?.layoutSubtreeIfNeeded()
        if size > layout.itemSize.height { layout.itemSize = item }
    }

    init() {
        super.init(frame: .zero)

        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: Self.thumbSize, height: Self.thumbSize)
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 6, left: 10, bottom: Self.scrollBarHeight, right: 10)

        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        // ⇧ / ⌘ 点击多选；点击和拖动都由 FilmstripCollectionView 自己处理
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColors = [.clear]

        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        documentView = collectionView

        scrollBar.scrollView = self
        scrollBar.setAccessibilityRole(.scrollBar)
        scrollBar.setAccessibilityOrientation(.horizontal)
        scrollBar.setAccessibilityMinValue(0)
        scrollBar.setAccessibilityMaxValue(1)
        addSubview(scrollBar)
        contentView.postsBoundsChangedNotifications = true
        collectionView.postsFrameChangedNotifications = true
        for (name, obj) in [(NSView.boundsDidChangeNotification, contentView as NSView),
                            (NSView.frameDidChangeNotification, collectionView as NSView)] {
            let token = NotificationCenter.default.addObserver(forName: name, object: obj, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.scrollBar.needsDisplay = true
                if self.scrollBar.isAccessibilityElement() {
                    NSAccessibility.post(element: self.scrollBar, notification: .valueChanged)
                }
                if name == NSView.boundsDidChangeNotification { self.noteScrollBoundsChanged() }
            }
            observers.append(token)
        }
    }

    func tearDown() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        scrollSettleWork?.cancel()
        scrollSettleWork = nil
        isFastScrolling = false
        cancelCentering()
        collectionView.cancelPendingClick()
        for case let cell as FilmstripItem in collectionView.visibleItems() { cell.thumbnailRequest?.cancel() }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        scrollSettleWork?.cancel()
    }

    /// 记录滚动速度：高速甩滚（> 3200 pt/s，约每秒划过 40+ 张）时跳过中间一闪而过的未缓存缩略图，
    /// 停下来或减速 70ms 后再统一解当前屏幕里能看到的格子
    private func noteScrollBoundsChanged() {
        let now = CFAbsoluteTimeGetCurrent()
        let x = contentView.bounds.origin.x
        if programmaticScroll || centering?.isAnimating == true {
            lastScrollX = x
            lastScrollTime = now
            return
        }
        let dt = now - lastScrollTime
        if lastScrollTime > 0, dt > 0, dt < 0.25 {
            let speed = abs(x - lastScrollX) / CGFloat(max(dt, 0.004))
            if speed > 3200 { isFastScrolling = true }
        }
        lastScrollX = x
        lastScrollTime = now
        if isFastScrolling {
            scrollSettleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.scrollSettleWork = nil
                self.isFastScrolling = false
                self.onScrollSettled?()
            }
            scrollSettleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
        }
    }

    var debugScrollX: CGFloat { contentView.bounds.origin.x }
    var debugMaxScrollX: CGFloat {
        max(0, (documentView?.bounds.width ?? 0) - contentView.bounds.width)
    }

    override func tile() {
        super.tile()
        let height = Self.scrollBarHeight
        scrollBar.frame = NSRect(x: 10, y: isFlipped ? bounds.height - height : 0, width: max(bounds.width - 20, 0), height: height)
        scrollBar.needsDisplay = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func scrollTo(index: Int) {
        // Selection/display may ask to scroll synchronously inside the mouse handler, or
        // again when a snapshot arrives. Let the accepted click finish centering its item.
        if collectionView.plainClickIndex == index { return }
        if let centering, centering.isAnimating, centering.index == index,
           centerOffset(for: index) == centering.end { return }
        cancelCentering()
        finishPendingScrollSettle()
        guard index >= 0, index < collectionView.numberOfItems(inSection: 0) else { return }
        isFastScrolling = false
        collectionView.layoutSubtreeIfNeeded()
        // AppKit's scrollToItems skips the horizontal axis when it has no system scroller.
        if let x = centerOffset(for: index) { scrollClip(to: x) }
        lastScrollX = contentView.bounds.origin.x
        lastScrollTime = CFAbsoluteTimeGetCurrent()
    }

    func setTimelineGroups(_ groups: [FolderDateGroup]) {
        timelineGroups = groups
        scrollBar.timelineGroups = groups
        scrollBar.needsDisplay = true
    }

    func cancelCentering() {
        centering?.stop()
        centering = nil
    }

    private func centerOffset(for index: Int) -> CGFloat? {
        guard index >= 0, index < collectionView.numberOfItems(inSection: 0),
              let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return nil }
        return min(max(frame.midX - contentView.bounds.width / 2, 0), debugMaxScrollX)
    }

    fileprivate func centerClickedItem(_ index: Int) {
        guard let end = centerOffset(for: index) else { return }
        let start = contentView.bounds.minX
        guard abs(end - start) > 0.5 else { return }
        finishPendingScrollSettle()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            scrollClip(to: end)
        } else {
            let viewportWidth = contentView.bounds.width
            let animation = FilmstripCenterAnimation(index: index, start: start, destination: { [weak self] in
                // The rest of the animation must follow the new viewport after a resize.
                guard let self, self.contentView.bounds.width != viewportWidth else { return end }
                return self.centerOffset(for: index) ?? end
            }) { [weak self] x in
                self?.scrollClip(to: x)
            }
            centering = animation
            animation.start()
        }
    }

    func leadingVisibleItem() -> (index: Int, offset: CGFloat)? {
        let visible = contentView.bounds
        guard let first = collectionView.collectionViewLayout?.layoutAttributesForElements(in: visible)
            .filter({ $0.representedElementCategory == .item && $0.frame.intersects(visible) })
            .min(by: { $0.frame.minX < $1.frame.minX }), let path = first.indexPath else { return nil }
        return (path.item, visible.minX - first.frame.minX)
    }

    func restoreViewport(_ offset: CGFloat, for index: Int) {
        collectionView.layoutSubtreeIfNeeded()
        // Animation time can advance while PhotoKit's temporary empty strip has no scroll range.
        let x = centering.flatMap { $0.index == index ? $0.offset : nil } ?? offset
        let constrained = min(max(x, 0), debugMaxScrollX)
        if abs(contentView.bounds.minX - constrained) > 0.5 { scrollClip(to: constrained) }
    }

    private func scrollClip(to x: CGFloat) {
        programmaticScroll = true
        contentView.scroll(to: NSPoint(x: x, y: contentView.bounds.minY))
        reflectScrolledClipView(contentView)
        programmaticScroll = false
    }

    /// Programmatic navigation takes over from a physical scroll. Cancel the
    /// old delayed callback, then deliver its visible-reload work immediately.
    private func finishPendingScrollSettle() {
        guard scrollSettleWork != nil || isFastScrolling else { return }
        scrollSettleWork?.cancel()
        scrollSettleWork = nil
        isFastScrolling = false
        onScrollSettled?()
    }

    /// 悬停在底部缩略图栏上滚动：一律只自由横向滚动缩略图条，不切换上方大图，点到某张时再切。
    /// 触控板左右滑走系统原生（带惯性与回弹）；上下滑与普通鼠标上下/左右滚轮换算为横向滚动，一甩就能滚到末尾跳过大量照片
    override func scrollWheel(with event: NSEvent) {
        guard !event.isBackloggedWheelTick else { return }
        cancelCentering()
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        // 触控板 / 妙控鼠标左右滑：原生 1:1 横向滚动 + 惯性 + 橡皮筋
        if precise && abs(dx) >= abs(dy) {
            super.scrollWheel(with: event)
            return
        }
        let maxX = debugMaxScrollX
        guard maxX > 0.5 else { return }
        let step: CGFloat
        if precise {
            // 触控板 / 妙控鼠标双指上下滑（含惯性帧）：1:1 转为横向滚动
            step = -dy
        } else {
            // 普通鼠标上下滚轮或横向拇指滚轮：按每格缩略图宽度缩放，配合系统滚轮加速，轻滚看近处、快甩直接到底
            let delta = abs(dx) > abs(dy) ? dx : dy
            guard delta != 0 else { return }
            let layout = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout
            let pitch = (layout?.itemSize.width ?? Self.thumbSize) + (layout?.minimumLineSpacing ?? 8)
            step = -delta * max(pitch * 0.9, 64)
        }
        guard abs(step) > 0.01 else { return }
        let nx = min(max(contentView.bounds.origin.x + step, 0), maxX)
        if abs(nx - contentView.bounds.origin.x) > 0.01 {
            contentView.scroll(to: NSPoint(x: nx, y: contentView.bounds.origin.y))
            reflectScrolledClipView(contentView)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        switch event.buttonNumber {
        case 3: onWheelNavigate?(-1)
        case 4: onWheelNavigate?(1)
        default: super.otherMouseDown(with: event)
        }
    }
}

/// Drive the actual clip bounds so hit testing, thumbnail reuse and the scrollbar track each frame.
private final class FilmstripCenterAnimation: NSAnimation {
    let index: Int
    var end: CGFloat { destination() }
    private let startX: CGFloat
    private let destination: () -> CGFloat
    private let update: (CGFloat) -> Void

    init(index: Int, start: CGFloat, destination: @escaping () -> CGFloat, update: @escaping (CGFloat) -> Void) {
        self.index = index
        self.startX = start
        self.destination = destination
        self.update = update
        super.init(duration: 0.24, animationCurve: .easeInOut)
        animationBlockingMode = .nonblocking
        frameRate = 60
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var offset: CGFloat { startX + (end - startX) * CGFloat(currentValue) }

    override var currentProgress: NSAnimation.Progress {
        didSet { update(offset) }
    }
}

/// 缩略图栏的点击由看图界面决定选哪几张（⇧ 选一段、⌘ 加减一张），不走系统的选择逻辑；
/// 按住选中的照片拖出去，就是把这几个文件拖到访达、修图软件或聊天窗口
final class FilmstripCollectionView: NSCollectionView {
    /// 点了第几张、按着哪些修饰键
    var onClick: ((Int, NSEvent.ModifierFlags) -> Void)?
    /// The displayed item is owned by the viewer. AppKit's selection alone cannot
    /// identify the moving end of a range or a navigation that was declined.
    var keyboardPosition: (() -> Int?)?
    var keyboardName: (() -> String?)?
    weak var keyboardCanvas: NSView?
    override var acceptsFirstResponder: Bool { keyboardPosition != nil || super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool {
        guard keyboardPosition != nil else { return super.canBecomeKeyView }
        return !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty && keyboardPosition?() != nil
    }

    override func accessibilityValue() -> Any? {
        guard let index = keyboardPosition?() else { return super.accessibilityValue() }
        if let name = keyboardName?(), !name.isEmpty { return name }
        return (item(at: IndexPath(item: index, section: 0)) as? FilmstripItem)?.thumbnailLabel
            ?? L10n.t("menu.photo", "照片") + " \(index + 1)"
    }

    override func keyDown(with event: NSEvent) {
        if !handleNavigation(event) { super.keyDown(with: event) }
    }

    fileprivate func handleNavigation(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(KeyCombo.relevantMods)
        guard let window, let responder = window.firstResponder as? NSView,
              responder === self || (responder is FilmstripThumbnailView && responder.isDescendant(of: self)),
              !isHiddenOrHasHiddenAncestor, let keyboardPosition, let onClick,
              event.keyCode == 123 || event.keyCode == 124, modifiers == [] || modifiers == .shift else { return false }
        guard let index = keyboardPosition(), window.attachedSheet == nil, !visibleRect.isEmpty else { return true }
        let destination = index + (event.keyCode == 124 ? 1 : -1)
        guard (0..<numberOfItems(inSection: 0)).contains(destination) else { return true }
        cancelPendingClick()
        onClick(destination, modifiers)
        guard keyboardPosition() == destination, self.window === window, window.attachedSheet == nil else { return true }
        (enclosingScrollView as? FilmstripView)?.scrollTo(index: destination)
        if window.firstResponder === responder || window.firstResponder === keyboardCanvas { window.makeFirstResponder(self) }
        NSAccessibility.post(element: self, notification: .valueChanged)
        return true
    }
    /// 拖出去的文件：按下的那张在多选里就拖整组，否则只拖它
    var dragURLs: ((Int) -> [URL])?
    var prepareDrag: ((Int, @escaping (NSFilePromiseProvider?) -> Void) -> () -> Void)?
    private var cancelDragPreparation: (() -> Void)?

    func invalidatePendingDrag(keepingPlainClickAt index: Int?) {
        // A stable refresh can span mouse-down and mouse-up. An existing group collapse
        // or a drag preparation still belongs to the old snapshot.
        if let index, plainClickIndex == index, !deferredClick { return }
        cancelPendingClick()
    }

    /// Clears any deferred multi-select click and any in-flight file-promise drag preparation.
    func cancelPendingClick() {
        downEvent = nil
        cancelDragPreparation?()
        cancelDragPreparation = nil
        deferredClick = false
        plainClickIndex = nil
        downIndex = nil
    }
    /// 点在空白处：多选收回到只选当前这一张
    var onBlankClick: (() -> Void)?

    /// 右键点在第几张：看图界面按访达的规则定选区（点在多选里就保持，点在外面就只选它）再给菜单；空白处和没有菜单时返回 nil
    var onContextMenu: ((Int) -> NSMenu?)?
    /// 编辑 › 全选（⌘A）：交给上层统一全选当前列表，避免只改了 collectionView 选区却没同步状态
    var onSelectAll: (() -> Void)?

    override func selectAll(_ sender: Any?) {
        if let onSelectAll { onSelectAll(); return }
        super.selectAll(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // 右键不开始拖动、不翻页：只在这里定选区、给菜单
        cancelPendingClick()
        guard let ip = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return onContextMenu?(ip.item)
    }

    private var downEvent: NSEvent?
    private var downIndex: Int?
    /// 按在已经多选的照片上：松手时没拖动才改成只选这一张，拖动就带走整组
    private var deferredClick = false
    private let dragSource = FileDragSource()
    fileprivate private(set) var plainClickIndex: Int?

    override func mouseDown(with event: NSEvent) {
        cancelPendingClick()
        (enclosingScrollView as? FilmstripView)?.cancelCentering()
        // 空白处不框选，只把多选收回来
        guard let ip = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { onBlankClick?(); return }
        let mods = event.modifierFlags.intersection([.shift, .command, .control])
        downEvent = event
        downIndex = ip.item
        plainClickIndex = mods.isEmpty ? ip.item : nil
        deferredClick = mods.isEmpty && selectionIndexPaths.count > 1 && selectionIndexPaths.contains(ip)
        if !deferredClick { onClick?(ip.item, mods) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = downEvent, let i = downIndex else { return }
        let a = down.locationInWindow, b = event.locationInWindow
        guard hypot(b.x - a.x, b.y - a.y) > 4 else { return }
        // Keep the pressed item for the drag handoff and discard all release actions.
        plainClickIndex = nil
        deferredClick = false
        if let prepareDrag {
            guard cancelDragPreparation == nil else { return }
            cancelDragPreparation = prepareDrag(i) { [weak self] promise in
                guard let self, self.downEvent === down, let promise, NSEvent.pressedMouseButtons & 1 != 0,
                      self.window?.isVisible == true else { return }
                self.startDrag([promise], at: i, event: down)
            }
        } else if let urls = dragURLs?(i), !urls.isEmpty {
            startDrag(urls.map { $0 as NSURL }, at: i, event: down)
        }
    }

    private func startDrag(_ writers: [NSPasteboardWriting], at i: Int, event down: NSEvent) {
        let a = down.locationInWindow
        cancelDragPreparation = nil
        cancelPendingClick()
        let origin = item(at: IndexPath(item: i, section: 0))?.view.frame ?? NSRect(origin: convert(a, from: nil), size: .zero)
        let items: [NSDraggingItem] = writers.enumerated().map { n, writer in
            let d = NSDraggingItem(pasteboardWriter: writer)
            // 叠成一摞：按下的那张在最上面，其余稍微错开
            let frame = origin.offsetBy(dx: CGFloat(min(n, 3)) * 4, dy: CGFloat(min(n, 3)) * -4)
            let thumb = (item(at: IndexPath(item: i, section: 0)) as? FilmstripItem)?.thumbnailImage
            d.setDraggingFrame(frame, contents: n == 0 ? thumb : nil)
            return d
        }
        let promise = writers.first as? NSFilePromiseProvider
        beginDraggingSession(with: items, event: down, source: promise?.delegate as? NSDraggingSource ?? dragSource)
    }

    override func mouseUp(with event: NSEvent) {
        if deferredClick, let i = downIndex { onClick?(i, []) }
        if let i = plainClickIndex, selectionIndexPaths.contains(IndexPath(item: i, section: 0)) {
            (enclosingScrollView as? FilmstripView)?.centerClickedItem(i)
        }
        cancelPendingClick()
    }
}

private final class FileDragSource: NSObject, NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

private final class FilmstripThumbnailView: NSView {
    weak var item: FilmstripItem?

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
    override func keyDown(with event: NSEvent) {
        if (item?.collectionView as? FilmstripCollectionView)?.handleNavigation(event) == true { return }
        if [36, 49, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           accessibilityPerformPress() { return }
        super.keyDown(with: event)
    }

    override func accessibilityLabel() -> String? { item?.thumbnailLabel }
    override func isAccessibilitySelected() -> Bool { item?.isSelected == true }
    override func accessibilityPerformPress() -> Bool {
        guard let item, let collection = item.collectionView as? FilmstripCollectionView,
              let path = collection.indexPath(for: item), path.item == item.itemIndex,
              let click = collection.onClick else { return false }
        click(path.item, [])
        return true
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }
    override var wantsUpdateLayer: Bool { true }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class FilmstripItem: NSCollectionViewItem {
    private let holder = NSView()
    /// 选中框里面再描一圈细的深色边：白底照片上靠外圈的强调色，深色照片上靠这圈深色和外圈分开
    private let innerRing = NSView()
    /// SDK 未提供 NSCollectionViewItem.indexPath，手动记录
    var itemIndex: Int = -1
    var representedURL: URL?
    var representedStamp: FolderWatcher.Stamp?
    var thumbnailRequest: Operation?
    var hasThumbnail: Bool { holder.layer?.contents != nil }

    func clearFolderThumbnail() {
        thumbnailRequest?.cancel()
        thumbnailRequest = nil
        representedURL = nil
        representedStamp = nil
        setThumbnail(nil)
    }

    override func loadView() {
        let v = FilmstripThumbnailView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        v.item = self
        v.focusRingType = .exterior
        v.setAccessibilityElement(true)
        v.setAccessibilityRole(.button)
        v.setAccessibilityChildren([])
        v.wantsLayer = true
        v.layer?.cornerRadius = 6
        v.layer?.masksToBounds = true

        holder.frame = v.bounds
        holder.autoresizingMask = [.width, .height]
        holder.wantsLayer = true
        holder.layer?.contentsGravity = CALayerContentsGravity.resizeAspectFill
        holder.layer?.contentsScale = 2
        v.addSubview(holder)

        innerRing.frame = v.bounds.insetBy(dx: 3, dy: 3)
        innerRing.autoresizingMask = [.width, .height]
        innerRing.wantsLayer = true
        innerRing.layer?.cornerRadius = 3.5
        innerRing.layer?.borderColor = NSColor(calibratedWhite: 0, alpha: 0.55).cgColor
        innerRing.isHidden = true
        v.addSubview(innerRing)

        view = v
    }

    fileprivate var thumbnailLabel: String? {
        guard itemIndex >= 0 else { return nil }
        var parts = [representedURL?.lastPathComponent ?? L10n.t("menu.photo", "照片") + " \(itemIndex + 1)"]
        if hasDuration && !durationLabel.isHidden { parts.append(durationLabel.stringValue.trimmingCharacters(in: .whitespaces)) }
        if hasMarkIcon && !markIcon.isHidden { parts.append(L10n.t("ui.marked", "已标记")) }
        if hasTagDots && !tagDots.isHidden { parts += tagDots.colors.map(\.title) }
        return parts.joined(separator: ", ")
    }

    func setThumbnail(_ image: CGImage?) {
        holder.layer?.contents = image
        holder.layer?.backgroundColor = ZoomableImageView.thumbBackground(for: image)
    }

    /// 测试用：这一格是否垫着棋盘格
    var debugChecker: Bool { holder.layer?.backgroundColor != nil }
    #if DEBUG
    var debugThumbnail: CGImage? { holder.layer?.contents as! CGImage? }
    #endif

    /// 拖动时跟着鼠标走的小图
    var thumbnailImage: NSImage? {
        guard let c = holder.layer?.contents, CFGetTypeID(c as CFTypeRef) == CGImage.typeID else { return nil }
        return NSImage(cgImage: c as! CGImage, size: view.bounds.size)
    }

    /// 右上角的绿色勾：这张标记过
    private lazy var markIcon: NSImageView = {
        let iv = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .bold)) ?? NSImage())
        iv.contentTintColor = ViewerViewController.markColor
        iv.wantsLayer = true
        iv.layer?.shadowOpacity = 0.6
        iv.layer?.shadowRadius = 2
        iv.layer?.shadowOffset = .zero
        iv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.topAnchor.constraint(equalTo: view.topAnchor, constant: 3),
            iv.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
        ])
        return iv
    }()

    /// 没标记过的格子不创建勾的视图
    private var hasMarkIcon = false

    /// 左上角的颜色标签圆点（右上角是标记勾、右下角是视频时长，三处互不重叠）；没有颜色标签的格子不创建
    private lazy var tagDots: TagDotsView = {
        let d = TagDotsView()
        d.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(d)
        NSLayoutConstraint.activate([
            d.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            d.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
        ])
        return d
    }()
    private var hasTagDots = false

    func setTagColors(_ set: TagColorSet) {
        guard !set.isEmpty || hasTagDots else { return }
        hasTagDots = true
        // 缩略图小的时候点也小，七个点叠在一起也放得进 48 点宽的格子
        let size = FilmstripView.thumbSize
        tagDots.diameter = size <= 48 ? 6 : (size <= 64 ? 7 : 9)
        tagDots.step = tagDots.diameter * 0.62
        tagDots.colors = set.colors
        tagDots.isHidden = set.isEmpty
    }

    /// 视频格子右下角的时长；照片的格子不创建
    private lazy var durationLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = .monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
        l.textColor = .white
        l.wantsLayer = true
        l.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        l.layer?.cornerRadius = 3
        l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([
            l.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
            l.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
        ])
        return l
    }()
    private var hasDuration = false

    func setDuration(_ seconds: Double?) {
        guard seconds != nil || hasDuration else { return }
        hasDuration = true
        durationLabel.isHidden = seconds == nil
        if let seconds { durationLabel.stringValue = " " + Video.timeText(seconds) + " " }
    }

    func setMarked(_ on: Bool) {
        guard on || hasMarkIcon else { return }
        hasMarkIcon = true
        markIcon.isHidden = !on
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        itemIndex = -1
        clearFolderThumbnail()
        if hasMarkIcon { markIcon.isHidden = true }
        if hasTagDots { tagDots.isHidden = true }
        if hasDuration { durationLabel.isHidden = true }
    }

    override var isSelected: Bool {
        didSet {
            // 只用白框的话，白底照片（产品、证件照）上几乎看不见选中的是哪张
            view.layer?.borderWidth = isSelected ? 3 : 0
            view.needsDisplay = true
            if oldValue != isSelected { NSAccessibility.post(element: view, notification: .valueChanged) }
            innerRing.layer?.borderWidth = 1
            innerRing.isHidden = !isSelected
            view.alphaValue = isSelected ? 1 : 0.62
        }
    }
}

/// 缩略图栏底部的滚动条：一直显示，拖动滑块或点在空处都能滚；照片少、一屏放得下时不画
final class FilmstripScrollBar: NSView {
    weak var scrollView: NSScrollView?
    var timelineGroups: [FolderDateGroup] = []
    private var dragStart: (mouse: CGFloat, offset: CGFloat)?
    private var hovering = false
    private var expanded = false
    @objc dynamic private var emphasis: CGFloat = 0 { didSet { needsDisplay = true } }
    private struct MarkerCacheKey: Equatable {
        let width: CGFloat
        let travel: CGFloat
        let knobWidth: CGFloat
        let itemCount: Int
        let groupStarts: [Int]
    }
    private var markerCacheKey: MarkerCacheKey?
    private var markerCache: [CGFloat] = []

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == #keyPath(emphasis) ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    private func updateEmphasis() {
        let active = hovering || dragStart != nil
        guard active != expanded else { return }
        expanded = active
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().emphasis = active ? 1 : 0
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        metrics == nil ? nil : super.hitTest(point)
    }

    override func isAccessibilityElement() -> Bool { metrics != nil }

    override func accessibilityValue() -> Any? {
        guard let m = metrics, let scrollView else { return nil }
        return min(max(scrollView.contentView.bounds.minX / m.maxOffset, 0), 1)
    }

    override func accessibilityLabel() -> String? {
        guard !timelineGroups.isEmpty else { return L10n.t("timeline.label", "Timeline") }
        let groups = timelineGroups.map { group in
            let title = group.title ?? (group.isUnknownDate ? L10n.t("timeline.unknownDate", "Unknown date") : "")
            return L10n.f("timeline.group", "%@, %d items", title, group.indices.count)
        }
        return L10n.t("timeline.label", "Timeline") + ": " + groups.joined(separator: ", ")
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let value = value as? NSNumber, value.doubleValue.isFinite, let m = metrics else { return }
        scroll(to: CGFloat(value.doubleValue) * m.maxOffset)
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(setAccessibilityValue(_:)) { return isAccessibilityElement() }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityPerformIncrement() -> Bool { step(by: FilmstripView.thumbSize + 8) }
    override func accessibilityPerformDecrement() -> Bool { step(by: -(FilmstripView.thumbSize + 8)) }

    private func step(by distance: CGFloat) -> Bool {
        guard let scrollView, metrics != nil else { return false }
        scroll(to: scrollView.contentView.bounds.minX + distance)
        return true
    }

    private struct Metrics {
        let knob: NSRect
        let maxOffset: CGFloat
        let travel: CGFloat
    }

    private func markerX(for index: Int, metrics: Metrics) -> CGFloat? {
        guard let collection = (scrollView?.documentView as? FilmstripCollectionView),
              collection.numberOfItems(inSection: 0) > 1 else { return nil }
        let fraction = CGFloat(index) / CGFloat(collection.numberOfItems(inSection: 0) - 1)
        return metrics.travel * fraction + metrics.knob.width / 2
    }

    private var metrics: Metrics? {
        guard let sv = scrollView, let doc = sv.documentView, bounds.width > 0 else { return nil }
        let visible = sv.contentView.bounds.width
        let total = doc.frame.width
        guard total > visible + 1 else { return nil }
        let w = min(max(bounds.width * visible / total, 28), bounds.width)
        let maxOffset = total - visible
        let travel = bounds.width - w
        let x = travel * min(max(sv.contentView.bounds.minX / maxOffset, 0), 1)
        return Metrics(knob: NSRect(x: x, y: 0, width: w, height: 4 + (bounds.height - 4) * emphasis),
                       maxOffset: maxOffset, travel: travel)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = metrics else { return }
        NSColor.labelColor.withAlphaComponent(0.4 + 0.2 * emphasis).setFill()
        let radius = m.knob.height / 2
        NSBezierPath(roundedRect: m.knob, xRadius: radius, yRadius: radius).fill()
        guard !timelineGroups.isEmpty else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.8).setFill()
        guard let collection = scrollView?.documentView as? FilmstripCollectionView else { return }
        let key = MarkerCacheKey(width: bounds.width, travel: m.travel, knobWidth: m.knob.width,
                                 itemCount: collection.numberOfItems(inSection: 0),
                                 groupStarts: timelineGroups.map(\.firstIndex))
        if markerCacheKey != key {
            markerCacheKey = key
            markerCache = timelineGroups.compactMap { markerX(for: $0.firstIndex, metrics: m) }
        }
        for x in markerCache {
            NSBezierPath(rect: NSRect(x: x - 0.5, y: 0, width: 1, height: bounds.height)).fill()
        }
    }

    private func scroll(to offset: CGFloat) {
        guard let sv = scrollView, let m = metrics else { return }
        (sv as? FilmstripView)?.cancelCentering()
        let x = min(max(offset, 0), m.maxOffset)
        sv.contentView.scroll(to: NSPoint(x: x, y: sv.contentView.bounds.minY))
        sv.reflectScrolledClipView(sv.contentView)
    }

    override func mouseDown(with event: NSEvent) {
        guard let sv = scrollView, let m = metrics else { return }
        (sv as? FilmstripView)?.cancelCentering()
        let p = convert(event.locationInWindow, from: nil)
        if let filmstrip = sv as? FilmstripView, let group = timelineGroups.min(by: {
            abs((markerX(for: $0.firstIndex, metrics: m) ?? -.greatestFiniteMagnitude) - p.x) <
                abs((markerX(for: $1.firstIndex, metrics: m) ?? -.greatestFiniteMagnitude) - p.x)
        }), let marker = markerX(for: group.firstIndex, metrics: m), abs(marker - p.x) <= 8 {
            filmstrip.onTimelineNavigate?(group.firstIndex)
            return
        }
        // 点在空处：滑块中心移到点的位置，接着可以拖
        if !(m.knob.minX...m.knob.maxX).contains(p.x), m.travel > 0 {
            scroll(to: (p.x - m.knob.width / 2) / m.travel * m.maxOffset)
        }
        dragStart = (p.x, sv.contentView.bounds.minX)
        updateEmphasis()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let m = metrics, m.travel > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        scroll(to: start.offset + (p.x - start.mouse) / m.travel * m.maxOffset)
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        hovering = bounds.contains(convert(event.locationInWindow, from: nil))
        updateEmphasis()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateEmphasis() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateEmphasis() }
}

/// 颜色标签的圆点：几种颜色几个点，像访达那样互相叠一点。每个点外面压一圈半透明的深边，白底、黑底的照片上都分得清
final class TagDotsView: NSView {
    var colors: [TagColor] = [] { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    var diameter: CGFloat = 7 { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    /// 相邻两个点圆心的距离；比直径小就是叠着
    var step: CGFloat = 5 { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    private let ring: CGFloat = 1

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        guard !colors.isEmpty else { return .zero }
        return NSSize(width: diameter + step * CGFloat(colors.count - 1) + ring * 2, height: diameter + ring * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        for (i, c) in colors.enumerated().reversed() {
            let r = NSRect(x: ring + step * CGFloat(i), y: ring, width: diameter, height: diameter)
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: -ring, dy: -ring)).fill()
            c.color.setFill()
            NSBezierPath(ovalIn: r).fill()
        }
    }
}
