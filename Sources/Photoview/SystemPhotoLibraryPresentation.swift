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
        canvas.onKeyIntercept = { [weak self] event in
            if self?.slideshow.active == true, event.keyCode == 36,
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                if !event.isARepeat { self?.toggleSlideshowPause() }
                return true
            }
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .peek:
                if !event.isARepeat, self?.isPeeking == false { self?.peekKey = (event.keyCode, event.timestamp) }
                return false
            case .slideshow: return event.isARepeat
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen, .info, .pinWindow, .share:
                return false
            default:
                return true
            }
        }
    }

    @objc func toggleToolbar(_ sender: Any?) {
        guard libraryToolsAvailable, !isPeeking else { return }
        toolbarVisible.toggle()
        updateLayout()
        focusCanvas()
    }

    func updateLayout() {
        let hideToolbar = isPeeking || !toolbarVisible
        for control in [albums, position, tools, editButton] as [NSView] { control.isHidden = hideToolbar }
        if hideToolbar {
            toolbarBottom.isActive = false
            canvasTop.isActive = true
        } else {
            canvasTop.isActive = false
            toolbarBottom.isActive = true
        }
        strip.isHidden = isPeeking || !stripVisible
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        detailsLabel.isHidden = isPeeking || !showsInfo
        view.layoutSubtreeIfNeeded()
    }

    @objc func toggleLibraryPagingZoom(_ sender: Any?) {
        guard libraryToolsAvailable else { return }
        preferences.set(!preferences.bool(forKey: Self.pagingZoomKey), forKey: Self.pagingZoomKey)
        pendingZoom = nil
    }

    func beginPeek() -> Bool {
        guard let window = view.window, let selected, canvas.debugHasImage, libraryToolsAvailable,
              !isPeeking, !slideshow.active, !presentation(in: window).entering, !window.styleMask.contains(.fullScreen) else { return false }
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
        guard !stopped, hasAccess() else { return }
        if let index = assets?.index(of: saved.item) { select(index) }
        if selected?.id == saved.item {
            if canvas.debugHasImage { canvas.applyViewState(saved.zoom) } else { pendingZoom = saved.zoom }
        } else if assets == nil {
            restoreSelection = (saved.item, index, nil)
            restoredPeekZoom = (saved.item, saved.zoom)
        }
        focusCanvas()
    }

    func finishTemporaryPreview() { canvas.endPeek() }

    @objc func toggleSlideshow(_ sender: Any?) {
        if slideshow.active { stopSlideshow(); return }
        guard libraryToolsAvailable, let window = view.window, (assets?.count ?? 0) > 1 else { return }
        canvas.endPeek()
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
        guard slideshow.active, !slideshow.paused else { return }
        let failed: Bool
        switch status {
        case .ready: failed = false
        case .failure: failed = true
        default: return
        }
        slideshow.schedule(failed: failed, interval: preferences.integer(forKey: "slideshowInterval")) { [weak self] in
            guard let self, self.hasAccess(), let count = self.assets?.count else { return }
            if count < 2 || self.slideshow.consecutiveFailures >= count { self.stopSlideshow(); return }
            self.select((self.index + 1) % count)
        }
    }
}
