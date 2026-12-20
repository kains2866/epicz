import AppKit

@MainActor
protocol GalleryHost: AnyObject {
    var gallery: ThumbnailGalleryCoordinator { get }
}

/// The canvas and strip stay mounted so cancelling never has to rebuild a selection or a draft.
@MainActor
final class ThumbnailGalleryCoordinator {
    private(set) var panel: ThumbnailGalleryView?
    private var lastPosition: (GalleryID, CGFloat)?
    private weak var responder: NSResponder?
    private var original: (GalleryID, ZoomableImageView.ImageViewport)?
    private var closing = false
    private var canMark: (() -> Bool)?
    private var markTitle: ((ThumbnailGalleryView) -> String)?
    var active: Bool { panel != nil }

    func present(in host: NSView, canvas: ZoomableImageView, snapshot: GallerySnapshot, selection: GallerySelection,
                 toggleStrip: @escaping () -> Void, canMark: @escaping () -> Bool = { false },
                 markTitle: @escaping (ThumbnailGalleryView) -> String = { _ in L10n.t("menu.mark", "标记这张") },
                 toggleMark: @escaping (ThumbnailGalleryView) -> Void = { _ in },
                 exportSelection: (([URL]) -> Void)? = nil,
                 finish: @escaping (ThumbnailGalleryView, Int?) -> Void) {
        guard !active, let id = snapshot.id(selection.focus), let window = host.window else { return }
        self.canMark = canMark
        self.markTitle = markTitle
        responder = window.firstResponder
        original = canvas.currentImage == nil ? nil : (id, canvas.imageViewport)
        let gallery = ThumbnailGalleryView(snapshot: snapshot, selection: selection,
                                          offset: lastPosition?.0 == id ? lastPosition?.1 : nil)
        panel = gallery
        gallery.onExit = { [weak self, weak gallery] target in
            guard let self, let gallery, self.panel === gallery, !self.closing else { return }
            self.closing = true
            defer { self.closing = false }
            finish(gallery, target)
        }
        gallery.onStrip = { [weak self] in
            self?.panel?.onExit?(nil)
            if self?.active == false { toggleStrip() }
        }
        gallery.onMark = { [weak gallery] in
            guard let gallery, gallery.canMark, canMark() else { return }
            toggleMark(gallery)
        }
        gallery.onExport = exportSelection
        gallery.frame = host.bounds
        gallery.autoresizingMask = [.width, .height]
        host.addSubview(gallery, positioned: .above, relativeTo: nil)
        host.setAccessibilityChildren([gallery])
        gallery.layoutSubtreeIfNeeded()
        gallery.takeFocus()
    }

    func dismiss(canvas: ZoomableImageView, target: Int?, current: GalleryID?) {
        guard let panel else { return }
        let id = target.flatMap(panel.snapshot.id) ?? current
        lastPosition = id.map { ($0, panel.offset) }
        let restore = target == nil && original?.0 == current ? original?.1 : nil
        let previous = responder as? NSView
        detach()
        canvas.superview?.layoutSubtreeIfNeeded()
        if let restore { canvas.applyImageViewport(restore) }
        if target == nil, let previous, previous.window === canvas.window, !previous.isHiddenOrHasHiddenAncestor,
           canvas.window?.makeFirstResponder(previous) == true { return }
        canvas.window?.makeFirstResponder(canvas)
    }

    func invalidate() {
        lastPosition = nil
        detach()
    }

    private func detach() {
        panel?.onExit = nil
        panel?.onStrip = nil
        panel?.onMark = nil
        panel?.suspend()
        panel?.superview?.setAccessibilityChildren(nil)
        panel?.removeFromSuperview()
        panel = nil
        responder = nil
        original = nil
        canMark = nil
        markTitle = nil
    }

    func validate(_ item: NSMenuItem, canEnter: Bool) -> Bool? {
        typealias Viewer = ViewerViewController
        if item.action == #selector(Viewer.toggleThumbnailGallery(_:)) {
            item.state = active ? .on : .off
            return active || canEnter
        }
        guard active else { return nil }
        switch item.action {
        case #selector(Viewer.zoomIn(_:)): return panel?.canEnlarge == true
        case #selector(Viewer.zoomOut(_:)): return panel?.canShrink == true
        case #selector(Viewer.toggleMark(_:)):
            if let panel { item.title = markTitle?(panel) ?? item.title }
            return panel?.canMark == true && canMark?() == true
        case #selector(Viewer.exportToFolder(_:)):
            return panel?.canExportSelection == true
        case #selector(Viewer.toggleFilmstrip(_:)),
             #selector(NSText.selectAll(_:)), #selector(NSWindow.toggleFullScreen(_:)), #selector(Viewer.closePhotosOrWindow(_:)),
             #selector(Viewer.showSettings(_:)), #selector(Viewer.showShortcuts(_:)), #selector(Viewer.openFolderPanel(_:)):
            return true
        default: return false
        }
    }
}
