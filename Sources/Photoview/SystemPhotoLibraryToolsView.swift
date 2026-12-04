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
    let pickFilter = ToolbarButton(frame: .zero)
    let search = ToolbarButton(frame: .zero)
    let slideshow = ToolbarButton(frame: .zero)

    init(target: SystemPhotoLibraryViewController) {
        corner = ViewerCornerBar(target: target)
        super.init(frame: .zero)
        alignment = .centerY
        spacing = 6
        auxiliary.appearance = NSAppearance(named: .darkAqua)
        auxiliary.spacing = 2
        addArrangedSubview(auxiliary)
        addArrangedSubview(corner)
        configure(pickFilter, key: "menu.pickFilter", fallback: "筛选", symbol: "line.3.horizontal.decrease.circle",
                  target: target, action: #selector(target.showPickFilterMenu(_:)))
        configure(search, key: "photoSearch.field", fallback: "搜索照片", symbol: "magnifyingglass",
                  target: target, action: #selector(target.showLibraryPhotoSearch(_:)))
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

/// Keep the delegate and temporary file alive after the user picks a service, even if
/// the viewer closes before Mail, AirDrop, or another service finishes with the file.
@MainActor
final class LibrarySharePresentation: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let picker: NSSharingServicePicker
    private var service: NSSharingService?
    private var completion: (() -> Void)?
    private var activeDelegate: LibrarySharePresentation?

    init(picker: NSSharingServicePicker, completion: @escaping () -> Void) {
        self.picker = picker
        self.completion = completion
        super.init()
        picker.delegate = self
    }

    static func present(_ urls: [URL], from anchor: NSView, completion: @escaping () -> Void) -> () -> Void {
        let presentation = LibrarySharePresentation(picker: NSSharingServicePicker(items: urls), completion: completion)
        presentation.picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        return presentation.dismissIfUnchosen
    }

    func dismissIfUnchosen() {
        guard completion != nil, service == nil else { return }
        picker.close()
        if service == nil { finish() }
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        self.service = service
        if service == nil { finish() } else { activeDelegate = self }
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
                              delegateFor sharingService: NSSharingService) -> NSSharingServiceDelegate? {
        service = sharingService
        activeDelegate = self
        return self
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) { finish() }

    deinit {
        // The owner can disappear before AppKit ever shows the picker.
        if let completion { DispatchQueue.main.async { completion() } }
    }

    private func finish() {
        let done = completion
        completion = nil
        done?()
        service = nil
        activeDelegate = nil
    }
}
