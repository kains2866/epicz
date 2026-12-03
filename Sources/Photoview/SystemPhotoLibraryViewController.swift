import AppKit
import Photos

final class SystemPhotoLibraryViewController: NSViewController, NSMenuItemValidation {
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onAccessLost: ((LibraryPermission) -> Void)?

    private let editing: LibraryEditingProviding
    private let browser = NSView()
    private let editButton = NSButton()
    private var editor: SystemPhotoLibraryEditView?
    var isEditingLibraryPhoto: Bool { editor != nil }
    var protectsEditDraft: Bool { editor?.protectsDraft == true }
    private let source: SystemLibraryProviding
    private let canvas = ZoomableImageView()
    let inspect = ViewerInspectState()
    private let strip = FilmstripView()
    private let albums = NSPopUpButton()
    private let position = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    private let notice = NSStackView()
    private lazy var thumbnails = SystemPhotoLibraryFilmstrip(strip: strip, source: source)
    private var stripHeight: NSLayoutConstraint!

    private var albumID: String?
    private var assets: LibraryAssets?
    private var selected: LibraryImageItem?
    private var index = 0
    private var restoreSelection: (id: String, index: Int, paused: Status?)?
    private var loadGeneration = 0
    private var imageGeneration = 0
    private var request: Int32?
    private var stopped = false

    private enum Status {
        case ready, loading, empty, cloud, downloading(Int), failure(network: Bool)

        var awaitingAction: Status? {
            switch self {
            case .cloud, .failure: return self
            default: return nil
            }
        }
    }
    private var status = Status.loading

    convenience init(source: SystemLibraryProviding) {
        self.init(source: source, editing: SystemPhotoLibraryEditing())
    }

    init(source: SystemLibraryProviding, editing: LibraryEditingProviding) {
        self.editing = editing
        self.source = source
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 850, height: 600))
        browser.frame = view.bounds
        browser.autoresizingMask = [.width, .height]
        view.addSubview(browser)
        editButton.identifier = NSUserInterfaceItemIdentifier("menu.edit")
        editButton.title = L10n.t("menu.edit", "编辑")
        editButton.bezelStyle = .rounded
        editButton.target = self
        editButton.action = #selector(beginEdit)
        editButton.isEnabled = false
        albums.target = self
        albums.action = #selector(changeAlbum(_:))
        albums.setAccessibilityLabel(L10n.t("photoLibrary.albums", "相簿"))
        albums.cell?.lineBreakMode = .byTruncatingTail
        position.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        position.textColor = .secondaryLabelColor
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.black.cgColor
        message.textColor = .white
        message.alignment = .center
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(statusAction(_:))
        notice.orientation = .vertical
        notice.alignment = .centerX
        notice.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        notice.wantsLayer = true
        notice.layer?.cornerRadius = 6
        notice.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        notice.addArrangedSubview(message)
        notice.addArrangedSubview(button)
        for child in [canvas, inspect.histogramView, strip, albums, position, editButton, notice] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            browser.addSubview(child)
        }
        stripHeight = strip.heightAnchor.constraint(equalToConstant: FilmstripView.stripHeight)
        NSLayoutConstraint.activate([
            albums.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            albums.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            albums.trailingAnchor.constraint(lessThanOrEqualTo: position.leadingAnchor, constant: -8),
            position.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            position.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: -8),
            editButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            editButton.centerYAnchor.constraint(equalTo: albums.centerYAnchor),
            canvas.topAnchor.constraint(equalTo: albums.bottomAnchor, constant: 6),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: strip.topAnchor),
            inspect.histogramView.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 16),
            inspect.histogramView.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stripHeight,
            notice.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            notice.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            notice.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -16),
        ])
        populateMenu([])
        show(.loading)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard !stopped else { return }
        configureInput()
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        guard hasAccess() else { return }
        source.observe { [weak self] in self?.reload() }
        reload()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusCanvas()
    }

    private func focusCanvas() {
        if let editor { editor.focus() } else { view.window?.makeFirstResponder(canvas) }
    }

    @objc private func beginEdit() {
        guard editor == nil, let selected, hasAccess() else { return }
        let draft = SystemPhotoLibraryEditView(item: selected, provider: editing)
        editor = draft
        draft.checkAccess = { [weak self] in self?.hasAccess() == true }
        let paused = status.awaitingAction
        draft.onFinish = { [weak self] in
            guard let self else { return }
            self.dismissEdit()
            self.refreshScope(restoring: (selected.id, paused))
        }
        cancelImage()
        canvas.set(image: nil, resetToFit: true, isNew: true)
        browser.isHidden = true
        draft.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(draft)
        NSLayoutConstraint.activate([
            draft.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            draft.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            draft.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            draft.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        draft.prepare()
    }

    private func dismissEdit() {
        guard let draft = editor else { return }
        editor = nil
        draft.stop()
        draft.removeFromSuperview()
        browser.isHidden = false
        focusCanvas()
    }

    private func configureInput() {
        canvas.onNavigate = { [weak self] in self?.navigate($0, bounce: true) }
        canvas.onMouseWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        canvas.onFirst = { [weak self] in self?.goFirst(nil) }
        canvas.onLast = { [weak self] in self?.goLast(nil) }
        canvas.onToggleFilmstrip = { [weak self] in self?.toggleFilmstrip(nil) }
        canvas.onToggleFullscreen = { [weak self] in self?.view.window?.toggleFullScreen(nil) }
        canvas.onMouseDown = { [weak self] in self?.focusCanvas() }
        let menu = NSMenu()
        for (command, selector) in [(ShortcutAction.histogram, #selector(toggleHistogram(_:))),
                                    (.clipping, #selector(toggleClipping(_:))),
                                    (.focusPeaking, #selector(toggleFocusPeaking(_:)))] {
            menu.addItem(withTitle: command.title, action: selector, keyEquivalent: "").target = self
        }
        canvas.menu = menu
        canvas.onImageSet = { [weak self] in
            guard let self else { return }
            self.inspect.histogramView.histogram = nil
            self.canvas.setInspectMask(nil)
            self.refreshInspection()
        }
        canvas.onKeyIntercept = { [weak self] event in
            guard let action = Shortcuts.action(for: event) else { return false }
            switch action {
            case .histogram: self?.toggleHistogram(nil); return true
            case .clipping: self?.toggleClipping(nil); return true
            case .focusPeaking: self?.toggleFocusPeaking(nil); return true
            case .prev, .next, .first, .last, .zoomIn, .zoomOut, .zoomAtPointer, .actualSize, .filmstrip, .fullscreen:
                return false
            default:
                return true
            }
        }
        thumbnails.onSelect = { [weak self] index in self?.select(index) }
        thumbnails.onPermissionChanged = { [weak self] in _ = self?.hasAccess() }
        strip.onWheelNavigate = { [weak self] in self?.navigate($0, bounce: false) }
        strip.collectionView.onClick = { [weak self] index, _ in
            self?.select(index)
            self?.focusCanvas()
        }
        strip.collectionView.onBlankClick = { [weak self] in self?.focusCanvas() }
    }

    private var canInspect: Bool { !stopped && editor == nil && canvas.currentImage != nil }

    private func refreshInspection() {
        let image = canInspect ? canvas.currentImage : nil
        inspect.histogramView.isHidden = !inspect.showHistogram || image == nil
        inspect.refresh(on: canvas, image: image, canApply: { [weak self] in self?.hasAccess() == true })
    }

    private func toggleInspection(_ flag: ReferenceWritableKeyPath<ViewerInspectState, Bool>) {
        guard canInspect, hasAccess() else { return }
        inspect[keyPath: flag].toggle()
        refreshInspection()
    }

    @objc func toggleHistogram(_ sender: Any?) { toggleInspection(\.showHistogram) }
    @objc func toggleClipping(_ sender: Any?) { toggleInspection(\.showClipping) }
    @objc func toggleFocusPeaking(_ sender: Any?) { toggleInspection(\.showPeaking) }

    @objc private func didBecomeActive() { refreshScope() }

    private func refreshScope(restoring pause: (id: String, status: Status?)? = nil) {
        guard hasAccess() else { return }
        // PhotoKit can narrow the accessible set without changing the mapped permission.
        clearSnapshot(rememberSelection: true)
        if let pause, restoreSelection?.id == pause.id { restoreSelection?.paused = pause.status }
        populateMenu([])
        show(.loading)
        reload()
    }

    private func hasAccess() -> Bool {
        guard !stopped else { return false }
        let permission = source.permission
        guard permission == .allowed else {
            stop()
            onAccessLost?(permission)
            return false
        }
        return true
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        dismissEdit()
        NotificationCenter.default.removeObserver(self)
        if isViewLoaded {
            clearSnapshot()
            albums.removeAllItems()
            show(.ready)
        }
        source.stop()
    }

    @objc func openFolderPanel(_ sender: Any?) { if editor == nil { onOpen?() } }

    @objc func closePhotosOrWindow(_ sender: Any?) { if !protectsEditDraft { onClose?() } }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(closePhotosOrWindow(_:)):
            menuItem.title = L10n.t("menu.closePhotos", "关闭照片")
            return onClose != nil && !protectsEditDraft
        case #selector(openFolderPanel(_:)): return onOpen != nil && editor == nil
        case #selector(toggleFilmstrip(_:)): return !stopped && editor == nil
        case #selector(toggleHistogram(_:)): menuItem.state = inspect.showHistogram ? .on : .off
        case #selector(toggleClipping(_:)): menuItem.state = inspect.showClipping ? .on : .off
        case #selector(toggleFocusPeaking(_:)): menuItem.state = inspect.showPeaking ? .on : .off
        default: return selected != nil && editor == nil
        }
        return canInspect && source.permission == .allowed
    }

    private func populateMenu(_ available: [LibraryAlbum]) {
        let menu = NSMenu()
        menu.addItem(withTitle: L10n.t("photoLibrary.allPhotos", "所有照片"), action: nil, keyEquivalent: "")
        for album in available {
            let item = NSMenuItem(title: album.title, action: nil, keyEquivalent: "")
            item.representedObject = album.id
            menu.addItem(item)
        }
        albums.menu = menu
        let selectedIndex = albumID.flatMap { id in available.firstIndex { $0.id == id } }
        albums.selectItem(at: selectedIndex.map { $0 + 1 } ?? 0)
    }

    @objc private func changeAlbum(_ sender: NSPopUpButton) {
        let next = sender.selectedItem?.representedObject as? String
        guard editor == nil, !stopped, next != albumID else { return }
        albumID = next
        clearSnapshot()
        show(.loading)
        focusCanvas()
        reload()
    }

    private func clearSnapshot(rememberSelection: Bool = false) {
        let previous = selected.map { ($0.id, index, status.awaitingAction) } ?? restoreSelection
        cancelImage()
        selected = nil
        editButton.isEnabled = false
        restoreSelection = rememberSelection ? previous : nil
        assets = nil
        index = 0
        position.stringValue = ""
        thumbnails.replace(with: nil)
        canvas.set(image: nil, resetToFit: true, isNew: false)
    }

    private func reload() {
        guard hasAccess() else { return }
        editor?.setValidating(true)
        loadGeneration += 1
        let generation = loadGeneration
        source.load(albumID: albumID) { [weak self] available, snapshot in
            guard let self, self.loadGeneration == generation, self.hasAccess() else { return }
            if let id = self.albumID, !available.contains(where: { $0.id == id }) {
                self.albumID = nil
                self.populateMenu(available)
                self.clearSnapshot(rememberSelection: true)
                self.show(.loading)
                self.reload()
                return
            }
            if let draft = self.editor {
                let current = snapshot.index(of: draft.item.id).map { snapshot.item(at: $0) }
                if !draft.canContinue(with: current) { self.dismissEdit() }
            }
            let id = self.selected?.id ?? self.restoreSelection?.id
            let previousIndex = self.restoreSelection?.index ?? self.index
            let next = id.flatMap { snapshot.index(of: $0) } ?? min(previousIndex, snapshot.count - 1)
            self.populateMenu(available)
            if snapshot.count == 0 {
                self.clearSnapshot()
                self.show(.empty)
            } else {
                self.assets = snapshot
                self.thumbnails.replace(with: snapshot)
                self.select(next, refresh: true)
            }
        }
    }

    private func select(_ next: Int, refresh: Bool = false) {
        guard refresh || editor == nil else { return }
        guard let assets, (0..<assets.count).contains(next), refresh || selected == nil || next != index else { return }
        let item = assets.item(at: next)
        let same = selected?.id == item.id
        let sameVersion = selected == item
        let restoredPause = restoreSelection?.id == item.id ? restoreSelection?.paused : nil
        let paused = same ? status.awaitingAction : restoredPause
        restoreSelection = nil
        selected = item
        editButton.isEnabled = true
        index = next
        if !sameVersion { canvas.set(image: nil, resetToFit: true, isNew: false) }
        position.stringValue = L10n.f("photoLibrary.position", "%d / %d", next + 1, assets.count)
        let collection = strip.collectionView
        collection.selectionIndexPaths = [IndexPath(item: next, section: 0)]
        strip.scrollTo(index: next)
        // Reordering the same version must preserve its request and any pending user action.
        guard editor == nil, !sameVersion else { return }
        requestImage(network: false, restoring: paused)
    }

    private func navigate(_ delta: Int, bounce: Bool) {
        guard editor == nil, let count = assets?.count, count > 0 else { return }
        let next = index + delta
        if (0..<count).contains(next) { select(next) }
        else if ViewerViewController.wrapAround { select(delta < 0 ? count - 1 : 0) }
        else if bounce { canvas.bounce(direction: delta) }
    }

    @objc func navigateBackward(_ sender: Any?) { navigate(-1, bounce: true) }
    @objc func navigateForward(_ sender: Any?) { navigate(1, bounce: true) }
    @objc func goFirst(_ sender: Any?) { select(0) }
    @objc func goLast(_ sender: Any?) { select((assets?.count ?? 0) - 1) }
    @objc func zoomIn(_ sender: Any?) { canvas.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { canvas.zoomOut() }
    @objc func zoomFit(_ sender: Any?) { canvas.fit(animate: true) }
    @objc func zoomActual(_ sender: Any?) { canvas.actualSize() }
    @objc func toggleFilmstrip(_ sender: Any?) {
        guard editor == nil else { return }
        strip.isHidden.toggle()
        stripHeight.constant = strip.isHidden ? 0 : FilmstripView.stripHeight
        if !strip.isHidden { strip.scrollTo(index: index) }
    }

    private func cancelImage() {
        imageGeneration += 1
        if let request { source.cancel(request) }
        request = nil
    }

    private func requestImage(network: Bool, restoring paused: Status? = nil) {
        guard let item = selected, hasAccess() else { return }
        cancelImage()
        let generation = imageGeneration
        show(paused ?? (network ? .downloading(0) : .loading))
        request = source.request(id: item.id, size: PHImageManagerMaximumSize, network: network, progress: { [weak self] value in
            guard let self, self.imageGeneration == generation, self.request != nil, network, value.isFinite, self.hasAccess() else { return }
            self.show(.downloading(Int((min(1, max(0, value)) * 100).rounded())))
        }) { [weak self] result in
            guard let self, self.imageGeneration == generation, self.request != nil, self.hasAccess() else { return }
            switch result {
            case let .image(image, final):
                if final {
                    self.request = nil
                    self.show(.ready)
                }
                let first = self.canvas.pixelSize == .zero
                self.canvas.set(image: image, logicalSize: item.pixelSize, resetToFit: first, isNew: first, draft: !final)
            case .cloud:
                self.request = nil
                if let paused {
                    self.show(paused)
                } else if network {
                    self.show(.failure(network: true))
                } else {
                    self.requestImage(network: true)
                }
            case .failure:
                self.request = nil
                self.show(paused ?? .failure(network: network))
            }
        }
    }

    @objc private func statusAction(_ sender: Any?) {
        guard editor == nil else { return }
        switch status {
        case .cloud: requestImage(network: true)
        case .failure(let network): requestImage(network: network)
        case .downloading:
            cancelImage()
            show(.cloud)
        default: return
        }
        focusCanvas()
    }

    private func show(_ next: Status) {
        status = next
        let text: String
        var action: String?
        switch next {
        case .ready: text = ""
        case .loading: text = L10n.t("photoLibrary.loading", "正在载入…")
        case .empty: text = L10n.t("photoLibrary.empty", "没有照片")
        case .cloud:
            text = L10n.t("photoLibrary.cloud", "此照片储存在 iCloud 中。")
            action = L10n.t("photoLibrary.download", "下载以查看")
        case let .downloading(percent):
            text = L10n.f("photoLibrary.downloading", "正在下载… %d%%", percent)
            action = L10n.t("alert.cancel", "取消")
        case .failure:
            text = L10n.t("photoLibrary.failure", "无法载入此照片。")
            action = L10n.t("photoLibrary.retry", "重试")
        }
        message.stringValue = text
        button.title = action ?? ""
        button.isHidden = action == nil
        notice.isHidden = text.isEmpty
    }
}
