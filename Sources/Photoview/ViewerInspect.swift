import AppKit

/// Each canvas owns its inspection settings and outstanding analysis.
@MainActor
final class ViewerInspectState {
    private final class Request: Sendable {
        let cancelled = AtomicFlag()
        let run: @Sendable () -> Void

        init(run: @escaping @Sendable () -> Void) { self.run = run }
    }

    var showHistogram = false
    var showClipping = false
    var showPeaking = false
    var showAF = false
    let histogramView = ViewerHistogramView()
    var bottomConstraint: NSLayoutConstraint?
    let queue = DispatchQueue(label: "flipic.inspect", qos: .userInitiated)
    private var generation = 0
    private var pending: Request?
    private weak var histogramSource: CGImage?

    func layoutHistogram(on canvas: ZoomableImageView, visible: Bool, avoiding controls: [NSView]) {
        guard showHistogram, visible, let bottomConstraint else {
            histogramView.isHidden = true
            return
        }
        let size = histogramView.bounds.isEmpty ? histogramView.fittingSize : histogramView.bounds.size
        let bounds = canvas.bounds
        let rtl = histogramView.userInterfaceLayoutDirection == .rightToLeft
        // ZoomableImageView has a flipped coordinate system. Work from the bottom up.
        var frame = NSRect(x: rtl ? bounds.maxX - size.width - 16 : bounds.minX + 16,
                           y: bounds.maxY - 14 - size.height, width: size.width, height: size.height)
        let obstacles = controls.compactMap { control -> NSRect? in
            guard !control.isHiddenOrHasHiddenAncestor, control.window === canvas.window else { return nil }
            return canvas.convert(control.bounds, from: control).insetBy(dx: -6, dy: -6)
        }.sorted { $0.maxY > $1.maxY }
        for obstacle in obstacles where obstacle.intersects(frame) {
            frame.origin.y = obstacle.minY - size.height
        }
        let fits = bounds.insetBy(dx: 8, dy: 8).contains(frame)
        if fits, bottomConstraint.constant != frame.maxY - bounds.maxY {
            bottomConstraint.constant = frame.maxY - bounds.maxY
        }
        if histogramView.isHidden == fits { histogramView.isHidden = !fits }
    }

    func refresh(on canvas: ZoomableImageView, image: CGImage?, afURL: URL? = nil,
                 preservesAF: Bool = false, canApply: @escaping @MainActor () -> Bool = { true },
                 onAF: (@MainActor ([CGRect]) -> Void)? = nil) {
        generation += 1
        let current = generation
        pending?.cancelled.set()
        pending = nil
        let histogram = showHistogram && image != nil
        let clipping = showClipping && image != nil
        let peaking = showPeaking && image != nil
        if !histogram || histogramSource !== image { histogramView.histogram = nil }
        histogramSource = histogram ? image : nil
        if !clipping && !peaking { canvas.setInspectMask(nil) }
        if afURL == nil && !preservesAF { canvas.setAFBoxes([]) }
        guard histogram || clipping || peaking || afURL != nil else { return }

        let request = Request { [weak self, weak canvas] in
            let bins = histogram ? image.flatMap(PhotoHistogram.compute) : nil
            let mask = (clipping || peaking) ? image.flatMap { InspectMask.render($0, clipping: clipping, peaking: peaking) } : nil
            let boxes = afURL.map { AFPointReader.read(url: $0) }
            DispatchQueue.main.async {
                guard let self, let canvas, self.generation == current, canApply() else { return }
                self.pending = nil
                if histogram { self.histogramView.histogram = bins }
                if clipping || peaking { canvas.setInspectMask(mask) }
                if let boxes {
                    canvas.setAFBoxes(boxes)
                    onAF?(boxes)
                }
            }
        }
        pending = request
        // Only the current pending request owns its rendition while waiting for the worker.
        queue.async { [weak request] in
            guard let request, !request.cancelled.isSet else { return }
            request.run()
        }
    }
}

extension ViewerViewController {
    func setupInspectOverlay() {
        let hv = inspect.histogramView
        view.addSubview(hv)
        let bottom = hv.bottomAnchor.constraint(equalTo: imageView.bottomAnchor, constant: -14)
        inspect.bottomConstraint = bottom
        NSLayoutConstraint.activate([
            hv.leadingAnchor.constraint(equalTo: imageView.leadingAnchor, constant: 16),
            bottom,
        ])
    }

    func updateInspectLayout() {
        inspect.layoutHistogram(on: imageView, visible: canInspectCanvas && !isPeeking, avoiding: histogramObstacles)
    }

    @objc func toggleHistogram(_ sender: Any?) {
        guard canInspectCanvas else { return }
        inspect.showHistogram.toggle()
        updateInspectLayout()
        refreshInspectOverlays()
        flash(inspect.showHistogram ? L10n.t("inspect.histOn", "直方图已开启") : L10n.t("inspect.histOff", "直方图已关闭"), seconds: 1.2)
    }

    @objc func toggleClipping(_ sender: Any?) {
        guard canInspectOverlay else { return }
        inspect.showClipping.toggle()
        refreshInspectOverlays()
        flash(inspect.showClipping ? L10n.t("inspect.clipOn", "过曝与暗部警示已开启（红=过曝 · 蓝=死黑）")
                                   : L10n.t("inspect.clipOff", "过曝与暗部警示已关闭"), seconds: 1.6)
    }

    @objc func toggleFocusPeaking(_ sender: Any?) {
        guard canInspectOverlay else { return }
        inspect.showPeaking.toggle()
        refreshInspectOverlays()
        flash(inspect.showPeaking ? L10n.t("inspect.peakOn", "焦点峰值已开启") : L10n.t("inspect.peakOff", "焦点峰值已关闭"), seconds: 1.2)
    }

    @objc func toggleAFPoint(_ sender: Any?) {
        guard canInspectOverlay else { return }
        inspect.showAF.toggle()
        refreshInspectOverlays(notifyMissingAF: inspect.showAF)
        if !inspect.showAF { flash(L10n.t("inspect.afOff", "相机对焦框已关闭"), seconds: 1.2) }
    }

    /// 换图、清晰图到位、旋转或开关变化时刷新质检层（后台算，主线程贴图）
    func refreshInspectOverlays(notifyMissingAF: Bool = false) {
        updateInspectLayout()
        if canInspectCompare, let cv = compareView {
            inspect.refresh(on: imageView, image: nil)
            for pane in cv.panes {
                refreshComparePaneInspect(pane)
            }
            if notifyMissingAF {
                let anyAF = cv.panes.contains { pane in
                    guard let u = pane.url else { return false }
                    return !AFPointReader.read(url: u).isEmpty
                }
                flash(anyAF ? L10n.t("inspect.afOn", "已显示相机对焦框") : L10n.t("inspect.afNone", "这张照片没有记录对焦框"), seconds: 1.6)
            }
            return
        }
        guard canInspectCanvas, let url = folder.current?.url else {
            inspect.refresh(on: imageView, image: nil)
            return
        }
        inspect.refresh(on: imageView, image: imageView.inspectedImage, afURL: inspect.showAF ? url : nil, onAF: { [weak self] boxes in
            if notifyMissingAF {
                self?.flash(boxes.isEmpty ? L10n.t("inspect.afNone", "这张照片没有记录对焦框")
                                          : L10n.t("inspect.afOn", "已显示相机对焦框"), seconds: 1.6)
            }
        })
    }

    func refreshComparePaneInspect(_ pane: ComparePane) {
        pane.refreshInspect(clipping: inspect.showClipping, peaking: inspect.showPeaking,
                            showAF: inspect.showAF, queue: inspect.queue)
    }
}
