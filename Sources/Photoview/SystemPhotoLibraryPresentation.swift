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
        if slideshow.active, [36, 76].contains(event.keyCode),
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

    /// Size the first row against the resting magnifier. Use the same filename allowance
    /// throughout a search so selecting a result with a different name cannot move the search.
    func placeTitleBar() -> CGFloat {
        let width = view.bounds.width
        let lights = ViewerTitleLayout.leadingPosition(in: view)
        albumLeading.constant = lights.inset
        titleCenter.constant = lights.centerY
        let showsFilename = preferences.object(forKey: "showFileName") as? Bool ?? true
        filenameLeading.constant = showsFilename ? 4 : 0
        let albumWidth = min(albums.intrinsicContentSize.width, 160)
        let countWidth = max(searchPositionMinimumWidth, position.intrinsicContentSize.width)
        searchPositionWidth.constant = countWidth
        let available = width - ViewerTitleLayout.trailingInset - tools.corner.fixedControlsWidth - 8
        let countHUDWidth = countWidth + 2 * ViewerFilenameHUD.padding
        let metadata = lights.inset + albumWidth + 8 + countHUDWidth + filenameLeading.constant + 4 + tools.auxiliary.fittingSize.width
        let budget = available - metadata
        let nameWidth = filename.intrinsicContentSize.width + 2 * ViewerFilenameHUD.padding
        filenameWidth.constant = filenameHUD.isHidden ? 0 : min(nameWidth, ViewerTitleLayout.filenameBudget, max(0, budget - 32))
        return toolbarVisible ? budget - (showsFilename ? ViewerTitleLayout.filenameBudget : 0) : available - lights.inset
    }

    func updateLayout() {
        titleBar.isHidden = isPeeking || slideshow.active || (!toolbarVisible && !searchIsMounted)
        titleMetadata.isHidden = !toolbarVisible
        tools.corner.showBrowsingControls(toolbarVisible)
        updateSearchPlacement()
        strip.isHidden = isPeeking || !stripVisible || (slideshow.active && !slideControlsVisible)
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        updateDetailsPresentation()
        view.layoutSubtreeIfNeeded()
    }

    func updateSearchPlacement() {
        let inlineSpace = placeTitleBar()
        let corner = tools.corner
        if searchIsMounted, !titleBar.isHidden {
            searchController.fit(inlineSpace: inlineSpace, windowWidth: view.bounds.width)
        }
        corner.setSearchVisible(!titleBar.isHidden)
        overlaysBelowToolbar.isActive = !titleBar.isHidden
        overlaysBelowToolbar.constant = corner.isFloatingSearchVisible ? ViewerTitleLayout.floatingSearchBottom - Self.titleBarHeight : 0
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
        guard canUseSavedStill, reviewView == nil, let assets, assets.count > 1 else { return false }
        if let slideshowHasMultiplePhotos { return slideshowHasMultiplePhotos }
        // Eligibility belongs to the visible snapshot. Start near the displayed photo to avoid scanning earlier videos.
        let count = assets.count
        let positions = (0..<count).lazy.map { (self.index + $0) % count }
        var photos = positions.filter { !assets.item(at: $0).isVideo }.makeIterator()
        let hasMultiplePhotos = photos.next() != nil && photos.next() != nil
        slideshowHasMultiplePhotos = hasMultiplePhotos
        return hasMultiplePhotos
    }

    private func nextSlideshowPhoto(in assets: LibraryAssets) -> Int? {
        guard assets.count > 1 else { return nil }
        return (1..<assets.count).lazy.map { (self.index + $0) % assets.count }
            .first { !assets.item(at: $0).isVideo }
    }

    @objc func toggleSlideshow(_ sender: Any?) {
        if slideshow.active { stopSlideshow(); return }
        guard canStartSlideshow, let window = view.window, window.attachedSheet == nil, !presentation(in: window).exiting else { return }
        stopMotion()
        canvas.endPeek()
        endComparison(resume: true)
        slideshow.start()
        canvasAboveStrip.isActive = false
        canvasToBottom.isActive = true
        updateLayout()
        canvas.fit()
        refreshInspection()
        updatePagingControls()
        updatePointerTracking()
        NotificationCenter.default.addObserver(self, selector: #selector(slideMenuOpened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(slideMenuClosed(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        flashSlideshowHint(.started(slideshowInterval))
        canvas.onSingleClick = { [weak self] in self?.toggleSlideshowPause() }
        presentation(in: window).startSlideshow()
        updateToolButtons()
        focusCanvas()
        if case .cloud = status { requestImage(network: true) }
        updateSlideshow()
    }

    private var slideshowInterval: Int {
        let interval = preferences.integer(forKey: "slideshowInterval")
        return ViewerViewController.slideshowIntervals.contains(interval) ? interval : 3
    }

    private func flashSlideshowHint(_ hint: SlideshowHint) {
        hideSlideHint?.cancel()
        slideHint.message.stringValue = hint.text
        slideHint.isHidden = false
        NSAccessibility.post(element: view, notification: .announcementRequested,
                             userInfo: [.announcement: hint.text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        let hide = DispatchWorkItem { [weak self] in self?.slideHint.isHidden = true }
        hideSlideHint = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + hint.duration, execute: hide)
    }

    func updatePointerTracking() {
        if let pointerTracking { view.removeTrackingArea(pointerTracking) }
        pointerTracking = nil
        guard !stopped else { return }
        let activity: NSTrackingArea.Options = slideshow.active ? .activeInKeyWindow : .activeAlways
        let tracking = NSTrackingArea(rect: .zero, options: [activity, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self)
        pointerTracking = tracking
        view.addTrackingArea(tracking)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = view.convert(event.locationInWindow, from: nil)
        guard slideshow.active else { movePagingPointer(to: point); return }
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let mode = ViewerViewController.toolbarMode
        let inZone = ViewerControlVisibility.zones(at: point, in: view.bounds).contains(.bottom)
        hideSlideControls?.cancel()
        if mode == .mouseMove || inZone { setSlideControlsVisible(true) }
        guard slideControlsVisible else { return }
        if mode != .mouseMove, isOverSlideControls(point) { return }
        scheduleSlideControlsHide(after: mode == .mouseMove || inZone ? 3 : 1)
    }

    override func mouseExited(with event: NSEvent) {
        guard let pointerTracking, event.trackingArea === pointerTracking else { super.mouseExited(with: event); return }
        if slideshow.active { scheduleSlideControlsHide(after: 1) }
        else { exitPagingPointer() }
    }

    private func scheduleSlideControlsHide(after seconds: Double) {
        hideSlideControls?.cancel()
        let hide = DispatchWorkItem { [weak self] in self?.setSlideControlsVisible(false) }
        hideSlideControls = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: hide)
    }

    private func setSlideControlsVisible(_ visible: Bool) {
        guard slideControlsVisible != visible else { return }
        slideControlsVisible = visible
        updateLayout()
        updateBrowseBar()
    }

    @objc private func slideMenuOpened(_ note: Notification) {
        guard let menu = note.object as? NSMenu, menu.supermenu == nil,
              menu === canvas.menu || menu.items.contains(where: { $0.target === self && $0.action == #selector(performLibraryContextCommand(_:)) }) else { return }
        slideshow.trackingMenu = menu
        slideshow.cancelDeadline()
    }

    @objc private func slideMenuClosed(_ note: Notification) {
        guard let menu = note.object as? NSMenu, menu === slideshow.trackingMenu else { return }
        slideshow.trackingMenu = nil
        updateSlideshow()
    }

    private func toggleSlideshowPause() {
        guard slideshow.active else { return }
        slideshow.togglePause()
        flashSlideshowHint(slideshow.paused ? .paused : .resumed)
        updateSlideshow()
    }

    func stopSlideshow() {
        guard slideshow.active else { return }
        slideshow.stop()
        updatePointerTracking()
        hideSlideControls?.cancel()
        slideControlsVisible = false
        NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSMenu.didEndTrackingNotification, object: nil)
        canvasToBottom.isActive = false
        canvasAboveStrip.isActive = true
        canvas.onSingleClick = nil
        updateLayout()
        refreshInspection()
        flashSlideshowHint(.stopped)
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
        guard slideshow.active, !slideshow.paused, slideshow.trackingMenu == nil, displayedAsset != nil else { return }
        let failed: Bool
        switch status {
        case .ready: failed = false
        case .failure: failed = true
        default: return
        }
        slideshow.schedule(failed: failed, interval: slideshowInterval) { [weak self] in
            guard let self, self.hasAccess(), let assets = self.assets else { return }
            guard let next = self.nextSlideshowPhoto(in: assets), self.slideshow.consecutiveFailures < assets.count else {
                self.stopSlideshow()
                return
            }
            self.select(next)
        }
    }
}
