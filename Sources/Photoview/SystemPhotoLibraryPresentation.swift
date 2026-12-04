import AppKit

extension SystemPhotoLibraryViewController {
    private func presentation(in window: NSWindow) -> LibraryPresentationWindow {
        if let presentation { return presentation }
        let host = (window.windowController as? ViewerWindowController)?.libraryPresentation ?? LibraryPresentationWindow(window)
        host.viewer = self
        presentation = host
        return host
    }

    func configurePresentationKeys() {
        canvas.onKeyUp = { [weak self] event in
            guard let self, let key = self.peekKey, key.code == event.keyCode else { return false }
            self.peekKey = nil
            if event.timestamp - key.time >= ZoomableImageView.springHoldSeconds { self.canvas.endPeek() }
            return true
        }
    }

    func handlePresentationKey(_ event: NSEvent) -> Bool {
        if slideshow.active, event.keyCode == 36,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if !event.isARepeat { toggleSlideshowPause() }
            return true
        }
        switch Shortcuts.action(for: event) {
        case .peek:
            if !event.isARepeat, !isPeeking { peekKey = (event.keyCode, event.timestamp) }
            return false
        case .slideshow: return event.isARepeat
        default: return false
        }
    }

    @objc func toggleToolbar(_ sender: Any?) {
        guard libraryToolsAvailable, !isPeeking else { return }
        toolbarVisible.toggle()
        updateLayout()
        focusCanvas()
    }

    func placeTitleBar() {
        // The hidden controls must not increase the minimum width of a portrait peek window.
        titleBarWidth.constant = max(640, view.bounds.width)
        if let window = view.window, window.styleMask.contains(.fullSizeContentView),
           !window.styleMask.contains(.fullScreen), let zoom = window.standardWindowButton(.zoomButton),
           zoom.superview != nil, !zoom.isHiddenOrHasHiddenAncestor {
            let light = view.convert(zoom.bounds, from: zoom)
            let inset = view.userInterfaceLayoutDirection == .rightToLeft ? view.bounds.maxX - light.minX : light.maxX
            albumLeading.constant = (inset + 12).rounded()
            titleCenter.constant = (view.bounds.maxY - light.midY).rounded()
        } else {
            albumLeading.constant = 16
            titleCenter.constant = 16
        }
        let available = max(0, titleMiddleWidth)
        filenameWidth.constant = filename.isHidden ? 0 : min(available, filename.intrinsicContentSize.width,
                                                             searchIsMounted ? 100 : 260)
    }

    /// Available space between the album and count after reserving the trailing icon cluster and gaps.
    private var titleMiddleWidth: CGFloat {
        let albumWidth = min(albums.intrinsicContentSize.width, 160)
        let countWidth = max(searchPositionMinimumWidth, position.intrinsicContentSize.width)
        return view.bounds.width - albumLeading.constant - albumWidth - countWidth - tools.fittingSize.width - 32
    }

    func updateLayout() {
        titleBar.isHidden = isPeeking || !toolbarVisible
        updateSearchPlacement()
        strip.isHidden = isPeeking || !stripVisible
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        updateDetailsPresentation()
        view.layoutSubtreeIfNeeded()
    }

    func updateSearchPlacement() {
        let showsToolbar = toolbarVisible && !isPeeking
        let fullWidth = view.bounds.width - 16
        var searchWidth = fullWidth
        let placement: LibrarySearchController.Placement
        if !searchController.isMounted || isPeeking {
            placement = .hidden
            searchWidth = max(fullWidth, 624)
        } else if !showsToolbar {
            placement = .belowTitleBar
        } else {
            let positionWidth = max(searchPositionMinimumWidth, position.intrinsicContentSize.width)
            let middleWidth = titleMiddleWidth - filenameWidth.constant - 8
            placement = middleWidth >= searchController.inlineMinimumWidth ? .inline : .belowToolbar
            if placement == .inline {
                searchWidth = middleWidth
                searchPositionWidth.constant = positionWidth
            }
        }

        let usesToolbarBottom = placement == .inline || (placement == .hidden && showsToolbar)
        let usesCanvasTop = placement == .hidden && !showsToolbar
        if !usesToolbarBottom { toolbarBottom.isActive = false }
        if !usesCanvasTop { canvasTop.isActive = false }
        searchPositionWidth.isActive = placement == .inline
        searchController.place(placement, width: searchWidth, filename: filename, titleBar: titleBar, position: position, canvas: canvas)
        if usesToolbarBottom { toolbarBottom.isActive = true }
        if usesCanvasTop { canvasTop.isActive = true }
    }

    @objc func toggleLibraryPagingZoom(_ sender: Any?) {
        guard libraryToolsAvailable else { return }
        preferences.set(!preferences.bool(forKey: Self.pagingZoomKey), forKey: Self.pagingZoomKey)
        pendingZoom = nil
    }

    func beginPeek() -> Bool {
        guard let window = view.window, let selected, canvas.debugHasImage, canUseCanvasPhoto,
              comparison == nil, !isPeeking, !slideshow.active, !presentation(in: window).entering, !window.styleMask.contains(.fullScreen) else { return false }
        stopMotion()
        peek = (window.frame, window.minSize, selected.id, canvas.viewState)
        window.minSize = NSSize(width: 160, height: 120)
        updateLayout()
        fitPeekWindow()
        return true
    }

    func fitPeekWindow() {
        guard let window = view.window, let peek else { return }
        let anchor = ViewerViewController.peekKeepsPosition ? window.frame : peek.frame
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? window.screen ?? NSScreen.main else { return }
        ViewerViewController.fitPreviewWindow(window, pixels: canvas.pixelSize, anchor: anchor, screen: screen, animate: false)
        view.layoutSubtreeIfNeeded()
        canvas.fit()
    }

    func endPeek() {
        guard let window = view.window, let saved = peek else { return }
        peekKey = nil
        peek = nil
        window.minSize = saved.minimum
        presentation?.restore(saved.frame)
        updateLayout()
        guard restoresPeekItem, !stopped, hasAccess() else { return }
        if displayedAsset == nil {
            restoredPeekZoom = (saved.item, saved.zoom)
        } else {
            if selected?.id != saved.item, let next = assets?.index(of: saved.item) { restorePreviewItem(next) }
            if selected?.id == saved.item {
                if canvas.debugHasImage { canvas.applyViewState(saved.zoom) } else { pendingZoom = saved.zoom }
            }
        }
        focusCanvas()
    }

    func finishTemporaryPreview(restoringItem: Bool = true) {
        restoresPeekItem = restoringItem
        defer { restoresPeekItem = true }
        canvas.endPeek()
    }

    var canStartSlideshow: Bool {
        guard canUseSavedStill, let assets, assets.count > 1 else { return false }
        return nextSlideshowPhoto(in: assets) != nil
    }

    private func nextSlideshowPhoto(in assets: LibraryAssets) -> Int? {
        guard assets.count > 1 else { return nil }
        return (1..<assets.count).lazy.map { (self.index + $0) % assets.count }
            .first { !assets.item(at: $0).isVideo }
    }

    @objc func toggleSlideshow(_ sender: Any?) {
        if slideshow.active { stopSlideshow(); return }
        guard canStartSlideshow, let window = view.window, window.attachedSheet == nil else { return }
        stopMotion()
        canvas.endPeek()
        endComparison(resume: true)
        slideshow.start()
        canvas.onSingleClick = { [weak self] in self?.toggleSlideshowPause() }
        presentation(in: window).startSlideshow()
        updateToolButtons()
        focusCanvas()
        if case .cloud = status { requestImage(network: true) }
        updateSlideshow()
    }

    private func toggleSlideshowPause() {
        guard slideshow.active else { return }
        slideshow.togglePause()
        updateToolButtons()
        show(status)
    }

    func stopSlideshow() {
        guard slideshow.active else { return }
        slideshow.stop()
        canvas.onSingleClick = nil
        switch status {
        case .downloading: cancelImage(); show(.cloud)
        case .loading where request != nil && !stopped:
            requestImage(network: false, automaticDownload: false)
        case .ready: show(.ready)
        default: break
        }
        presentation?.stopSlideshow()
        updateToolButtons()
    }

    func updateSlideshow() {
        slideshow.cancelDeadline()
        guard slideshow.active, !slideshow.paused, displayedAsset != nil else { return }
        let failed: Bool
        switch status {
        case .ready: failed = false
        case .failure: failed = true
        default: return
        }
        slideshow.schedule(failed: failed, interval: preferences.integer(forKey: "slideshowInterval")) { [weak self] in
            guard let self, self.hasAccess(), let assets = self.assets else { return }
            guard let next = self.nextSlideshowPhoto(in: assets), self.slideshow.consecutiveFailures < assets.count else {
                self.stopSlideshow()
                return
            }
            self.select(next)
        }
    }
}
