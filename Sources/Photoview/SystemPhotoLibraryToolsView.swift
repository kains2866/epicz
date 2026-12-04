import AppKit

/// Unoccupied space in the full-size content view acts as the window title bar.
final class LibraryTitleBar: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

@MainActor
final class SystemPhotoLibraryToolsView: NSStackView {
    let sort = ToolbarButton(frame: .zero)
    let pickFilter = ToolbarButton(frame: .zero)
    let search = ToolbarButton(frame: .zero)
    let info = ToolbarButton(frame: .zero)
    let pin = ToolbarButton(frame: .zero)
    let share = ToolbarButton(frame: .zero)
    let slideshow = ToolbarButton(frame: .zero)
    let playVideo = ToolbarButton(frame: .zero)

    init(target: SystemPhotoLibraryViewController) {
        super.init(frame: .zero)
        spacing = 2
        edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        let material = NSVisualEffectView()
        material.material = .hudWindow
        material.blendingMode = .withinWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 8
        material.layer?.masksToBounds = true
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material, positioned: .below, relativeTo: nil)
        configure(sort, key: "menu.sort", fallback: "排序方式", symbol: "arrow.up.arrow.down",
                  target: target, action: #selector(target.showSortMenu(_:)))
        configure(pickFilter, key: "menu.pickFilter", fallback: "筛选", symbol: "line.3.horizontal.decrease.circle",
                  target: target, action: #selector(target.showPickFilterMenu(_:)))
        configure(search, key: "photoSearch.field", fallback: "搜索照片", symbol: "magnifyingglass",
                  target: target, action: #selector(target.showLibraryPhotoSearch(_:)))
        configure(info, key: "menu.info", fallback: "照片信息", symbol: "info.circle",
                  target: target, action: #selector(target.toggleInfoPanel(_:)))
        configure(pin, key: "menu.pin", fallback: "窗口置顶", symbol: "pin",
                  target: target, action: #selector(target.togglePinned(_:)))
        configure(slideshow, key: "menu.slideshow", fallback: "幻灯片放映", symbol: "play.fill",
                  target: target, action: #selector(target.toggleSlideshow(_:)))
        configure(share, key: "menu.share", fallback: "分享…", symbol: "square.and.arrow.up",
                  target: target, action: #selector(target.shareCurrent(_:)))
        configure(playVideo, key: "photoLibrary.playVideo", fallback: "播放或暂停视频", symbol: "playpause",
                  target: target, action: #selector(target.toggleVideoPlayback(_:)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ button: NSButton, key: String, fallback: String, symbol: String,
                           target: AnyObject, action: Selector) {
        let title = L10n.t(key, fallback)
        button.identifier = NSUserInterfaceItemIdentifier(key)
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        button.contentTintColor = .labelColor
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
        addArrangedSubview(button)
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
