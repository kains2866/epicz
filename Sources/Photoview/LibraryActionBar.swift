import AppKit

/// Bottom action surface shared by the library browser and its editable-original draft.
final class LibraryActionBar: NSVisualEffectView {
    let stack = NSStackView()

    init() {
        super.init(frame: .zero)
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

    func addGroupSpace() {
        guard let last = stack.arrangedSubviews.last else { return }
        stack.setCustomSpacing(8, after: last)
        let line = NSBox()
        line.boxType = .separator
        stack.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 22).isActive = true
        stack.setCustomSpacing(8, after: line)
    }

    static func icon(_ symbol: String, title: String, identifier: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            button.image = image.withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? image
            button.imagePosition = .imageOnly
        }
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.bezelStyle = .toolbar
        button.isBordered = false
        button.showsBorderOnlyWhileMouseInside = true
        button.setAccessibilityLabel(title)
        button.toolTip = title
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return button
    }
}

extension SystemPhotoLibraryViewController {
    func buildBrowseBar() -> LibraryActionBar {
        let bar = LibraryActionBar()
        bar.identifier = NSUserInterfaceItemIdentifier("photoLibrary.browse")
        let groups: [[(String, String, String, Selector)]] = [
            [("zoomIn", "plus.magnifyingglass", L10n.t("menu.zoomIn", "放大"), #selector(zoomIn(_:))),
             ("zoomOut", "minus.magnifyingglass", L10n.t("menu.zoomOut", "缩小"), #selector(zoomOut(_:))),
             ("fit", "arrow.down.right.and.arrow.up.left", L10n.t("menu.fit", "适应窗口"), #selector(zoomFit(_:))),
             ("actualSize", "1.magnifyingglass", L10n.t("menu.actualSize", "实际大小"), #selector(zoomActual(_:)))],
            [("rotateLeft", "rotate.left", L10n.t("menu.rotateCCW", "向左旋转 90°"), #selector(browseRotateLeft)),
             ("rotateRight", "rotate.right", L10n.t("menu.rotateCW", "向右旋转 90°"), #selector(browseRotateRight)),
             ("crop", "crop.rotate", L10n.t("split.mode.crop", "裁剪"), #selector(browseCrop))],
            [("slideshow", "play.fill", L10n.t("menu.slideshow", "幻灯片放映"), #selector(toggleSlideshow(_:))),
             ("strip", "photo.on.rectangle", L10n.t("menu.filmstrip", "缩略图栏"), #selector(toggleFilmstrip(_:)))],
            [("export", "square.and.arrow.down", L10n.t("menu.exportAs", "导出为…"), #selector(exportAs(_:))),
             ("edit", "pencil", L10n.t("menu.edit", "编辑"), #selector(beginEdit)),
             ("delete", "trash", Self.libraryDeletionMenuTitle, #selector(browseDelete))],
        ]
        for group in groups {
            bar.addGroupSpace()
            for (id, symbol, label, action) in group {
                let button = LibraryActionBar.icon(symbol, title: label, identifier: "photoLibrary.browse." + id, target: self, action: action)
                if action == #selector(browseDelete) { button.contentTintColor = .systemRed }
                bar.stack.addArrangedSubview(button)
            }
        }
        return bar
    }

    @objc func browseRotateLeft() { openDraft(intent: .left) }
    @objc func browseRotateRight() { openDraft(intent: .right) }
    @objc func browseCrop() { openDraft(intent: .crop) }
    @objc func browseDelete() { deleteFromPhotosLibrary(nil) }
}
