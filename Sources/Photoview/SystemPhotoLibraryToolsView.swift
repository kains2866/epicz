import AppKit

/// Only native input controls intercept gestures above the photo. The canvas
/// handles fit-mode window dragging and zoomed panning just as in folder views.
class LibraryChromeOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        var candidate = hit
        while let view = candidate, view !== self {
            if view is NSButton || view is NSSearchField || view is NSSegmentedControl || view is NSTextView { return hit }
            candidate = view.superview
        }
        return nil
    }
}

@MainActor
final class SystemPhotoLibraryToolsView: NSStackView {
    let corner: ViewerCornerBar
    let auxiliary = NSStackView()
    var sort: ToolbarButton { corner.sort }
    var info: ToolbarButton { corner.info }
    var pin: ToolbarButton { corner.pin }
    var share: ToolbarButton { corner.share }
    var pickFilter: ToolbarButton { corner.rating }
    var search: ToolbarButton { corner.search }
    let slideshow = ToolbarButton(frame: .zero)

    init(target: SystemPhotoLibraryViewController) {
        corner = ViewerCornerBar(target: target)
        super.init(frame: .zero)
        alignment = .centerY
        spacing = 6
        auxiliary.appearance = NSAppearance(named: .darkAqua)
        auxiliary.spacing = 2
        addArrangedSubview(corner)
        pickFilter.action = #selector(target.showPickFilterMenu(_:))
        search.action = #selector(target.showLibraryPhotoSearch(_:))
        configure(slideshow, key: "menu.slideshow", fallback: "幻灯片放映", symbol: "play.fill",
                  target: target, action: #selector(target.toggleSlideshow(_:)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ button: NSButton, key: String, fallback: String, symbol: String,
                           target: AnyObject, action: Selector) {
        let title = L10n.t(key, fallback)
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        button.contentTintColor = .white
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 24),
        ])
        button.title = title
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = target
        button.action = action
        auxiliary.addArrangedSubview(button)
    }
}

/// Both a single rendition and a batch own their staging directory until the last consumer releases it.
struct LibraryShareFiles {
    let urls: [URL]
    let owner: AnyObject

    @MainActor func copy(to board: NSPasteboard) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path) }) else { return false }
        let change = board.clearContents()
        guard board.writeObjects(urls.map { $0 as NSURL }) else { return false }
        retainUntilReplaced(on: board, change: change)
        return true
    }

    // Finder reads these URLs on Paste, potentially long after the viewer closes.
    @MainActor private func retainUntilReplaced(on board: NSPasteboard, change: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            withExtendedLifetime(owner) {
                if board.changeCount == change { retainUntilReplaced(on: board, change: change) }
            }
        }
    }
}

@MainActor
final class LibrarySharePresentation: NSObject, NSSharingServiceDelegate {
    let menu = NSMenu()
    private var files: LibraryShareFiles?
    private let pasteboard: NSPasteboard
    private var completion: (() -> Void)?
    private var service: NSSharingService?
    private var activeDelegate: LibrarySharePresentation?

    init(files: LibraryShareFiles, services: [NSSharingService], pasteboard: NSPasteboard, completion: @escaping () -> Void) {
        self.files = files
        self.pasteboard = pasteboard
        self.completion = completion
        super.init()
        let copy = menu.addItem(withTitle: L10n.t("menu.copy", "拷贝"), action: #selector(copyFiles), keyEquivalent: "")
        copy.target = self
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        if !services.isEmpty { menu.addItem(.separator()) }
        for service in services {
            let item = menu.addItem(withTitle: service.menuItemTitle, action: #selector(share(_:)), keyEquivalent: "")
            item.target = self
            item.image = service.image
            item.representedObject = service
        }
    }

    static func present(_ files: LibraryShareFiles, from anchor: NSView, completion: @escaping () -> Void) -> () -> Void {
        // Copy in the standard picker is a built-in action outside its proposed sharing services.
        let presentation = LibrarySharePresentation(files: files, services: NSSharingService.sharingServices(forItems: files.urls),
                                                     pasteboard: .general, completion: completion)
        // Install the caller's cancellation handler before AppKit enters menu tracking.
        DispatchQueue.main.async { [weak anchor, weak presentation] in
            guard let presentation, presentation.files != nil else { return }
            if let anchor, anchor.window != nil {
                presentation.menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.minX, y: anchor.bounds.minY), in: anchor)
            }
            presentation.dismissIfUnchosen()
        }
        return presentation.dismissIfUnchosen
    }

    func dismissIfUnchosen() {
        guard files != nil, service == nil else { return }
        menu.cancelTracking()
        finish()
    }

    @objc private func copyFiles() {
        guard let files, service == nil else { return }
        if !files.copy(to: pasteboard) { NSSound.beep() }
        finish()
    }

    @objc private func share(_ item: NSMenuItem) {
        guard let files, service == nil, let chosen = item.representedObject as? NSSharingService else { return }
        service = chosen
        activeDelegate = self
        chosen.delegate = self
        chosen.perform(withItems: files.urls)
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) { finish() }

    private func finish() {
        let done = completion
        completion = nil
        files = nil
        service = nil
        activeDelegate = nil
        done?()
    }
}
