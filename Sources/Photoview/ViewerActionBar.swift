import AppKit

/// A still viewer supplies its target and source-specific commands. The bar owns the buttons and their order.
@MainActor
struct ViewerBarAction {
    let id: String
    let symbol: String
    let title: String
    let selector: Selector

    init(_ id: String, _ symbol: String, _ title: String, _ selector: Selector) {
        self.id = id
        self.symbol = symbol
        self.title = title
        self.selector = selector
    }

    static func geometry(left: Selector, right: Selector, crop: Selector) -> [Self] {
        [Self("rotateLeft", "rotate.left", L10n.t("menu.rotateCCW", "向左旋转 90°"), left),
         Self("rotateRight", "rotate.right", L10n.t("menu.rotateCW", "向右旋转 90°"), right),
         Self("crop", "crop.rotate", L10n.t("menu.straighten", "裁剪与拉直…"), crop)]
    }

    func control(target: AnyObject, identifier: String) -> (view: NSView, button: ToolbarButton) {
        let (view, button) = ToolbarButton.iconButton(target: target, symbol: symbol, tip: title, action: selector,
                                                      size: NSSize(width: 36, height: 32), cornerRadius: 7,
                                                      tint: symbol == "trash" ? .systemRed : .labelColor)
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.title = ""
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(title)
        return (view, button)
    }
}

final class ViewerActionBar: NSVisualEffectView {
    let stack = NSStackView()
    private(set) var browseButtons: [ToolbarButton] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.masksToBounds = true
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func installBrowse(target: NSViewController, prefix: String, geometry: [ViewerBarAction],
                       sourceActions: [ViewerBarAction]) {
        typealias Action = ViewerBarAction
        typealias Viewer = ViewerViewController
        identifier = NSUserInterfaceItemIdentifier(prefix)
        heightAnchor.constraint(equalToConstant: 46).isActive = true
        let zoom = [Action("zoomIn", "plus.magnifyingglass", L10n.t("menu.zoomIn", "放大"), #selector(Viewer.zoomIn(_:))),
                    Action("zoomOut", "minus.magnifyingglass", L10n.t("menu.zoomOut", "缩小"), #selector(Viewer.zoomOut(_:))),
                    Action("fit", "arrow.down.right.and.arrow.up.left", L10n.t("menu.fit", "适应窗口"), #selector(Viewer.zoomFit(_:))),
                    Action("actualSize", "1.magnifyingglass", L10n.t("menu.actualSize", "实际大小"), #selector(Viewer.zoomActual(_:)))]
        let presentation = [Action("slideshow", "play.fill", ShortcutAction.slideshow.title, #selector(Viewer.toggleSlideshow(_:))),
                            Action("strip", "photo.on.rectangle", L10n.t("menu.filmstrip", "缩略图栏"), #selector(Viewer.toggleFilmstrip(_:)))]
        let export = Action("export", "square.and.arrow.down", L10n.t("menu.exportAs", "导出为…"), #selector(Viewer.exportAs(_:)))
        for (index, group) in [zoom, geometry, presentation, [export] + sourceActions].enumerated() {
            if index > 0 { addGroupSpace() }
            for action in group {
                let control = action.control(target: target, identifier: prefix + "." + action.id)
                stack.addArrangedSubview(control.view)
                browseButtons.append(control.button)
            }
        }
    }

    @discardableResult
    static func updateSlideshowControl(_ button: NSButton, active: Bool) -> String {
        let title = active ? L10n.t("menu.slideshowStop", "停止幻灯片放映") : ShortcutAction.slideshow.title
        if let image = NSImage(systemSymbolName: active ? "stop.fill" : "play.fill", accessibilityDescription: title) {
            button.image = image.withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? image
        }
        button.setAccessibilityLabel(title)
        return title
    }

    private func addGroupSpace() {
        guard let last = stack.arrangedSubviews.last else { return }
        stack.setCustomSpacing(8, after: last)
        let line = NSBox()
        line.boxType = .separator
        stack.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 22).isActive = true
        stack.setCustomSpacing(8, after: line)
    }
}

extension SystemPhotoLibraryViewController {
    func buildBrowseBar() -> ViewerActionBar {
        let bar = ViewerActionBar()
        bar.installBrowse(target: self, prefix: "photoLibrary.browse",
                          geometry: ViewerBarAction.geometry(left: #selector(browseRotateLeft), right: #selector(browseRotateRight), crop: #selector(browseCrop)),
                          sourceActions: [ViewerBarAction("edit", "pencil", L10n.t("menu.edit", "编辑"), #selector(beginEdit)),
                                          ViewerBarAction("delete", "trash", Self.libraryDeletionMenuTitle, #selector(browseDelete))])
        return bar
    }

    @objc func browseRotateLeft() { openDraft(intent: .left) }
    @objc func browseRotateRight() { openDraft(intent: .right) }
    @objc func browseCrop() { openDraft(intent: .crop) }
    @objc func browseDelete() { deleteFromPhotosLibrary(nil) }
}
