import AppKit

/// 废纸篓里的照片。
///
/// 扫描本机废纸篓 `~/.Trash` 和各外置盘废纸篓 `<盘>/.Trashes/<uid>`，把最近删掉的图片列出来，
/// 选中就能放回。**不依赖任何删除记录**——所以用老版本删掉的照片也能在这里看见、捞回来。
final class TrashBrowserWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = TrashBrowserWindowController()

    // One read per ledger entry, including hidden companions and rows outside the display limit.
    final class Scan {
        let groups: [URL: [URL]]
        let snapshots: [URL: RawFileSafety.FileIdentity]
        private var unrecorded: [URL: [URL: [URL]]] = [:]

        init(originals: [URL: URL]) {
            groups = RawFileSafety.groupMembers(in: Array(originals.values))
            var identities: [URL: RawFileSafety.FileIdentity] = [:]
            for (source, original) in originals { identities[original] = RawFileSafety.FileIdentity(at: source) }
            snapshots = identities
        }

        // Trash names alone cannot establish original ownership. Only allow unrecorded
        // peers that the user explicitly selects together, in the same directory.
        func peers(of url: URL) -> Set<URL> {
            let parent = url.deletingLastPathComponent()
            if unrecorded[parent] == nil {
                let files = RawFileSafety.Directory(at: parent)?.files.map {
                    parent.appendingPathComponent($0.lastPathComponent, isDirectory: false)
                } ?? []
                unrecorded[parent] = RawFileSafety.groupMembers(in: files)
            }
            return Set(unrecorded[parent]?[url] ?? [])
        }
    }

    struct Found {
        let url: URL
        let date: Date
        /// 位置说明：本机废纸篓 / 某块盘的名字
        let place: String
        /// 记录里能查到的原位置（自己删的、还没重启过）
        let original: URL?
        let identity: RawFileSafety.FileIdentity?
        let reviewed: [URL: RawFileSafety.FileIdentity]
        let peers: Set<URL>

        @MainActor init(url: URL, date: Date, place: String, original: URL?) {
            self.init(url: url, date: date, place: place, original: original,
                      scan: Scan(originals: TrashBrowserWindowController.originalMap()))
        }

        init(url: URL, date: Date, place: String, original: URL?, scan: Scan) {
            self.url = url
            self.date = date
            self.place = place
            self.original = original
            identity = RawFileSafety.FileIdentity(at: url)
            peers = original == nil ? scan.peers(of: url) : []
            var members: [URL: RawFileSafety.FileIdentity] = [:]
            if let original, let group = scan.groups[original] {
                for member in group { members[member] = scan.snapshots[member] }
                if members.count != group.count { members.removeAll() }
            }
            reviewed = members
        }
    }

    /// 只看最近这么多天删掉的
    static let scanDays = 90
    /// 最多列这么多张，免得废纸篓里几万个文件时卡住
    static let scanLimit = 400

    private let table = NSTableView()
    enum State { case scanning, empty, failed, ready }
    private(set) var state = State.empty
    let status = NSTextField(wrappingLabelWithString: "")
    let detailsButton = NSButton()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let emptyStack = NSStackView()
    private let retry = NSButton()
    private let rescan = NSButton()
    private let restoreToButton = NSButton()
    private let restoreOriginalButton = NSButton()
    private let revealButton = NSButton()
    private(set) var items: [Found] = []
    /// 放回以后要显示的提示：重扫完再显示，免得被「正在找…」盖掉
    private var pendingMessage: (text: String, hasDetails: Bool)?
    private var restoring = false
    private var scanGeneration: UInt64 = 0
    private(set) var thumbs: [URL: NSImage] = [:]
    private static let thumbQueue = DispatchQueue(label: "flipic.trashbrowser.thumbs", qos: .userInitiated)
    typealias ScanCompletion = @MainActor ([Found]) -> Void
    typealias DetailedCompletion = @MainActor ([Found], String?) -> Void
    typealias ThumbnailCompletion = @MainActor (NSImage) -> Void
    private let requestScan: (@escaping DetailedCompletion) -> Void
    private let requestThumbnail: (URL, @escaping ThumbnailCompletion) -> Void

    convenience init(scan: @escaping (@escaping ScanCompletion) -> Void,
                     thumbnail: @escaping (URL, @escaping ThumbnailCompletion) -> Void = TrashBrowserWindowController.thumbnailAsync) {
        self.init(detailedScan: { done in scan { done($0, nil) } }, thumbnail: thumbnail)
    }

    init(detailedScan: @escaping (@escaping DetailedCompletion) -> Void = TrashBrowserWindowController.scanAsync,
         thumbnail: @escaping (URL, @escaping ThumbnailCompletion) -> Void = TrashBrowserWindowController.thumbnailAsync) {
        requestScan = detailedScan
        requestThumbnail = thumbnail
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = L10n.t("trashbrowse.title", "废纸篓里的照片")
        Theme.styleWindow(w)
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 布局

    private func build() {
        guard let content = window?.contentView else { return }

        for (id, title, width) in [
            ("name", L10n.t("trashbrowse.colName", "照片"), CGFloat(420)),
            ("date", L10n.t("trashbrowse.colDate", "删除时间"), CGFloat(160)),
            ("where", L10n.t("trashbrowse.colWhere", "位置"), CGFloat(160)),
        ] {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            table.addTableColumn(col)
        }
        table.rowHeight = 50
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.allowsMultipleSelection = true
        // 代码里建的表格默认没有表头视图，不给的话第一行会被表头压住
        table.headerView = NSTableHeaderView()
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(restoreTo(_:))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let headerBar = NSView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithString: window?.title ?? L10n.t("trashbrowse.title", "废纸篓里的照片"))
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .labelColor
        heading.translatesAutoresizingMaskIntoConstraints = false
        let headerLine = ThemeHairline()

        status.font = .systemFont(ofSize: 12)
        status.isSelectable = true
        status.maximumNumberOfLines = 2
        status.lineBreakMode = .byWordWrapping
        status.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.textColor = .secondaryLabelColor
        status.translatesAutoresizingMaskIntoConstraints = false

        restoreToButton.title = L10n.t("trashbrowse.restoreTo", "放回到…")
        restoreToButton.bezelStyle = .rounded
        restoreToButton.target = self
        restoreToButton.action = #selector(restoreTo(_:))

        restoreOriginalButton.title = L10n.t("trashbrowse.restoreOriginal", "放回原处")
        restoreOriginalButton.bezelStyle = .rounded
        restoreOriginalButton.keyEquivalent = "\r"
        restoreOriginalButton.target = self
        restoreOriginalButton.action = #selector(restoreOriginal(_:))

        revealButton.title = L10n.t("trashbrowse.reveal", "在 Finder 中显示")
        revealButton.bezelStyle = .rounded
        revealButton.target = self
        revealButton.action = #selector(revealInFinder(_:))

        rescan.title = L10n.t("trashbrowse.rescan", "重新扫描")
        rescan.target = self
        rescan.action = #selector(rescan(_:))
        rescan.bezelStyle = .rounded
        rescan.translatesAutoresizingMaskIntoConstraints = false
        detailsButton.title = L10n.t("trashbrowse.details", "查看详情…")
        detailsButton.bezelStyle = .rounded
        detailsButton.controlSize = .small
        detailsButton.target = self
        detailsButton.action = #selector(showDetails)
        detailsButton.translatesAutoresizingMaskIntoConstraints = false
        detailsButton.isHidden = true

        emptyLabel.alignment = .center
        emptyLabel.isSelectable = true
        emptyLabel.textColor = .secondaryLabelColor
        emptyStack.orientation = .vertical
        emptyStack.spacing = 12
        emptyStack.addArrangedSubview(emptyLabel)
        retry.title = rescan.title
        retry.target = self
        retry.action = #selector(rescan(_:))
        retry.bezelStyle = .rounded
        emptyStack.addArrangedSubview(retry)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.isHidden = true

        headerBar.addSubview(heading)
        headerBar.addSubview(rescan)
        headerBar.addSubview(headerLine)

        let footerBar = ThemeCardView(background: Theme.cardSurface, border: nil, cornerRadius: 0)
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        let footerLine = ThemeHairline()
        let buttons = NSStackView(views: [revealButton, restoreToButton, restoreOriginalButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        footerBar.addSubview(footerLine)
        footerBar.addSubview(status)
        footerBar.addSubview(detailsButton)
        footerBar.addSubview(buttons)

        content.addSubview(headerBar)
        content.addSubview(scroll)
        content.addSubview(emptyStack)
        content.addSubview(footerBar)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: content.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 40),
            heading.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 78),
            heading.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            rescan.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -16),
            rescan.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerLine.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            headerLine.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),

            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor),
            emptyStack.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyStack.widthAnchor.constraint(equalToConstant: 400),
            emptyLabel.widthAnchor.constraint(equalTo: emptyStack.widthAnchor),

            footerBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footerLine.topAnchor.constraint(equalTo: footerBar.topAnchor),
            footerLine.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor),
            footerLine.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor),
            status.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 16),
            status.topAnchor.constraint(equalTo: footerBar.topAnchor, constant: 10),
            status.trailingAnchor.constraint(lessThanOrEqualTo: detailsButton.leadingAnchor, constant: -10),
            detailsButton.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -16),
            detailsButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -16),
            buttons.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 10),
            buttons.bottomAnchor.constraint(equalTo: footerBar.bottomAnchor, constant: -12),
        ])
        window?.contentMinSize = NSSize(width: max(540, buttons.fittingSize.width + 64), height: 340)
    }

    @objc private func showDetails() {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = window.title
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.contentView.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]
        text.string = status.stringValue
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: L10n.t("trashhelp.ok", "好"))
        alert.beginSheetModal(for: window)
    }

    private func display(_ next: State, message: String, details: Bool = false) {
        state = next
        emptyStack.isHidden = next == .ready
        switch next {
        case .failed: emptyLabel.stringValue = L10n.t("trashbrowse.scanFailed", "部分位置无法读取，请检查访问权限后重新扫描。")
        case .empty: emptyLabel.stringValue = L10n.t("trashbrowse.noRecent", "最近 90 天内没有可列出的照片。可在访达中查看废纸篓。")
        case .scanning: emptyLabel.stringValue = message
        case .ready: emptyLabel.stringValue = ""
        }
        rescan.isEnabled = next != .scanning
        rescan.isHidden = next == .empty || next == .failed
        retry.isHidden = next == .scanning
        detailsButton.isHidden = !details
        status.stringValue = message
        status.toolTip = message
        status.setAccessibilityValue(message)
        if window?.isVisible == true {
            NSAccessibility.post(element: status, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    // MARK: - 打开与扫描

    func show() {
        UtilityWindowFrame.trash.restore(window)
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        startScan()
    }

    @objc private func rescan(_ sender: Any?) { startScan() }

    func windowWillClose(_ notification: Notification) {
        scanGeneration += 1
        pendingMessage = nil
    }

    func startScan() {
        guard !restoring else { return }
        scanGeneration += 1
        let generation = scanGeneration
        display(.scanning, message: L10n.t("trashbrowse.scanning", "正在找废纸篓里的照片…"))
        items = []
        thumbs = [:]
        table.reloadData()
        updateButtons()
        requestScan { [weak self] found, error in
            guard let self, generation == self.scanGeneration else { return }
            self.items = found
            self.table.reloadData()
            let summary = self.pendingMessage?.text ?? L10n.f("trashbrowse.found", "找到 %d 张", found.count)
            let message = [summary, error].compactMap { $0 }.joined(separator: "\n")
            self.display(found.isEmpty ? (error == nil ? .empty : .failed) : .ready,
                         message: message, details: error != nil || self.pendingMessage?.hasDetails == true)
            self.pendingMessage = nil
            self.updateButtons()
        }
    }

    private static func scanAsync(_ completion: @escaping DetailedCompletion) {
        let originals = originalMap()
        DispatchQueue.global(qos: .userInitiated).async {
            var problems: [String] = []
            let found = Self.scan(days: Self.scanDays, limit: Self.scanLimit, originals: originals) { reason in
                if !problems.contains(reason) { problems.append(reason) }
            }
            let error = problems.isEmpty ? nil : problems.joined(separator: "\n")
            DispatchQueue.main.async { completion(found, error) }
        }
    }

    /// 扫描废纸篓里的图片，按删除时间从新到旧。
    ///
    /// 本机废纸篓 `~/.Trash` 系统不让 App 列目录（TCC 限制，只有访达能列），
    /// 所以本机的照片靠「最近一次删除」的记录找回：具体文件能查、能取回，只是没法扫全。
    /// 外置盘的 `.Trashes/501` 没有这个限制，能直接列出来。
    static func scan(days: Int, limit: Int, originals: [URL: URL] = originalMap(), includeSystemTrash: Bool = true,
                     report: ((String) -> Void)? = nil) -> [Found] {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let snapshot = Scan(originals: originals)
        var out: [Found] = []
        var seen = Set<URL>()

        func consider(_ url: URL, place: String, original: URL?) {
            guard seen.insert(url.standardizedFileURL).inserted else { return }
            guard ImageLoader.isSupportedExtension(url.lastPathComponent) || Video.isVideo(url) else { return }
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  v.isRegularFile == true, let date = v.contentModificationDate, date > cutoff else { return }
            out.append(Found(url: url, date: date, place: place, original: original, scan: snapshot))
        }

        // 1. 自己删的：记录里有原位置，能直接「放回原处」
        for (trashed, original) in originals {
            consider(trashed, place: placeName(for: trashed), original: original)
        }
        if !includeSystemTrash { return Array(out.sorted { $0.date > $1.date }.prefix(limit)) }

        // 2. 能列目录的地方：本机废纸篓（有完全磁盘访问权限才行）+ 各外置盘废纸篓
        var roots: [(URL, String)] = [(Trash.localTrashFolder, L10n.t("trashbrowse.whereLocal", "本机废纸篓"))]
        for vol in Trash.mountedExternalVolumes {
            let name = vol.lastPathComponent
            let own = Trash.volumeTrashFolder(of: vol)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: own.path, isDirectory: &isDir), isDir.boolValue {
                roots.append((own, name))
            }
            let all = vol.appendingPathComponent(".Trashes")
            if let subs = try? fm.contentsOfDirectory(at: all, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsHiddenFiles]) {
                for sub in subs where (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    if sub.standardizedFileURL.path == own.standardizedFileURL.path { continue }
                    roots.append((sub, name))
                }
            }
        }
        for (root, place) in roots {
            guard let en = fm.enumerator(at: root,
                                         includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                                             report?(url.path + "\n" + error.localizedDescription)
                                             return true
                                         }) else {
                report?(place + " · " + L10n.t("trashbrowse.scanFailed", "部分位置无法读取，请检查访问权限后重新扫描。"))
                continue
            }
            var scanned = 0
            for case let url as URL in en {
                scanned += 1
                if scanned > 5000 { break }
                consider(url, place: place, original: originals[url])
            }
        }

        out.sort { $0.date > $1.date }
        return Array(out.prefix(limit))
    }

    /// 位置说明：外置盘取卷名，本机取「本机废纸篓」
    private static func placeName(for url: URL) -> String {
        let comps = url.pathComponents
        if comps.count > 2, comps[1] == "Volumes" {
            return comps[2]
        }
        return L10n.t("trashbrowse.whereLocal", "本机废纸篓")
    }

    /// 废纸篓里 → 原位置，从「最近一次删除」的记录里取（没重启过才有）
    private static func originalMap() -> [URL: URL] {
        guard let rec = ViewerViewController.lastTrash else { return [:] }
        var map: [URL: URL] = [:]
        for (orig, trashed) in rec.moved { map[trashed] = orig }
        return map
    }

    #if DEBUG
    /// 截图自测：`--trashbrowseshot <png>`，开窗、扫完、把窗口本身画成 PNG 再退出
    func debugShot(to path: String) {
        show()
        // 先选中一行，让「放回」按钮变成可用，再等一帧重绘
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if !self.items.isEmpty {
                self.table.selectRowIndexes([0, min(1, self.items.count - 1)], byExtendingSelection: false)
                self.updateButtons()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            guard let w = self.window else { print("trashbrowseshot no-window"); exit(1) }
            // 让窗口服务器合成，背景、表头、按钮都是用户真正看到的样子
            let rect = CGRect(x: 0, y: 0, width: w.frame.width, height: w.frame.height)
            guard let img = CGWindowListCreateImage(.null, .optionIncludingWindow,
                                                   CGWindowID(w.windowNumber),
                                                   [.boundsIgnoreFraming, .bestResolution]) else {
                print("trashbrowseshot capture-failed")
                exit(1)
            }
            let rep = NSBitmapImageRep(cgImage: img)
            rep.size = NSSize(width: rect.width, height: rect.height)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                print("trashbrowseshot wrote \(path) rows=\(self.items.count)")
            }
            exit(0)
        }
    }
    #endif

    // MARK: - 表格

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ThemeNeutralRowView(horizontalInset: 10, cornerRadius: 8)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, items.indices.contains(row) else { return nil }
        let item = items[row]
        switch id.rawValue {
        case "name":
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? nameCell(id)
            cell.textField?.stringValue = item.url.lastPathComponent
            cell.imageView?.image = thumbs[item.url] ?? NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            loadThumb(item)
            return cell
        case "date":
            let cell = textCell(id)
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            cell.textField?.stringValue = f.string(from: item.date)
            return cell
        default:
            let cell = textCell(id)
            cell.textField?.stringValue = item.place
            return cell
        }
    }

    private func textCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        if let v = table.makeView(withIdentifier: id, owner: nil) as? NSTableCellView { return v }
        let cell = NSTableCellView()
        cell.identifier = id
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(tf)
        cell.textField = tf
        let trailingInset: CGFloat = id.rawValue == "where" ? -16 : -6
        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            tf.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: trailingInset),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func nameCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let iv = NSImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 5
        iv.layer?.masksToBounds = true
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(iv)
        cell.addSubview(tf)
        cell.imageView = iv
        cell.textField = tf
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 16),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 36),
            iv.heightAnchor.constraint(equalToConstant: 36),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
            tf.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// 缩略图在后台按需生成，只做已经滚到眼前的这些
    func loadThumb(_ item: Found) {
        let url = item.url
        guard thumbs[url] == nil, let identity = item.identity else { return }
        let generation = scanGeneration
        requestThumbnail(url) { [weak self] img in
            guard let self, generation == self.scanGeneration,
                  let row = self.items.firstIndex(where: { $0.url == url }),
                  identity.stillMatches(url) else { return }
            self.thumbs[url] = img
            self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
        }
    }

    private static func thumbnailAsync(_ url: URL, completion: @escaping ThumbnailCompletion) {
        thumbQueue.async {
            guard let cg = ImageLoader.renderThumbnail(url: url, maxPixel: 72, allowEmbedded: true) else { return }
            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            DispatchQueue.main.async { completion(img) }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    private func updateButtons() {
        let picked = restoring ? [] : selectedItems
        restoreToButton.isEnabled = !picked.isEmpty
        revealButton.isEnabled = !picked.isEmpty
        restoreOriginalButton.isEnabled = !picked.isEmpty && picked.allSatisfy { $0.original != nil }
    }

    private var selectedItems: [Found] {
        table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    // MARK: - 放回

    @objc private func restoreTo(_ sender: Any?) {
        let picked = selectedItems
        guard !restoring, !picked.isEmpty, let window, window.attachedSheet == nil else { return }
        let generation = scanGeneration
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("trashbrowse.restoreTo", "放回到…")
        panel.message = L10n.t("trashbrowse.choose", "放回到哪个文件夹")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let dir = panel.url, self.window?.isVisible == true,
                  self.scanGeneration == generation else { return }
            self.restore(picked, to: dir)
        }
    }

    @objc private func restoreOriginal(_ sender: Any?) {
        restore(selectedItems, to: nil)
    }

    private func restore(_ picked: [Found], to directory: URL?) {
        guard !restoring, !picked.isEmpty else { return }
        restoring = true
        updateButtons()
        display(.ready, message: L10n.t("trashbrowse.restoring", "正在放回文件…"))
        rescan.isEnabled = false
        let generation = scanGeneration
        Self.recover(picked, to: directory) { [weak self] result in
            guard let self else { return }
            self.restoring = false
            guard self.window?.isVisible == true else { return }
            guard self.scanGeneration == generation else { self.startScan(); return }
            self.finish(done: result.count, total: picked.count, blockedReason: result.outcome.blockedReason)
        }
    }

    @objc private func revealInFinder(_ sender: Any?) {
        let urls = selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    struct Result {
        var count = 0
        var outcome = Trash.RestoreOutcome()
    }

    // A nil selection is the explicit Undo Last Trash command. Only the main thread owns the ledger.
    static func recover(_ items: [Found]? = nil, to directory: URL? = nil, completion: @escaping (Result) -> Void) {
        do { try ViewerViewController.prepareTrashRestore() }
        catch { completion(Result(outcome: .init(blockedReason: error.localizedDescription))); return }
        let record = ViewerViewController.lastTrash
        Trash.writes.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = performRecovery(items, record: record, to: directory)
            DispatchQueue.main.async {
                let settled = settle(result, record: record)
                Trash.writes.leave()
                completion(settled)
            }
        }
    }

    private static func settle(_ result: Result, record: ViewerViewController.TrashRecord?) -> Result {
        var result = result
        if let record {
            do { try ViewerViewController.retainPendingTrash(record, after: result.outcome) }
            catch { result.outcome.blockedReason = [result.outcome.blockedReason, error.localizedDescription].compactMap { $0 }.joined(separator: "\n") }
        }
        result.outcome.recovery.publish()
        return result
    }

    #if DEBUG
    @discardableResult
    static func moveBack(_ items: [Found], to dir: URL?, report: ((String) -> Void)? = nil) -> Int {
        do { try ViewerViewController.prepareTrashRestore() }
        catch { report?(error.localizedDescription); return 0 }
        let record = ViewerViewController.lastTrash
        let result = settle(performRecovery(items, record: record, to: dir), record: record)
        if let message = result.outcome.blockedReason { report?(message) }
        return result.count
    }

    @discardableResult
    static func moveBackToOriginals(_ items: [Found], report: ((String) -> Void)? = nil) -> Int {
        moveBack(items, to: nil, report: report)
    }
    #endif

    private nonisolated static func performRecovery(_ selection: [Found]?, record: ViewerViewController.TrashRecord?, to directory: URL?) -> Result {
        guard let items = selection else {
            guard let record else { return Result() }
            let outcome = Trash.restore(record.moved, identities: record.trashedIdentities, originalVolumeUUIDs: record.originalVolumeUUIDs,
                                        rollbackIdentities: record.rollbackIdentities)
            return Result(count: outcome.restored.count, outcome: outcome)
        }
        var messages: [String] = []
        func report(_ reason: String) { if !messages.contains(reason) { messages.append(reason) } }
        var result = restoreItems(items, record: record, to: directory, report: report)
        if let directory {
            let recordedSources = Set(record?.moved.values.map { $0.standardizedFileURL } ?? [])
            let other = restoreUnrecorded(items, recordedSources: recordedSources, to: directory, report: report)
            result.count += other.restored.count
            result.outcome.recovery.destinations.merge(other.recovery.destinations) { _, new in new }
        } else if items.contains(where: { $0.original == nil }) {
            report(L10n.t("trashbrowse.originalMissing", "不知道这几张原来在哪，用「放回到…」挑个文件夹"))
        }
        result.outcome.blockedReason = messages.isEmpty ? nil : messages.joined(separator: "\n")
        return result
    }

    private nonisolated static func restoreUnrecorded(_ items: [Found], recordedSources: Set<URL>, to dir: URL,
                                                     report: (String) -> Void) -> Trash.RestoreOutcome {
        let current = Scan(originals: [:])
        var selected: [URL: RawFileSafety.FileIdentity] = [:]
        var required: [URL: Set<URL>] = [:]
        for item in items where item.original == nil && !recordedSources.contains(item.url.standardizedFileURL) {
            guard let identity = item.identity, item.peers.contains(item.url), item.peers == current.peers(of: item.url)
            else { report(RawFileSafety.unverifiedMessage); continue }
            selected[item.url] = identity
            required[item.url] = item.peers
        }
        var moved: [URL: URL] = [:]
        for (url, peers) in required {
            guard peers.allSatisfy({ selected[$0] != nil && required[$0] == peers })
            else { report(RawFileSafety.linkedMessage); continue }
            moved[url] = url
        }
        guard !moved.isEmpty else { return .init() }
        let result = Trash.restore(moved, identities: selected, to: dir)
        if let reason = result.blockedReason { report(reason) }
        return result
    }

    private nonisolated static func restoreItems(_ items: [Found], record: ViewerViewController.TrashRecord?,
                                                to directory: URL?, report: (String) -> Void) -> Result {
        let moved = record?.moved ?? [:]
        let groups = RawFileSafety.groupMembers(in: Array(moved.keys))
        var expected: [URL: RawFileSafety.FileIdentity] = [:]
        var invalid = Set<URL>()
        var selected = Set<URL>()
        for item in items {
            guard let original = item.original else { continue }
            let group = groups[original] ?? []
            guard let identity = item.identity,
                  moved[original]?.standardizedFileURL == item.url.standardizedFileURL,
                  item.reviewed[original] == identity, Set(group) == Set(item.reviewed.keys),
                  item.reviewed.allSatisfy({ expected[$0.key] == nil || expected[$0.key] == $0.value }) else {
                report(RawFileSafety.unverifiedMessage)
                invalid.formUnion(group)
                continue
            }
            expected.merge(item.reviewed) { old, _ in old }
            selected.insert(original)
        }
        selected.subtract(invalid)
        let result = Trash.restore(moved, identities: record?.trashedIdentities,
                                   originalVolumeUUIDs: record?.originalVolumeUUIDs ?? [:],
                                   rollbackIdentities: record?.rollbackIdentities ?? [:], reviewed: expected,
                                   selected: selected, to: directory)
        if let reason = result.blockedReason { report(reason) }
        return Result(count: selected.intersection(result.restored).count, outcome: result)
    }

    /// 和这段视频一起删掉的 .LRF / .SRT / .THM / .LRV / .XML（废纸篓里的位置 → 原位置），从「最近一次删除」的记录里找；
    /// 附属文件本身不在列表里显示，放回视频时一起放回
    static func videoCompanions(of item: Found) -> [(URL, URL)] {
        guard let original = item.original, Video.isVideo(original),
              let rec = ViewerViewController.lastTrash else { return [] }
        let dir = original.deletingLastPathComponent().standardizedFileURL.path
        let siblings = rec.moved.filter { $0.key.deletingLastPathComponent().standardizedFileURL.path == dir }
        let names = siblings.keys.map(\.lastPathComponent)
        let picked = Set(VideoCompanions.match(video: original.lastPathComponent, among: names))
        return siblings.filter { picked.contains($0.key.lastPathComponent) }
            .map { ($0.value, $0.key) }
            .filter { FileManager.default.fileExists(atPath: $0.0.path) }
    }

    func finish(done: Int, total: Int, blockedReason: String? = nil) {
        var messages: [String] = []
        if done > 0 { messages.append(L10n.f("trashbrowse.restored", "已放回 %d 张", done)) }
        if done < total { messages.append(L10n.f("trashbrowse.failed", "%d 张没能放回", total - done)) }
        if let blockedReason { messages.append(blockedReason) }
        pendingMessage = (messages.joined(separator: " · "), blockedReason != nil)
        startScan()
    }
}
