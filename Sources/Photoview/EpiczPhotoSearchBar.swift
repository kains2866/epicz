import AppKit

@MainActor
final class EpiczPhotoSearchBar: NSView, NSSearchFieldDelegate {
    enum Status: Equatable {
        case idle
        case searching(processed: Int, total: Int, matches: Int)
        case finished(matches: Int)
        case cancelled
        case stopped(matches: Int)
        case failed(message: String? = nil)

        fileprivate var isSearching: Bool {
            if case .searching = self { return true }
            return false
        }

        fileprivate var text: String {
            switch self {
            case .idle:
                return ""
            case .searching(_, let total, _) where total <= 0:
                return L10n.t("photoSearch.searching", "正在搜索照片…")
            case .searching(let processed, let total, let matches):
                return L10n.f("photoSearch.progress", "%1$@ 张匹配 · 已检查 %2$@/%3$@",
                              matches.formatted(), processed.formatted(), total.formatted())
            case .finished(let matches) where matches <= 0:
                return L10n.t("photoSearch.noResults", "未找到匹配的照片")
            case .finished(let matches):
                return L10n.f("photoSearch.results", "匹配照片数：%1$@", matches.formatted())
            case .cancelled:
                return L10n.t("photoSearch.unchanged", "已停止 · 原列表未变")
            case .stopped(let matches):
                return L10n.f("photoSearch.stoppedMatches", "已停止 · 保留 %1$@ 张匹配", matches.formatted())
            case .failed(let message):
                return message ?? L10n.t("photoSearch.error", "无法搜索照片")
            }
        }

        fileprivate var toolbarText: String {
            switch self {
            case .searching(_, let total, _) where total <= 0:
                return text
            case .searching(_, _, let matches), .finished(let matches):
                return L10n.f("photoSearch.toolbar.matches", "匹配：%1$@", matches.formatted())
            case .failed:
                return L10n.t("photoSearch.error", "无法搜索照片")
            default:
                return text
            }
        }
    }

    static let transitionDuration: TimeInterval = 0.30

    var onSubmit: ((String, EpiczPhotoSearch.Mode) -> Void)?
    var onClear: (() -> Void)?
    var onCancel: (() -> Void)?
    var onNextBatch: (() -> Void)?

    private var nextBatchQuery: String?
    private var canAdvanceBatch: Bool {
        !status.isSearching && !nextBatchButton.isHidden && !isComposing &&
            (nextBatchQuery == nil || nextBatchQuery == query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func showNextBatch(_ visible: Bool, for text: String? = nil) {
        nextBatchQuery = visible ? text : nil
        nextBatchButton.isHidden = !visible
        if onLibraryExit != nil { updateLibraryAction() }
    }

    var hasEnteredQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func restoreQuery(_ text: String, mode: EpiczPhotoSearch.Mode) {
        if let editor = fieldEditor {
            editor.inputContext?.discardMarkedText()
            editor.string = text
            editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        searchField.stringValue = text
        if let index = modes.firstIndex(of: mode) {
            modeControl.selectedSegment = index
            if onLibraryExit != nil { selectCompactMode(index) }
        }
        hadQuery = !text.isEmpty
    }

    func configureForLibrary(onExit: @escaping () -> Void, onEscape: @escaping () -> Void) {
        onLibraryEscape = onEscape
        onLibraryExit = onExit
        exitButton.title = L10n.t("photoSearch.exit", "退出搜索")
        exitButton.identifier = NSUserInterfaceItemIdentifier("photoSearch.exit")
        exitButton.bezelStyle = .rounded
        exitButton.controlSize = .small
        exitButton.target = self
        exitButton.action = #selector(exitLibrarySearch)

        compactMode.controlSize = modeControl.controlSize
        compactMode.bezelStyle = .rounded
        compactMode.imagePosition = .imageOnly
        // A pull-down uses its first item as the visible icon and keeps the
        // localized choices (including their checkmark) in the native menu.
        let modeTitle = modeControl.accessibilityLabel() ?? ""
        compactMode.addItem(withTitle: modeTitle)
        compactMode.item(at: 0)?.image = NSImage(systemSymbolName: "line.3.horizontal.decrease", accessibilityDescription: modeTitle)
        for index in 0..<modeControl.segmentCount {
            compactMode.addItem(withTitle: modeControl.label(forSegment: index) ?? "")
            let item = compactMode.lastItem
            item?.tag = index
            item?.target = self
            item?.action = #selector(changeCompactLibrarySearchMode(_:))
        }
        compactMode.setAccessibilityLabel(modeTitle)
        selectCompactMode(modeControl.selectedSegment)
        compactMode.isHidden = true
        modeControl.target = self
        modeControl.action = #selector(changeLibrarySearchMode)

        for control in [spinner, statusLabel, cancelButton] as [NSView] {
            statusRow.removeArrangedSubview(control)
            control.removeFromSuperview()
        }
        statusRow.removeFromSuperview()
        [compactMode, spinner, statusLabel, cancelButton, exitButton].forEach(controlsRow.addArrangedSubview)
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for control in [compactMode, cancelButton, exitButton] as [NSView] {
            control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        modeControl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        cancelButton.title = stopTitle
        libraryExitWidth = exitButton.intrinsicContentSize.width
        let clear = NSButton(title: clearTitle, target: nil, action: nil)
        clear.controlSize = cancelButton.controlSize
        libraryActionWidth = max(clear.intrinsicContentSize.width, cancelButton.intrinsicContentSize.width, nextBatchButton.intrinsicContentSize.width)
        actionWidth.constant = libraryActionWidth
        NSLayoutConstraint.activate([
            actionWidth,
            compactMode.widthAnchor.constraint(equalToConstant: Self.compactModeWidth),
        ])
        Theme.paint(self, background: .clear, border: .clear)
        layer?.borderWidth = 0
        statusLabel.appearance = NSAppearance(named: .darkAqua)
        statusLabel.wantsLayer = true
        statusLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.84).cgColor
        statusLabel.layer?.cornerRadius = 4
        // Auto Layout aligns the bezel, while the AppKit control frame also includes
        // the focus ring. Keep that entire frame inside the clipped search slot.
        controlsRowInsets[0].constant = 6
        controlsRowInsets[1].constant = -6
        modeControl.wantsLayer = true
        compactMode.wantsLayer = true
        let fieldMinimum = searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.libraryFieldMinimum)
        fieldMinimum.priority = .required - 1
        fieldMinimum.isActive = true
        renderStatus(previous: status)
    }

    // Reserve space for the running and completed states before selecting a row, so
    // progress and the transition from Stop to Next Batch cannot relocate the bar.
    func libraryMinimumWidth(compactMode: Bool, matchCapacity: Int) -> CGFloat {
        // Keep the baseline allowance for a full Photos batch even before a scope loads.
        let capacity = max(matchCapacity, 2_000)
        let running = [Status.searching(processed: 0, total: 0, matches: 0),
                       .searching(processed: 0, total: capacity, matches: capacity)]
        let runningWidth = running.map {
            libraryWidth(for: $0.toolbarText, compactMode: compactMode, action: true, spinning: true)
        }.max() ?? 0
        let finishedWidth = libraryWidth(for: Status.finished(matches: capacity).toolbarText,
                                         compactMode: compactMode, action: true, spinning: false)
        let restingWidth = [Status.stopped(matches: capacity), .cancelled, .failed()]
            .map { libraryWidth(for: $0.toolbarText, compactMode: compactMode, action: false, spinning: false) }.max() ?? 0
        return ceil(max(runningWidth, finishedWidth, restingWidth))
    }

    func fitLibraryToolbar(width: CGFloat, floating: Bool, matchCapacity: Int) -> Bool {
        libraryToolbarWidth = width
        // Keep space for the batch range even when a localized match count barely
        // fits. Pick the controls once for this width, independent of progress.
        func minimum(compact: Bool) -> CGFloat {
            let capacity = max(matchCapacity, 2_000)
            let minimum = libraryMinimumWidth(compactMode: compact, matchCapacity: capacity)
            let matches = Status.finished(matches: capacity).toolbarText
            let suffix = onNextBatch == nil ? "" : " · 1–\(capacity.formatted())…"
            let running = libraryWidth(for: matches + suffix, compactMode: compact, action: true, spinning: true)
            let stopped = libraryWidth(for: Status.stopped(matches: capacity).toolbarText,
                                       compactMode: compact, action: true, spinning: false)
            return max(minimum, running, stopped)
        }
        let useMenu = floating || width < minimum(compact: false)
        let useIcons = floating || width < minimum(compact: true)
        if useIcons != compactActions {
            compactActions = useIcons
            controlsRow.spacing = useIcons ? 4 : 8
            actionWidth.constant = useIcons ? 36 : libraryActionWidth
            exitButton.image = useIcons ? NSImage(systemSymbolName: "xmark", accessibilityDescription: nil) : nil
            exitButton.imagePosition = useIcons ? .imageOnly : .noImage
            exitButton.toolTip = exitButton.title
            exitButton.setAccessibilityLabel(exitButton.title)
            updateLibraryAction()
        }
        let modeControlChanged = useMenu != modeControl.isHidden
        if modeControlChanged {
            let oldControl = useMenu ? modeControl as NSControl : compactMode
            let newControl = useMenu ? compactMode as NSControl : modeControl
            newControl.isHidden = false
            if useMenu { selectCompactMode(modeControl.selectedSegment) }
            if window?.firstResponder === oldControl { window?.makeFirstResponder(newControl) }
            oldControl.isHidden = true
        }
        updateLibraryStatusText()
        return modeControlChanged
    }

    private func libraryWidth(for text: String, compactMode: Bool, action: Bool, spinning: Bool,
                              iconActions: Bool = false) -> CGFloat {
        let modeWidth = compactMode ? Self.compactModeWidth : modeControl.intrinsicContentSize.width
        var widths = [Self.libraryFieldMinimum, modeWidth, iconActions ? exitButton.intrinsicContentSize.width : libraryExitWidth]
        if !text.isEmpty, let cell = statusLabel.cell?.copy() as? NSCell {
            cell.stringValue = text
            widths.append(ceil(cell.cellSize.width) + 2)
        }
        if action { widths.append(iconActions ? actionWidth.constant : libraryActionWidth) }
        if spinning { widths.append(16) }
        return widths.reduce(0, +) + CGFloat(widths.count - 1) * (iconActions ? 4 : 8) + 12
    }
    /// Index coverage for scopes with unavailable or unexamined items.
    var statusSuffix: String = "" {
        didSet {
            guard statusSuffix != oldValue, status != .idle else { return }
            renderStatus(previous: status)
        }
    }
    private(set) var status: Status = .idle

    private let searchField = NSSearchField()
    private let modes: [EpiczPhotoSearch.Mode] = [.all, .content, .text]
    private let modeControl = NSSegmentedControl()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: L10n.t("alert.cancel", "取消"), target: nil, action: nil)
    private let nextBatchButton = NSButton()
    private let exitButton = NSButton()
    private let compactMode = NSPopUpButton(frame: .zero, pullsDown: true)
    private var onLibraryEscape: (() -> Void)?
    private var onLibraryExit: (() -> Void)?
    private let controlsRow = NSStackView()
    private let statusRow = NSStackView()
    private var hadQuery = false
    private var libraryToolbarWidth: CGFloat = 0
    private var libraryActionWidth: CGFloat = 0
    private var libraryExitWidth: CGFloat = 0
    private lazy var actionWidth = cancelButton.widthAnchor.constraint(equalToConstant: 0)
    private var compactActions = false
    private static let libraryFieldMinimum: CGFloat = 96
    private static let compactModeWidth: CGFloat = 36
    private lazy var stopTitle = L10n.t("photoSearch.stop", "停止搜索")
    private lazy var clearTitle = L10n.t("photoSearch.clear", "清除筛选")
    private lazy var limitedOCRHelp = PhotoSearchVision.usesLimitedOCR
        ? L10n.t("photoSearch.limitedOCR", "Rosetta 下的图中文字识别仅支持部分语言。请以 Apple 芯片原生模式打开 epicz，以识别更多语言。") : nil
    private var currentOCRHelp: String? { modes[modeControl.selectedSegment].includesText ? limitedOCRHelp : nil }
    private lazy var controlsTop = controlsRow.topAnchor.constraint(equalTo: topAnchor, constant: 6)
    private lazy var controlsRowInsets = [
        controlsRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
        controlsRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
    ]
    private lazy var compactBottom = bottomAnchor.constraint(equalTo: controlsRow.bottomAnchor, constant: 6)
    private lazy var expandedBottom = bottomAnchor.constraint(equalTo: statusRow.bottomAnchor, constant: 6)

    override init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect)
        configureControls()
        configureLayout()
        renderStatus(previous: .idle)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }

    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        didSet {
            for view in [controlsRow, statusRow, searchField, modeControl, compactMode, statusLabel, cancelButton, nextBatchButton, exitButton] as [NSView] {
                view.userInterfaceLayoutDirection = userInterfaceLayoutDirection
            }
        }
    }

    @discardableResult
    func focusSearchField() -> Bool {
        if let window, let fieldEditor, window.firstResponder === fieldEditor { return true }
        return window?.makeFirstResponder(searchField) ?? false
    }

    func updateStatus(_ status: Status) {
        let previous = self.status
        guard status != previous else { return }
        self.status = status
        renderStatus(previous: previous)
    }

    func reset() {
        hadQuery = false
        statusSuffix = ""
        showNextBatch(false)
        if let fieldEditor {
            fieldEditor.inputContext?.discardMarkedText()
            fieldEditor.string = ""
            fieldEditor.setSelectedRange(NSRange(location: 0, length: 0))
        }
        searchField.stringValue = ""
        updateStatus(.idle)
    }

    @discardableResult
    func handleEscape() -> Bool {
        guard !isComposing, !isHiddenOrHasHiddenAncestor else { return false }
        if let onLibraryEscape {
            onLibraryEscape()
            return true
        }
        if status.isSearching {
            cancelSearch()
        } else if !query.isEmpty || status != .idle {
            clearSearch()
        } else {
            return false
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if !handleEscape() { super.cancelOperation(sender) }
    }

    func controlTextDidChange(_ notification: Notification) {
        if !query.isEmpty { hadQuery = true }
        else if onLibraryExit != nil && hadQuery && !isComposing { clearSearch() }
        if nextBatchQuery != nil { updateLibraryAction() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if !isComposing { submitSearch() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            return isComposing || handleEscape()
        default:
            return false
        }
    }

    private var fieldEditor: NSTextView? { searchField.currentEditor() as? NSTextView }
    private var isComposing: Bool { (fieldEditor as? SearchFieldEditor)?.isComposing == true }
    private var query: String { fieldEditor?.string ?? searchField.stringValue }

    @objc private func searchFieldAction() {
        guard !isComposing else { return }
        if query.isEmpty {
            if hadQuery { clearSearch() }
        } else {
            submitSearch()
        }
    }

    private func submitSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            clearSearch()
        } else {
            hadQuery = true
            onSubmit?(trimmed, modes[modeControl.selectedSegment])
        }
    }

    @objc private func clearSearch() {
        reset()
        onClear?()
    }

    @objc private func cancelSearch() {
        guard status.isSearching else { return }
        if onLibraryExit == nil { updateStatus(.cancelled) }
        onCancel?()
    }

    @objc private func exitLibrarySearch() { onLibraryExit?() }

    @objc private func changeLibrarySearchMode() {
        let previous = compactMode.itemArray.dropFirst().first { $0.state == .on }?.tag
        if previous != modeControl.selectedSegment, window?.isVisible == true,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = Self.transitionDuration
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let control: NSControl = modeControl.isHidden ? compactMode : modeControl
            control.layer?.add(transition, forKey: kCATransition)
        }
        selectCompactMode(modeControl.selectedSegment)
        guard !isComposing else { return }
        switch status {
        case .searching, .finished: submitSearch()
        case .idle, .cancelled, .stopped, .failed: break
        }
    }

    @objc private func changeCompactLibrarySearchMode(_ item: NSMenuItem) {
        modeControl.selectedSegment = item.tag
        changeLibrarySearchMode()
    }

    private func selectCompactMode(_ index: Int) {
        for item in compactMode.itemArray.dropFirst() { item.state = item.tag == index ? .on : .off }
        let title = modeControl.label(forSegment: index) ?? ""
        compactMode.setAccessibilityValue(title)
        let help = currentOCRHelp
        let name = (compactMode.accessibilityLabel() ?? "") + " · " + title
        compactMode.toolTip = [name, help].compactMap { $0 }.joined(separator: "\n")
        modeControl.toolTip = help
        updateSearchHelp(ocrHelp: help)
        for control in [modeControl, compactMode] as [NSControl] {
            control.setAccessibilityHelp(help)
        }
    }

    private func updateLibraryAction() {
        let isNext = canAdvanceBatch
        let clear: Bool
        if case .stopped = status { clear = !isNext } else { clear = false }
        let action = clear ? #selector(clearSearch) : (isNext ? #selector(searchNextBatch) : #selector(cancelSearch))
        let visible = status.isSearching || isNext || clear
        if window?.firstResponder === cancelButton && (!visible || cancelButton.action != action) {
            focusSearchField()
        }
        cancelButton.title = clear ? clearTitle : (isNext ? nextBatchButton.title : stopTitle)
        let symbol = clear ? "clear" : (isNext ? "forward.end" : "stop.fill")
        cancelButton.image = compactActions ? NSImage(systemSymbolName: symbol, accessibilityDescription: nil) : nil
        cancelButton.imagePosition = compactActions ? .imageOnly : .noImage
        cancelButton.toolTip = isNext ? nextBatchButton.toolTip : cancelButton.title
        cancelButton.setAccessibilityHelp(isNext ? Self.nextBatchHelp : nil)
        cancelButton.setAccessibilityLabel(cancelButton.title)
        cancelButton.identifier = isNext ? nextBatchButton.identifier : NSUserInterfaceItemIdentifier(clear ? "photoSearch.clear" : "photoSearch.stop")
        cancelButton.action = action
        cancelButton.isHidden = !visible
        updateLibraryStatusText()
    }

    private func updateLibraryStatusText() {
        func fits(_ text: String) -> Bool {
            libraryWidth(for: text, compactMode: modeControl.isHidden, action: !cancelButton.isHidden,
                         spinning: status.isSearching, iconActions: compactActions) <= libraryToolbarWidth
        }
        let full = status.text + statusSuffix
        var text = fits(full) ? full : status.toolbarText + statusSuffix
        if !statusSuffix.isEmpty, !fits(text) {
            // Keep the match count and as much of the batch range as fits. The full
            // status is always available in the tooltip and VoiceOver label.
            var lower = 0, upper = statusSuffix.count
            while lower < upper {
                let mid = (lower + upper + 1) / 2
                if fits(status.toolbarText + statusSuffix.prefix(mid) + "…") { lower = mid }
                else { upper = mid - 1 }
            }
            text = status.toolbarText + statusSuffix.prefix(lower) + "…"
        }
        if statusLabel.stringValue != text { statusLabel.stringValue = text }
    }

    static var submitHint: String { L10n.t("photoSearch.submitHint", "输入关键词，按回车搜索") }
    static var nextBatchHelp: String { L10n.t("photoSearch.nextBatchHelp", "下一批的搜索结果会替换当前结果。") }

    private func updateSearchHelp(ocrHelp: String? = nil) {
        let help = [Self.submitHint, ocrHelp].compactMap { $0 }.joined(separator: "\n")
        searchField.toolTip = help
        searchField.setAccessibilityHelp(help)
    }

    private func configureControls() {
        let searchTitle = L10n.t("photoSearch.field", "搜索照片")
        searchField.cell = SearchFieldCell(textCell: "")
        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.isBezeled = true
        searchField.placeholderString = Self.submitHint
        searchField.setAccessibilityLabel(searchTitle)
        searchField.sendsWholeSearchString = true
        searchField.sendsSearchStringImmediately = false
        searchField.cell?.sendsActionOnEndEditing = false
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldAction)
        searchField.controlSize = .small
        searchField.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let modeTitles = [
            L10n.t("photoSearch.mode.all", "全部"),
            L10n.t("photoSearch.mode.content", "内容"),
            L10n.t("photoSearch.mode.text", "文字"),
        ]
        modeControl.segmentCount = modeTitles.count
        for (index, title) in modeTitles.enumerated() {
            modeControl.setLabel(title, forSegment: index)
        }
        modeControl.trackingMode = .selectOne
        modeControl.selectedSegment = 0
        updateSearchHelp()
        modeControl.controlSize = .small
        modeControl.setAccessibilityLabel(L10n.t("photoSearch.mode", "搜索范围"))
        modeControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(cancelSearch)

        nextBatchButton.title = L10n.t("photoSearch.nextBatch", "搜索下一批")
        nextBatchButton.toolTip = nextBatchButton.title + "\n" + Self.nextBatchHelp
        nextBatchButton.setAccessibilityHelp(Self.nextBatchHelp)
        nextBatchButton.identifier = NSUserInterfaceItemIdentifier("photoSearch.nextBatch")
        nextBatchButton.bezelStyle = .rounded
        nextBatchButton.controlSize = .small
        nextBatchButton.target = self
        nextBatchButton.action = #selector(searchNextBatch)
        nextBatchButton.isHidden = true
    }

    @objc private func searchNextBatch() {
        guard canAdvanceBatch else { return }
        onNextBatch?()
    }

    private func configureLayout() {
        Theme.paint(self, background: .windowBackgroundColor, border: Theme.overlay(0.16))
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        [searchField, modeControl].forEach(controlsRow.addArrangedSubview)
        [spinner, statusLabel, cancelButton, nextBatchButton].forEach(statusRow.addArrangedSubview)
        for row in [controlsRow, statusRow] {
            row.distribution = .fill
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
            NSLayoutConstraint.activate(row === controlsRow ? controlsRowInsets : [
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            ])
        }

        let preferredFieldWidth = searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 96)
        preferredFieldWidth.priority = .defaultLow + 1
        NSLayoutConstraint.activate([
            preferredFieldWidth,
            controlsTop,
            statusRow.topAnchor.constraint(equalTo: controlsRow.bottomAnchor, constant: 4),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    private func renderStatus(previous: Status) {
        let message = status.text + statusSuffix
        let detail = [message.isEmpty ? nil : message, currentOCRHelp].compactMap { $0 }.joined(separator: "\n")
        statusLabel.toolTip = detail.isEmpty ? nil : detail
        if onLibraryExit != nil {
            statusLabel.setAccessibilityLabel(detail.isEmpty ? nil : detail)
            statusLabel.isHidden = message.isEmpty
        } else {
            statusLabel.stringValue = message
        }
        if case .failed = status {
            statusLabel.textColor = .systemRed
        } else {
            statusLabel.textColor = onLibraryExit == nil ? .secondaryLabelColor : .white
        }

        let isSearching = status.isSearching
        spinner.isHidden = !isSearching
        if isSearching && !previous.isSearching { spinner.startAnimation(nil) }
        if !isSearching && previous.isSearching { spinner.stopAnimation(nil) }

        let hasStatus = status != .idle
        if onLibraryExit != nil {
            updateLibraryAction()
        } else {
            if !isSearching, window?.firstResponder === cancelButton { focusSearchField() }
            cancelButton.isHidden = !isSearching
            statusRow.isHidden = !hasStatus
            if hasStatus && !expandedBottom.isActive {
                compactBottom.isActive = false
                expandedBottom.isActive = true
            } else if !hasStatus && !compactBottom.isActive {
                expandedBottom.isActive = false
                compactBottom.isActive = true
            }
        }

        if let window, window.isVisible, hasStatus, !isHiddenOrHasHiddenAncestor,
           !isSearching || !previous.isSearching {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: detail, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }
}

private final class SearchFieldCell: NSSearchFieldCell {
    private lazy var editor: SearchFieldEditor = {
        let editor = SearchFieldEditor()
        editor.isFieldEditor = true
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        editor
    }
}

private final class SearchFieldEditor: NSTextView {
    private var startedKeyWithMarkedText = false
    var isComposing: Bool { startedKeyWithMarkedText || hasMarkedText() }

    override func keyDown(with event: NSEvent) {
        startedKeyWithMarkedText = hasMarkedText()
        defer { startedKeyWithMarkedText = false }
        super.keyDown(with: event)
    }
}
