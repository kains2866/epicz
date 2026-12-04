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

    @MainActor func copy(to board: NSPasteboard, replacing generation: Int? = nil) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path) }),
              generation == nil || generation == board.changeCount else { return false }
        let change = board.clearContents()
        guard board.writeObjects(urls.map { $0 as NSURL }) else { return false }
        retainUntilReplaced(on: board, change: change)
        return true
    }

    /// The system picker's Copy action can publish public.url and report dismissal without a service.
    /// Only adopt a new pasteboard generation containing precisely this export's URLs.
    @MainActor func adoptNativeCopy(on board: NSPasteboard, since lastRead: inout Int) -> Bool {
        let change = board.changeCount
        guard change != lastRead, board.availableType(from: [.fileURL, .URL]) != nil,
              let items = board.pasteboardItems, items.count == urls.count,
              let copied = board.readObjects(forClasses: [NSURL.self]) as? [URL], copied.count == urls.count,
              board.changeCount == change else { return false }
        lastRead = change
        guard copied.allSatisfy(\.isFileURL),
              copied.map({ $0.resolvingSymlinksInPath() }) == urls.map({ $0.resolvingSymlinksInPath() }) else { return false }
        if items.allSatisfy({ $0.types.contains(.fileURL) && !$0.types.contains(.URL) }) {
            retainUntilReplaced(on: board, change: change)
            return true
        }
        return copy(to: board, replacing: change)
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
final class LibrarySharePresentation: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    let menu = NSMenu()
    private var files: LibraryShareFiles?
    private let pasteboard: NSPasteboard
    private weak var anchor: NSView?
    private(set) var picker: NSSharingServicePicker?
    private var initialChange: Int?
    private var completion: (() -> Void)?
    private var service: NSSharingService?
    private var activeDelegate: LibrarySharePresentation?

    init(files: LibraryShareFiles, anchor: NSView, pasteboard: NSPasteboard, completion: @escaping () -> Void) {
        self.anchor = anchor
        self.files = files
        self.pasteboard = pasteboard
        self.completion = completion
        super.init()
        let copy = menu.addItem(withTitle: L10n.t("menu.copy", "拷贝"), action: #selector(copyFiles), keyEquivalent: "")
        copy.target = self
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        let share = menu.addItem(withTitle: L10n.t("menu.share", "分享…"), action: #selector(showPicker), keyEquivalent: "")
        share.target = self
        share.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
    }

    static func present(_ files: LibraryShareFiles, from anchor: NSView, completion: @escaping () -> Void) -> () -> Void {
        // Copy in the standard picker is a built-in action outside its proposed sharing services.
        let presentation = LibrarySharePresentation(files: files, anchor: anchor, pasteboard: .general, completion: completion)
        // Install the caller's cancellation handler before AppKit enters menu tracking.
        DispatchQueue.main.async { [weak anchor, weak presentation] in
            guard let presentation, presentation.files != nil else { return }
            if let anchor, anchor.window != nil {
                presentation.menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.minX, y: anchor.bounds.minY), in: anchor)
            }
            if presentation.picker == nil { presentation.dismissIfUnchosen() }
        }
        return presentation.dismissIfUnchosen
    }

    func dismissIfUnchosen() {
        guard files != nil, service == nil else { return }
        menu.cancelTracking()
        picker?.close()
        finish()
    }

    @objc private func copyFiles() {
        guard let files, service == nil else { return }
        if !files.copy(to: pasteboard) { NSSound.beep() }
        finish()
    }

    @objc private func showPicker() {
        guard let files, picker == nil, let anchor, anchor.window != nil else { return }
        let picker = NSSharingServicePicker(items: files.urls)
        self.picker = picker
        initialChange = pasteboard.changeCount
        picker.delegate = self
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        checkOpenPicker()
    }

    private func checkOpenPicker() {
        guard let files, var lastRead = initialChange, service == nil else { return }
        if files.adoptNativeCopy(on: pasteboard, since: &lastRead) {
            initialChange = nil
            dismissIfUnchosen()
        } else {
            initialChange = lastRead
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.checkOpenPicker() }
        }
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard files != nil else { return }
        self.service = service
        if service == nil { finish() } else { activeDelegate = self }
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, delegateFor service: NSSharingService) -> NSSharingServiceDelegate? {
        guard files != nil else { return nil }
        self.service = service
        activeDelegate = self
        return self
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) { finish(allowPendingCopy: false) }

    private func finish(allowPendingCopy: Bool = true) {
        if let files, var lastRead = initialChange {
            let board = pasteboard, deadline = allowPendingCopy ? DispatchTime.now() + 2 : .now()
            // Allow an in-flight pasteboard write to complete after the native picker closes.
            func checkDismissedPicker() {
                if !files.adoptNativeCopy(on: board, since: &lastRead), DispatchTime.now() < deadline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { checkDismissedPicker() }
                }
            }
            checkDismissedPicker()
        }
        picker?.delegate = nil
        picker = nil
        let done = completion
        completion = nil
        files = nil
        service = nil
        activeDelegate = nil
        done?()
    }
}
