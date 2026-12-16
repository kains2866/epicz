import AppKit
import CleanupCore

private final class CleanupBackground: NSView, NSMenuItemValidation {
    // NSWindow handles undo: before the window controller. Route through the
    // content view so a field editor can still handle its own undo first.
    private var review: CleanupWindowController? { window?.windowController as? CleanupWindowController }
    @objc func undo(_ sender: Any?) { review?.undo() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action != #selector(undo(_:)) || review?.canUndo == true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

private final class CleanupPanel: NSWindow {
    var handleKey: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor final class CleanupWindowController: NSWindowController, NSWindowDelegate {
    private weak var parent: NSWindow?
    private let initial: CleanupSource
    private var libraryReview: CleanupLibraryReview?
    private var onClose: ((Bool) -> Void)?
    private var loader: SystemLibraryProviding?
    var librarySort = LibrarySortOrder()
    var filterLibrary: ((LibraryAssets) -> LibraryAssets)?
    private var generation = UUID()
    private var resumedPhotos = 0
    private var refreshQueued = false
    private let scope = NSPopUpButton()
    private let sectionButton = NSPopUpButton()
    private let sidebar = NSStackView()
    private let status = NSTextField(labelWithString: "")
    let notice = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let pause = NSButton()
    private let actions = NSPopUpButton(frame: .zero, pullsDown: true)
    private let primary = NSButton()
    private let back = NSButton()
    private let previous = NSButton()
    private let next = NSButton()
    private let gallery = CleanupGridGroup.CleanupGridView(frame: .zero)
    private let comparison = CleanupComparisonView(frame: .zero)
    private let empty = NSTextField(labelWithString: "")
    private(set) var decisions: CleanupDecisions?
    private var decisionNamespace: String?
    private(set) var run: CleanupRun?
    let mutation = CleanupMutation()
    var changed = false
    var checking = false
    var stale = false
    var full = false
    var section = CleanupSection.duplicate
    var rows = [CleanupRow]()
    var focused: CleanupRow?
    var current: String?
    var selected = Set<String>()
    var grid: NSCollectionView { gallery.grid }
    var row: CleanupRow? { focused ?? rows.first { $0.id == current } }
    var isScanFinished: Bool { run?.finished == true || run?.stopped == true }
    var debugSummary: String { "\(debugScopeText) \(debugProgressText) \(rows.count)" }
    var debugScopeText: String { scope.title }
    var debugProgressText: String { status.stringValue }

    convenience init(parent: NSWindow, library: CleanupLibraryReview, onClose: @escaping (Bool) -> Void) {
        self.init(parent: parent, source: library.source, onClose: onClose)
        libraryReview = library
    }

    init(parent: NSWindow, source: CleanupSource, onClose: @escaping (Bool) -> Void) {
        self.parent = parent
        self.initial = source
        self.onClose = onClose
        let window = CleanupPanel(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 720),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.title = L10n.t("cleanup.title", "清理模式")
        window.contentMinSize = NSSize(width: 640, height: 420)
        window.delegate = self
        window.center()
        window.contentView = CleanupBackground(frame: window.contentLayoutRect)
        build(window.contentView!)
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(parentClosed), name: NSWindow.willCloseNotification, object: parent)
        notifications.addObserver(self, selector: #selector(decisionsChanged), name: CleanupDecisions.didChange, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build(_ root: NSView) {
        func configure(_ button: NSButton, _ label: String, _ action: Selector, symbol: String? = nil) {
            button.bezelStyle = .rounded
            button.title = label
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
            button.toolTip = label
            if let symbol {
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
                button.imagePosition = .imageOnly
            }
        }
        configure(back, cleanupText("back"), #selector(leave), symbol: "square.grid.2x2")
        configure(previous, cleanupText("previous"), #selector(moveGroup(_:)), symbol: "chevron.left")
        configure(next, cleanupText("next"), #selector(moveGroup(_:)), symbol: "chevron.right")
        configure(pause, cleanupText("pause"), #selector(togglePause))
        configure(primary, cleanupText("review"), #selector(primaryAction))
        scope.addItem(withTitle: "\(initial.title) (\(initial.count))")
        if initial.canExpand { scope.addItem(withTitle: cleanupText("library")) }
        scope.target = self
        scope.action = #selector(restart)
        scope.isEnabled = initial.canExpand
        scope.setAccessibilityLabel(cleanupText("scope"))
        scope.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scope.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        sectionButton.addItems(withTitles: CleanupSection.allCases.map(\.title))
        sectionButton.target = self
        sectionButton.action = #selector(changeSection)
        actions.addItem(withTitle: cleanupText("actions"))
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.controlSize = .small
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        status.textColor = .secondaryLabelColor
        notice.textColor = .secondaryLabelColor
        for label in [status, notice] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let top = NSStackView(views: [scope, NSView(), pause, actions])
        let tools = NSStackView(views: [sectionButton, back, previous, next, notice, NSView(), primary])
        let body = NSView()
        for content in [gallery, comparison] as [NSView] {
            content.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(content)
            NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: body.trailingAnchor), content.topAnchor.constraint(equalTo: body.topAnchor),
                content.bottomAnchor.constraint(equalTo: body.bottomAnchor)])
        }
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = .secondaryLabelColor
        body.addSubview(empty)
        empty.centerXAnchor.constraint(equalTo: body.centerXAnchor).isActive = true
        empty.centerYAnchor.constraint(equalTo: body.centerYAnchor).isActive = true
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 6
        let symbols = ["square.on.square", "photo.on.rectangle", "square.stack.3d.up", "eye", "clock", "heart", "eye.slash", "checkmark.circle", "lock", "trash"]
        for (index, category) in CleanupSection.allCases.enumerated() {
            let button = NSButton(title: category.title, target: self, action: #selector(chooseSection(_:)))
            button.tag = index
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .inline
            button.image = NSImage(systemSymbolName: symbols[index], accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.alignment = .natural
            button.toolTip = category.title
            button.widthAnchor.constraint(equalToConstant: 196).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
            sidebar.addArrangedSubview(button)
        }
        let main = NSStackView(views: [sidebar, body])
        main.alignment = .top
        main.spacing = 16
        body.heightAnchor.constraint(equalTo: main.heightAnchor).isActive = true
        let stack = NSStackView(views: [top, status, progress, tools, main])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)])
        gallery.onOpen = { [weak self] id in self?.open(id) }
        gallery.onSelection = { [weak self] group, ids in
            guard let self else { return }
            self.current = group; self.selected = ids; self.controls()
        }
        comparison.onSelection = { [weak self] ids in self?.selected = ids; self?.controls() }
        controls()
    }

    func windowDidResize(_ notification: Notification) { layoutNavigation() }
    private func layoutNavigation() {
        let size = window?.contentView?.bounds.size ?? .zero
        sidebar.isHidden = focused != nil || size.width < 920 || size.height < 500
        sectionButton.isHidden = !sidebar.isHidden
    }
    @objc private func chooseSection(_ sender: NSButton) {
        sectionButton.selectItem(at: sender.tag)
        changeSection()
    }

    private(set) var minimizedAt: TimeInterval = 0
    func windowDidMiniaturize(_ notification: Notification) { minimizedAt = ProcessInfo.processInfo.systemUptime }

    func present() {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        guard let panel = window as? CleanupPanel, panel.handleKey == nil else { return }
        panel.handleKey = { [weak self] event in
            guard let self else { return false }
            if Shortcuts.action(for: event) == .cleanup { return true }
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
            if event.keyCode != 53, let first = self.window?.firstResponder,
               first is NSControl || first is NSText { return false }
            guard !self.checking, !self.mutation.isBusy else { return false }
            switch event.keyCode {
            case 36, 76: if self.focused == nil { self.open(self.current) } else { self.moveGroup(self.next) }
            case 49: self.debugTogglePreview()
            case 53: if self.focused == nil { self.finish(nil) } else { self.leave() }
            case 123 where self.focused != nil: self.moveGroup(self.previous)
            case 124 where self.focused != nil: self.moveGroup(self.next)
            default: return false
            }
            return true
        }
        begin(initial)
        window?.makeFirstResponder(grid)
    }

    private func stopLoader() {
        loader?.stop()
        loader = nil
    }

    private func loadFailed(_ message: String) {
        stale = true
        status.stringValue = message
        controls()
    }

    @objc func restart() {
        guard !mutation.isBusy, !checking else { return }
        libraryReview = nil
        generation = UUID()
        let token = generation
        run?.cancel(); run = nil
        stopLoader()
        stale = false
        focused = nil; current = nil; selected.removeAll(); rows = []
        comparison.clear(); gallery.clear()
        notice.stringValue = ""
        status.stringValue = L10n.t("cleanup.waiting", "正在检查…")
        controls()
        switch initial {
        case .folder(let folder):
            let read = folder.cleanupSnapshot()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let fresh = read()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token else { return }
                    guard let fresh else { self.loadFailed(CocoaError(.fileReadUnknown).localizedDescription); return }
                    self.begin(.folder(fresh))
                }
            }
        case let .photos(provider, previous, title, album, search):
            let entire = scope.indexOfSelectedItem == 1
            let albumID = entire ? nil : album?.id
            // Only the private reader belongs to this panel. Never stop the viewer's provider.
            loader = (provider as? SystemPhotoLibrarySource)?.cleanupLoader()
            let reader = loader ?? provider
            reader.load(albumID: albumID, sort: librarySort) { [weak self] albums, assets in
                guard let self, self.generation == token else { return }
                let currentAlbum = albums.first { $0.id == albumID }
                guard provider.permission == .allowed else { self.loadFailed(L10n.t("library.denied", "")); return }
                guard albumID == nil || currentAlbum != nil else { self.loadFailed(L10n.t("membership.unavailable", "")); return }
                if entire { self.begin(.photos(provider, assets, cleanupText("library"), nil, false)); return }
                var visible = self.filterLibrary?(assets) ?? assets
                if search {
                    let ids = (0..<previous.count).map { previous.item(at: $0).id }
                    let positions = visible.positions(of: ids)
                    let items = Dictionary(uniqueKeysWithValues: positions.map { ($0.value, visible.item(at: $0.key)) })
                    visible = LibrarySearchFilter(ids.compactMap { items[$0] })
                }
                self.begin(.photos(provider, visible, title, currentAlbum, search))
            }
        }
    }

    private func begin(_ source: CleanupSource) {
        let namespace = source.namespace
        do {
            if decisions == nil || decisionNamespace != namespace {
                decisions = try CleanupReviewState.store(persistent: namespace != nil)
                decisionNamespace = namespace
            }
        } catch { loadFailed(error.localizedDescription); return }
        if namespace == nil { notice.stringValue = cleanupText("readOnly") }
        let resumed = libraryReview?.take()
        let scan = resumed ?? CleanupRun(source, full: full, index: libraryReview?.index)
        resumedPhotos = resumed.map { $0.completed - $0.reused } ?? 0
        run = scan
        scan.update = { [weak self, weak scan] batch in
            guard let self, let scan, self.run === scan else { return }
            self.updateProgress(scan)
            if batch {
                if self.focused != nil { self.notice.stringValue = cleanupText("updates"); self.controls() }
                else { self.refresh() }
            }
        }
        if resumed != nil {
            scan.update?(true)
        } else {
            status.stringValue = L10n.t("cleanup.waiting", "正在检查…")
            refresh()
            scan.start()
        }
    }

    private func updateProgress(_ scan: CleanupRun) {
        let count = scan.completed
        progress.maxValue = Double(max(1, scan.total))
        progress.doubleValue = Double(count)
        if progress.isHidden != isScanFinished {
            progress.isHidden = isScanFinished
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        var parts = [String]()
        if scan.stopped || (scan.paused && !scan.finished) {
            parts.append(cleanupText(scan.stopped ? "stopped" : "paused") + " \(count) / \(scan.total)")
        } else if scan.finished {
            parts.append(L10n.f("cleanup.scanned", "已检查 %d 张，用时 %d 秒", count, scan.elapsedSeconds))
        } else {
            parts.append(L10n.f("cleanup.scanning", "正在检查 %d / %d", count, scan.total))
        }
        let reused = min(count, scan.reused + resumedPhotos)
        if reused > 0 { parts.append(L10n.f("cleanup.ui.reused", "已复用 %d 张", reused)) }
        parts.append(L10n.f("cleanup.ui.progress", "已核对原件 %d · 跳过视频 %d · 不可用 %d", scan.verified, scan.session.skippedVideos, scan.unavailable))
        status.stringValue = parts.joined(separator: " · ")
        status.toolTip = status.stringValue + "\n" + cleanupText("unverified") + " \(count - scan.verified)"
        if scan.indexFailed { notice.stringValue = L10n.t("set.cleanupIndex.failed", "") }
        scope.selectedItem?.title = "\(scan.source.title) (\(scan.total))"
    }

    @objc private func decisionsChanged(_ notification: Notification) {
        guard notification.object as? CleanupDecisions === decisions, !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in self?.refreshQueued = false; self?.refresh() }
    }

    @objc private func togglePause() {
        guard let run, !isScanFinished else { restart(); return }
        run.paused.toggle()
        updateProgress(run)
        controls()
    }
    @objc private func changeSection() {
        section = CleanupSection.allCases[sectionButton.indexOfSelectedItem]
        current = nil; selected = []; focused = nil; comparison.clear()
        refresh()
    }
    func refresh() {
        guard let run, let decisions else { return }
        if focused == nil {
            rows = CleanupReviewState.rows(section, run: run, decisions: decisions)
            if !rows.contains(where: { $0.id == current }) { current = rows.first?.id }
            selected.formIntersection(rows.flatMap(\.ids))
            gallery.show(rows.map { row in
                CleanupGridGroup(id: row.id, title: row.title, items: row.ids.compactMap { id in
                    guard let photo = run.photos[id] else { return nil }
                    return CleanupGridItem(id: id, title: photo.name, detail: photo.detail, locked: decisions.isLocked(photo.key),
                                           staged: decisions.isStaged(photo.key), suggested: row.keeper == id)
                })
            }, selected: selected, image: reader(run))
        }
        controls()
    }

    private func reader(_ run: CleanupRun) -> @MainActor (String, Int) async -> CGImage? {
        { [weak run] id, size in
            guard let run, run.source.provider?.permission != .denied else { return nil }
            return await run.photos[id]?.image(size, provider: run.source.provider)
        }
    }

    private func open(_ id: String?) {
        guard let run, let row = rows.first(where: { $0.id == id }) else { return }
        focused = row; current = id; selected.formIntersection(row.ids)
        comparison.show(row.ids.compactMap { id in
            guard let photo = run.photos[id] else { return nil }
            let badges = [decisions?.isLocked(photo.key) == true ? cleanupText("locked") : "",
                          row.keeper == id ? cleanupText("suggested") : ""].filter { !$0.isEmpty }
            return CleanupComparisonItem(id: id, title: photo.name, detail: ([row.title, photo.detail] + badges).joined(separator: " · "),
                                         crop: id == row.ids.first ? nil : row.crop)
        }, selected: selected, image: reader(run))
        controls()
    }
    @objc func leave() {
        comparison.clear(); focused = nil
        if !stale { notice.stringValue = "" }
        refresh()
        if let current { gallery.focus(group: current) }
        window?.makeFirstResponder(grid)
    }
    @objc private func moveGroup(_ sender: NSButton) {
        guard let index = rows.firstIndex(where: { $0.id == current }) else { return }
        let target = index + (sender === previous ? -1 : 1)
        if rows.indices.contains(target) { open(rows[target].id) } else { leave() }
    }
    @objc private func primaryAction() {
        if section == .pending { applyDeletion(albumOnly: false) }
        else if focused == nil { open(current) }
        else { moveGroup(next) }
    }
    func controls() {
        layoutNavigation()
        for case let button as NSButton in sidebar.arrangedSubviews {
            button.state = button.tag == sectionButton.indexOfSelectedItem ? .on : .off
            button.isEnabled = !checking && !mutation.isBusy
            if CleanupSection.allCases[button.tag] == .pending, let decisions, let run {
                let count = decisions.staged.lazy.filter { run.photos[$0.id]?.key == $0 }.count
                button.title = count > 0 ? L10n.f("cleanup.ui.pendingCount", "%d 张待删除", count) : cleanupText("pending")
            }
        }
        let inGroup = focused != nil
        gallery.isHidden = inGroup
        comparison.isHidden = !inGroup
        for button in [back, previous, next] { button.isHidden = !inGroup }
        empty.isHidden = !rows.isEmpty || inGroup
        empty.stringValue = isScanFinished ? cleanupText("empty") : L10n.t("cleanup.waiting", "正在检查…")
        pause.title = cleanupText(isScanFinished || stale ? "retry" : run?.paused == true ? "resume" : "pause")
        pause.setAccessibilityLabel(pause.title)
        let idle = !checking && !mutation.isBusy
        pause.isEnabled = idle && (run != nil || stale)
        scope.isEnabled = idle && initial.canExpand
        sectionButton.isEnabled = idle
        primary.title = section == .pending ? (initial.provider == nil ? L10n.t("cleanup.trash", "移到废纸篓") : cleanupText("delete"))
            : cleanupText(inGroup ? "next" : "review")
        primary.setAccessibilityLabel(primary.title)
        primary.isEnabled = idle && !rows.isEmpty && (section != .pending || canDelete)
        actions.isEnabled = idle
        actions.menu?.removeAllItems()
        actions.addItem(withTitle: cleanupText("actions"))
        for key in actionKeys {
            let item = NSMenuItem(title: cleanupText(key), action: #selector(performAction(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = key
            actions.menu?.addItem(item)
        }
    }
    func invalidate() {
        generation = UUID()
        stopLoader()
        run?.cancel(); stale = true; notice.stringValue = cleanupText("changed"); controls()
    }
    private var detached = false
    @objc func parentClosed() {
        detached = true
        generation = UUID()
        parent = nil
        invalidate()
        window?.orderOut(nil)
        closeIfDetached()
    }
    func closeIfDetached() {
        if detached && !checking && !mutation.isBusy { window?.close() }
    }
    func finish(_ sender: Any?) { window?.performClose(sender) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !checking && !mutation.isBusy }
    func windowWillClose(_ notification: Notification) {
        generation = UUID()
        if let libraryReview, let run, !stale, !detached, !changed { libraryReview.suspend(run) }
        else { run?.cancel() }
        stopLoader()
        NotificationCenter.default.removeObserver(self)
        (window as? CleanupPanel)?.handleKey = nil
        comparison.clear(); gallery.clear()
        parent?.makeKeyAndOrderFront(nil)
        let callback = onClose; onClose = nil; callback?(changed)
    }
    func debugSelect(_ category: CleanupCategory) {
        let value: CleanupSection = category == .similar ? .similar : category == .duplicate ? .duplicate : .quality
        sectionButton.selectItem(at: CleanupSection.allCases.firstIndex(of: value)!)
        changeSection()
    }
    func debugFocusFirst() { if let id = rows.first?.id { current = id; gallery.focus(group: id) } }
    func debugTogglePreview() { if focused == nil { open(current) }; comparison.togglePreview() }
    func debugTrash() { if section == .pending { applyDeletion(albumOnly: false) } }
}
