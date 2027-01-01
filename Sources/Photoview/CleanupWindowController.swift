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
        Theme.windowSurface.setFill()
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
    var backgroundScanner: CleanupBackgroundScanner?
    private var registeredScanner: CleanupBackgroundScanner?
    private var openingTask: Task<Void, Never>?
    private var openingGeneration: UUID?
    private var waitingForWindowAccess: Bool { openingGeneration == generation }
    private var managedScope = false
    private var backgroundSnapshot = false
    private var generation = UUID()
    private var resumedCounts = (completed: 0, reused: 0, analyzed: 0, restored: 0)
    private var reloadTask: Task<Void, Never>?
    private var recoveryAttempts = 0
    private enum ChangeRetry { case none, scheduled, manual, interrupted }
    private var changeRetry = ChangeRetry.none
    private var pausedForChange = false
    private var deferredLibraryChange = false
    private var deletionFailure: String?
    private var refreshQueued = false
    private(set) var refreshingLibrary = false
    private var comparisonBeforeSync: [CleanupKey]?
    private var selectionBeforeSync: [CleanupKey]?
    private var sectionChosen = false
    private var counts = [CleanupSection: Int]()
    private var reviewGroups = [Set<String>]()
    private var pendingSize: String?
    private var reviewedSections = Set<CleanupSection>()
    private var feedbackUndoTime: TimeInterval?
    private var undoDestinations = [TimeInterval: (group: String, active: String?)]()
    private var otherChecks = [String: CleanupKey]()
    private let scope = NSPopUpButton()
    private let scopeTitle = NSTextField(labelWithString: "")
    private let sectionButton = NSPopUpButton()
    private let sectionTrack = CleanupSectionTrack()
    private let topDivider = NSView()
    private var sectionButtons = [CleanupSectionButton]()
    private var keptButton: CleanupSectionButton?
    private var pendingTabButton: CleanupSectionButton?
    private let statusStrip = CleanupStatusStrip()
    private let statusDot = CleanupStatusDot()
    private let detailsButton = ToolbarButton()
    private let detailsPopover = NSPopover()
    private let detailsContent = CleanupDetailsPopover()
    private var detailsRows = [(String, String)]()
    private let status = NSTextField(labelWithString: "")
    private let reviewSummary = NSTextField(labelWithString: "")
    let notice = NSTextField(labelWithString: "")
    private let progress = CleanupProgressRail()
    private let indexHint = NSButton()
    private let feedbackRow = CleanupFeedbackRow()
    private lazy var feedbackHeight = feedbackRow.heightAnchor.constraint(equalToConstant: 0)
    private var feedbackFonts = [NSKeyValueObservation]()
    private let feedbackBar = CleanupFeedbackBar()
    private let feedbackLabel = NSTextField(labelWithString: "")
    private let undoButton = NSButton()
    private let suggestedButton = NSButton()
    private let staleDraftsButton = NSButton()
    private let removeButton = NSButton()
    private let unavailableButton = NSButton()
    private let retryPendingButton = NSButton()
    private let pause = NSButton()
    private var verificationTask: Task<Void, Never>?
    private var deletionInProgress = false
    private var nextProgressUpdate = ContinuousClock.now
    private let actions = NSPopUpButton(frame: .zero, pullsDown: true)
    private let pendingButton = NSButton()
    private let pendingTint = Theme.color(
        dark: .systemRed.blended(withFraction: 0.45, of: .white) ?? .systemRed,
        light: .systemRed.blended(withFraction: 0.25, of: .black) ?? .systemRed)
    private lazy var pendingSymbol = NSImage.SymbolConfiguration(paletteColors: [pendingTint])
    private let position = NSTextField(labelWithString: "")
    // Keep this row visible during comparison so progress and safety messages never shift the canvas.
    private let tools = NSStackView()
    private let scanRow = NSStackView()
    private let footer = NSStackView()
    private lazy var footerMinimum = footer.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
    private let selectionCount = NSTextField(labelWithString: "")
    private let batchHint = NSTextField(labelWithString: "")
    private var reviewButtons = [String: NSButton]()
    private let primary = CleanupActionButton()
    private func navigationIcon(_ symbol: String, _ key: String, _ action: Selector) -> (box: NSView, button: ToolbarButton) {
        let title = cleanupText(key)
        let pair = ToolbarButton.iconButton(target: self, symbol: symbol, tip: title, action: action,
            size: NSSize(width: 24, height: 24), cornerRadius: 6, symbolSize: 13)
        pair.1.setAccessibilityLabel(title)
        return pair
    }
    private lazy var gridIcon = navigationIcon("square.grid.2x2", "back", #selector(leave))
    private lazy var previousIcon = navigationIcon("chevron.backward", "previous", #selector(moveGroup(_:)))
    private lazy var nextIcon = navigationIcon("chevron.forward", "next", #selector(moveGroup(_:)))
    private var previous: NSButton { previousIcon.button }
    private var next: NSButton { nextIcon.button }
    private var previousTitle: String { section.groupsPhotos ? cleanupText("previous") : L10n.t("menu.prev", "上一项") }
    private var nextTitle: String { section.groupsPhotos ? cleanupText("next") : L10n.t("menu.next", "下一项") }
    private let gallery = CleanupGridView(frame: .zero)
    private let comparison = CleanupComparisonView(frame: .zero)
    private let empty = NSTextField(wrappingLabelWithString: "")
    private(set) var decisions: CleanupDecisions?
    private var decisionNamespace: String?
    private(set) var run: CleanupRun?
    let mutation = CleanupMutation()
    var changed = false
    private var reviewDirectory: RawFileSafety.FileIdentity?
    private var pendingRecovery = false
    var checking = false {
        didSet {
            if !checking && pendingRecovery && !mutation.isBusy {
                pendingRecovery = false
                invalidate()
            }
        }
    }
    @objc private func trashRestored(_ notification: Notification) {
        guard !stale, let recovery = notification.object as? Trash.Recovery, recovery.affects(reviewDirectory) else { return }
        if checking || mutation.isBusy {
            pendingRecovery = true
            stale = true // Reject any plan currently waiting for confirmation.
        } else { invalidate() }
    }
    var stale = false
    var full = false
    var section = CleanupSection.duplicate
    var rows = [CleanupRow]()
    var focused: CleanupRow? { didSet { if focused == nil { usesPairActions = false } } }
    private(set) var usesPairActions = false
    func comparisonSide(_ id: String) -> Int? { (0...1).first { comparison.photoID(side: $0) == id } }
    var retainTargets: [String] {
        guard let focused else { return [] }
        if focused.ids.count == 1 { return focused.ids }
        guard comparison.showsPair else { return [] }
        let pair = (0...1).compactMap { comparison.photoID(side: $0) }
        return pair.count == 2 && pair.allSatisfy(focused.ids.contains) ? pair : []
    }
    var current: String?
    var selected = Set<String>()
    var grid: NSCollectionView { gallery.grid }
    var row: CleanupRow? { focused ?? rows.first { $0.id == current } }
    var isScanFinished: Bool { run?.finished == true || run?.stopped == true }
    var debugSummary: String { "\(debugScopeText) \(debugProgressText) \(rows.count)" }
    var debugScopeText: String { initial.canExpand ? scope.title : scopeTitle.stringValue }
    var debugProgressText: String { status.stringValue }
    var debugReviewSummary: String { reviewSummary.stringValue }

    convenience init(parent: NSWindow, library: CleanupLibraryReview, onClose: @escaping (Bool) -> Void) {
        self.init(parent: parent, source: library.source, onClose: onClose)
        libraryReview = library
    }

    init(parent: NSWindow, source: CleanupSource, onClose: @escaping (Bool) -> Void) {
        self.parent = parent
        self.initial = source
        self.onClose = onClose
        let window = CleanupPanel(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 720),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.title = L10n.t("cleanup.title", "清理模式")
        Theme.styleWindow(window)
        window.contentMinSize = NSSize(width: 640, height: 420)
        window.delegate = self
        window.contentView = CleanupBackground(frame: window.contentLayoutRect)
        build(window.contentView!)
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(trashRestored(_:)), name: Trash.didRestore, object: nil)
        notifications.addObserver(self, selector: #selector(parentClosed), name: NSWindow.willCloseNotification, object: parent)
        notifications.addObserver(self, selector: #selector(decisionsChanged), name: CleanupDecisions.didChange, object: nil)
        for name in [CleanupStorage.backgroundScanDidChange, CleanupStorage.didChangeIndex, SettingsWindowController.didChange] {
            notifications.addObserver(self, selector: #selector(backgroundSettingsChanged), name: name, object: nil)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build(_ root: NSView) {
        func configure(_ button: NSButton, _ label: String, _ action: Selector) {
            button.bezelStyle = .rounded
            button.title = label
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
            button.toolTip = label
        }
        gridIcon.button.toolTip = cleanupToolTip(cleanupText("back"), shortcut: "Esc")
        configure(pause, cleanupText("pause"), #selector(togglePause))
        configure(primary, cleanupText("review"), #selector(primaryAction))
        primary.identifier = NSUserInterfaceItemIdentifier("cleanup.primary")
        configure(suggestedButton, cleanupText("suggested"), #selector(queueSuggested))
        suggestedButton.identifier = NSUserInterfaceItemIdentifier("cleanup.suggested")
        configure(staleDraftsButton, "", #selector(clearStaleDrafts))
        staleDraftsButton.identifier = .init("cleanup.staleDrafts")
        configure(removeButton, cleanupText("remove"), #selector(removeFromAlbum))
        removeButton.identifier = NSUserInterfaceItemIdentifier("cleanup.remove")
        configure(unavailableButton, "", #selector(showUnavailablePhotos))
        unavailableButton.identifier = .init("cleanup.unavailable")
        configure(retryPendingButton, L10n.t("photoLibrary.retry", "重试"), #selector(retryPending))
        retryPendingButton.identifier = .init("cleanup.retryPending")
        configure(undoButton, L10n.t("menu.undo", "撤销"), #selector(undoFeedback))
        undoButton.toolTip = cleanupToolTip(undoButton.title, shortcut: "⌘Z")
        undoButton.controlSize = .small
        undoButton.identifier = NSUserInterfaceItemIdentifier("cleanup.undo")
        undoButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        feedbackBar.isHidden = true
        feedbackLabel.identifier = .init("cleanup.feedback")
        feedbackLabel.font = .systemFont(ofSize: 12, weight: .medium)
        feedbackLabel.usesSingleLineMode = true
        feedbackBar.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 8)
        feedbackBar.spacing = 12
        Theme.paint(feedbackBar, background: Theme.overlay(0.075), border: .separatorColor)
        feedbackBar.layer?.cornerRadius = 12
        feedbackBar.layer?.borderWidth = 1
        feedbackBar.addArrangedSubview(feedbackLabel)
        feedbackBar.addArrangedSubview(undoButton)
        // Compress the message before clipping Undo, even when the stack
        // switches between one and two visible controls.
        feedbackBar.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        feedbackBar.translatesAutoresizingMaskIntoConstraints = false
        feedbackRow.addSubview(feedbackBar)
        NSLayoutConstraint.activate([feedbackHeight,
            feedbackBar.leadingAnchor.constraint(equalTo: feedbackRow.leadingAnchor, constant: 18),
            feedbackBar.trailingAnchor.constraint(lessThanOrEqualTo: feedbackRow.trailingAnchor, constant: -18),
            feedbackBar.centerYAnchor.constraint(equalTo: feedbackRow.centerYAnchor)])
        feedbackBar.visibilityChanged = { [weak self] in self?.updateFeedbackRow() }
        feedbackFonts = ([feedbackLabel, undoButton] as [NSControl]).map { control in
            control.observe(\.font) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.sizeFeedbackRow() }
            }
        }
        sizeFeedbackRow()
        undoButton.isHidden = true
        configure(indexHint, cleanupText("indexHint"), #selector(showIndexSettings))
        indexHint.isBordered = false
        indexHint.contentTintColor = .linkColor
        indexHint.font = .systemFont(ofSize: 12)
        indexHint.cell?.lineBreakMode = .byTruncatingTail
        indexHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        indexHint.isHidden = true
        configure(pendingButton, cleanupText("pending"), #selector(chooseSection(_:)))
        pendingButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: cleanupText("pending"))
        pendingButton.tag = CleanupSection.allCases.firstIndex(of: .pending) ?? 0
        pendingButton.identifier = NSUserInterfaceItemIdentifier("cleanup.pending")
        position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        position.textColor = .secondaryLabelColor
        scope.addItem(withTitle: "\(initial.title) (\(initial.scanCount))")
        scopeTitle.stringValue = scope.title
        scopeTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        scopeTitle.lineBreakMode = .byTruncatingMiddle
        scopeTitle.setContentCompressionResistancePriority(.init(600), for: .horizontal)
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
        sectionButton.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        sectionButton.setContentCompressionResistancePriority(.init(300), for: .horizontal)
        actions.addItem(withTitle: cleanupText("actions"))
        actions.identifier = .init("cleanup.actions")
        actions.menu?.delegate = self
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.controlSize = .small
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        status.textColor = .secondaryLabelColor
        reviewSummary.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        reviewSummary.identifier = .init("cleanup.reviewSummary")
        status.identifier = .init("cleanup.scanProgress")
        detailsButton.isBordered = false
        detailsButton.layer?.cornerRadius = 5
        detailsButton.layer?.borderWidth = 1
        detailsButton.title = cleanupText("details")
        detailsButton.font = .systemFont(ofSize: 11, weight: .medium)
        detailsButton.contentTintColor = .secondaryLabelColor
        detailsButton.target = self
        detailsButton.action = #selector(toggleDetailsPopover(_:))
        detailsButton.isHidden = true
        detailsButton.heightAnchor.constraint(equalToConstant: 20).isActive = true
        detailsButton.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(detailsButton.intrinsicContentSize.width) + 12).isActive = true
        detailsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        detailsButton.setContentHuggingPriority(.required, for: .horizontal)
        Theme.paint(detailsButton, border: Theme.hairline)
        detailsPopover.behavior = .transient
        detailsPopover.contentViewController = detailsContent
        notice.textColor = .secondaryLabelColor
        for label in [status, reviewSummary, notice, feedbackLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let symbols = ["square.on.square", "photo.on.rectangle", "square.stack.3d.up", "eye", "heart", "trash"]
        for (index, category) in CleanupSection.allCases.enumerated() {
            let style: CleanupSectionButton.Style = category.toReview ? .segment : .trailing
            let button = CleanupSectionButton(section: category, symbol: symbols[index], index: index, style: style)
            button.target = self
            button.action = #selector(chooseSection(_:))
            if category == .pending {
                button.identifier = pendingButton.identifier
                pendingTabButton = button
            } else if category == .kept {
                keptButton = button
            }
            sectionButtons.append(button)
            if category.toReview { sectionTrack.stack.addArrangedSubview(button) }
        }
        Theme.paint(topDivider, background: Theme.overlay(0.10))
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topDivider.widthAnchor.constraint(equalToConstant: 1),
            topDivider.heightAnchor.constraint(equalToConstant: 14),
        ])
        let topLeadingSpacer = NSView()
        let topTrailingSpacer = NSView()
        topLeadingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        topTrailingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        var topViews: [NSView] = [gridIcon.box, sectionButton, scopeTitle, scope, previousIcon.box, position, nextIcon.box,
                                  topLeadingSpacer, sectionTrack, topTrailingSpacer]
        if let keptButton { topViews.append(keptButton) }
        if let pendingTabButton { topViews.append(pendingTabButton) }
        topViews += [topDivider, pendingButton, pause, actions]
        let top = NSStackView(views: topViews)
        top.alignment = .centerY
        top.spacing = 6
        top.edgeInsets = NSEdgeInsets(top: 8, left: 78, bottom: 8, right: 16)
        top.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        for view in [statusDot, status, detailsButton, reviewSummary, notice, NSView(), indexHint, suggestedButton, staleDraftsButton, unavailableButton, retryPendingButton, removeButton, primary] as [NSView] {
            tools.addArrangedSubview(view)
        }
        tools.alignment = .centerY
        tools.spacing = 8
        tools.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        tools.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        scanRow.alignment = .centerY
        scanRow.spacing = 6
        notice.setContentCompressionResistancePriority(.init(410), for: .horizontal)
        reviewSummary.setContentCompressionResistancePriority(.init(320), for: .horizontal)
        status.setContentCompressionResistancePriority(.init(210), for: .horizontal)
        for button in [pause, pendingButton, primary, suggestedButton, staleDraftsButton, removeButton] {
            button.cell?.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.init(500), for: .horizontal)
        }
        staleDraftsButton.setContentCompressionResistancePriority(.init(450), for: .horizontal)
        suggestedButton.setContentCompressionResistancePriority(.init(280), for: .horizontal)
        footer.distribution = .fill
        footerMinimum.isActive = true
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        footer.setClippingResistancePriority(.defaultLow, for: .horizontal)
        selectionCount.lineBreakMode = .byTruncatingTail
        selectionCount.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        selectionCount.font = .systemFont(ofSize: 12, weight: .medium)
        footer.addArrangedSubview(selectionCount)
        batchHint.font = .systemFont(ofSize: 12)
        batchHint.textColor = .secondaryLabelColor
        batchHint.setContentCompressionResistancePriority(.init(150), for: .horizontal)
        footer.addArrangedSubview(batchHint)
        footer.addArrangedSubview(NSView())
        let compactSymbols = ["clear": "xmark.circle", "later": "clock", "retain": "heart",
                              "stage": "trash", "unstage": "arrow.uturn.backward"]
        // Selection-specific actions grow towards the leading edge, leaving group actions anchored.
        for key in ["clear", "keep", "stage", "unstage", "later", "retain", "deleteAll"] {
            let button = NSButton()
            configure(button, key == "clear" ? L10n.t("cleanup.selectNone", "全不选") : cleanupText(key), #selector(reviewAction(_:)))
            button.hasDestructiveAction = key == "deleteAll"
            button.identifier = NSUserInterfaceItemIdentifier("cleanup." + key)
            if let symbol = compactSymbols[key] {
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.title)
                button.imagePosition = .noImage
            }
            button.cell?.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.init(450), for: .horizontal)
            button.isHidden = true
            reviewButtons[key] = button
            footer.addArrangedSubview(button)
        }
        let body = NSView()
        gallery.translatesAutoresizingMaskIntoConstraints = false
        comparison.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(gallery)
        body.addSubview(comparison)
        NSLayoutConstraint.activate([
            gallery.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            gallery.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            gallery.topAnchor.constraint(equalTo: body.topAnchor),
            gallery.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            comparison.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            comparison.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            comparison.topAnchor.constraint(equalTo: body.topAnchor, constant: 8),
            comparison.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        body.addSubview(empty)
        empty.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, constant: -32).isActive = true
        empty.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        empty.centerXAnchor.constraint(equalTo: body.centerXAnchor).isActive = true
        empty.centerYAnchor.constraint(equalTo: body.centerYAnchor).isActive = true
        body.setContentHuggingPriority(.init(1), for: .vertical)
        scanRow.isHidden = true
        let stripStack = NSStackView(views: [scanRow, tools])
        stripStack.orientation = .vertical
        stripStack.alignment = .leading
        stripStack.spacing = 4
        stripStack.edgeInsets = NSEdgeInsets(top: 5, left: 18, bottom: 6, right: 18)
        stripStack.translatesAutoresizingMaskIntoConstraints = false
        statusStrip.addSubview(stripStack)
        progress.translatesAutoresizingMaskIntoConstraints = false
        statusStrip.addSubview(progress)
        for v in stripStack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stripStack.widthAnchor, constant: -36).isActive = true }
        NSLayoutConstraint.activate([
            stripStack.leadingAnchor.constraint(equalTo: statusStrip.leadingAnchor),
            stripStack.trailingAnchor.constraint(equalTo: statusStrip.trailingAnchor),
            stripStack.topAnchor.constraint(equalTo: statusStrip.topAnchor),
            stripStack.bottomAnchor.constraint(equalTo: statusStrip.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: statusStrip.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: statusStrip.trailingAnchor),
            progress.bottomAnchor.constraint(equalTo: statusStrip.bottomAnchor),
            progress.heightAnchor.constraint(equalToConstant: 2),
        ])
        let stack = NSStackView(views: [top, statusStrip, body, feedbackRow, footer])
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .leading
        stack.spacing = 0
        stack.setCustomSpacing(6, after: body)
        stack.setCustomSpacing(6, after: feedbackRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
        gallery.onOpen = { [weak self] group, photo in self?.open(group, preferred: photo) }
        gallery.contextMenu = { [weak self] group, ids in
            guard let self, self.focused == nil, !self.refreshingLibrary else { return nil }
            self.current = group
            return self.reviewMenu(ids: ids)
        }
        gallery.onSelection = { [weak self] group, ids in
            // A double-click can end tracking after the comparison has opened.
            guard let self, self.focused == nil, !self.refreshingLibrary else { return }
            self.sectionChosen = true
            self.current = group; self.selected = ids; self.controls()
        }
        comparison.onSelection = { [weak self] ids in
            guard let self, !self.refreshingLibrary else { return }
            self.selected = ids; self.controls()
        }
        comparison.onPresentationChange = { [weak self] in self?.controls() }
        comparison.onAction = { [weak self] key, id in self?.actOnPhoto(key, id: id) }
        comparison.keepImpact = { [weak self] id in self?.keepImpact(for: id) ?? 0 }
        comparison.restriction = { [weak self] key, id in self?.reviewRestriction(key, selection: [id]) ?? cleanupText("changed") }
        comparison.contextMenu = { [weak self] id in self?.reviewMenu(ids: [id]) }
        comparison.previewKey = { [weak self] id in
            // Use the active snapshot. Checking run.valid/historyCurrent for every
            // candidate would synchronously fetch Photos collections on the UI thread.
            guard let self, !self.stale, let run = self.run, !run.stopped,
                  (run.source.provider?.permission ?? .allowed) == .allowed,
                  let key = run.photoForReview(id)?.key, !key.version.isEmpty else { return nil }
            return key
        }
        comparison.upcoming = { [weak self] in self?.upcomingPhotos() ?? [] }
        controls()
    }

    func windowDidResize(_ notification: Notification) {
        sizeFeedbackRow()
        layoutNavigation()
        layoutReviewActions()
    }

    private func sizeFeedbackRow() {
        let insets = feedbackBar.edgeInsets
        // Measure the controls independently, including Undo when detached by NSStackView.
        let undoSize = undoButton.alignmentRect(forFrame: NSRect(origin: .zero, size: undoButton.fittingSize))
        let height = ceil(max(feedbackLabel.fittingSize.height, undoSize.height) + insets.top + insets.bottom)
        if feedbackHeight.constant != height { feedbackHeight.constant = height }
    }

    private func updateFeedbackRow() {
        feedbackRow.isHidden = focused == nil && feedbackBar.isHidden
    }

    private func layoutReviewActions() {
        let width = (window?.contentView?.bounds.width ?? 0) - 32
        for button in Array(reviewButtons.values) + [suggestedButton, staleDraftsButton, unavailableButton, retryPendingButton, removeButton, primary, pendingButton, pause, actions, sectionButton] {
            button.controlSize = width < 820 ? .small : .regular
        }
        footer.spacing = width < 820 ? 4 : 8
        // A stale scan hides unsafe commands. Keep their alignment height for this comparison.
        if (focused?.ids.count ?? 0) > 1, let button = reviewButtons["retain"] {
            footerMinimum.constant = button.alignmentRect(forFrame: NSRect(origin: .zero, size: button.fittingSize)).height
        } else {
            footerMinimum.constant = 0
        }
        let count = counts[.pending, default: 0]
        let pendingTitle = count > 0 ? L10n.f("cleanup.ui.pendingCount", "%d 张待删除", count) : cleanupText("pending")
        let compact = (focused != nil || width < 820) && pendingButton.image != nil
        pendingButton.imagePosition = compact ? .imageLeading : .noImage
        // Bordered buttons ignore contentTintColor. Keep the group action distinct
        // from the trash symbol for the selection, even in compact windows.
        if let button = reviewButtons["deleteAll"], !button.isHidden {
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .foregroundColor: button.isEnabled ? pendingTint : NSColor.disabledControlTextColor,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: button.controlSize))])
        }
        pendingButton.symbolConfiguration = compact && count > 0 ? pendingSymbol : nil
        pendingButton.title = compact ? String(count) : pendingTitle
        let pendingDetail = [pendingTitle, stale ? nil : pendingSize].compactMap { $0 }.joined(separator: " · ")
        pendingButton.toolTip = pendingDetail
        pendingButton.setAccessibilityHelp(pendingDetail)
        pendingButton.setAccessibilityLabel(pendingTitle)

        // Long translations and multiple selections can otherwise squeeze
        // the selected photo count down to a single digit.
        let buttons = footer.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        var needed = selectionCount.isHidden ? 0 : selectionCount.intrinsicContentSize.width + footer.spacing
        let compactGroup = (focused?.ids.count ?? 0) > 2 && width < 820
        for button in buttons {
            let keepsTitle = button === reviewButtons["retain"] || button === reviewButtons["later"]
            button.imagePosition = compactGroup && button.image != nil && !keepsTitle ? .imageOnly : .noImage
            needed += button.intrinsicContentSize.width + footer.spacing
        }
        for button in buttons where needed > width && button.image != nil {
            let previous = button.intrinsicContentSize.width
            button.imagePosition = .imageOnly
            needed -= previous - button.intrinsicContentSize.width
        }
        // A hint must never displace the selection count or collapse action titles.
        let hintSpacing: CGFloat = 12
        batchHint.isHidden = batchHint.stringValue.isEmpty || needed + batchHint.intrinsicContentSize.width + hintSpacing > width
        footer.setCustomSpacing(batchHint.isHidden ? footer.spacing : hintSpacing, after: selectionCount)
    }
    private func wideTopBarWidth() -> CGFloat {
        let trackW = sectionButtons.filter { CleanupSection.allCases[$0.tag].toReview }
            .reduce(CGFloat(4)) { $0 + $1.intrinsicContentSize.width + 2 }
        let keptW = keptButton?.intrinsicContentSize.width ?? 0
        let pendingW = pendingTabButton?.intrinsicContentSize.width ?? 0
        let scopeW = min(140, max(84, ceil(initial.canExpand ? scope.intrinsicContentSize.width : scopeTitle.intrinsicContentSize.width)))
        let pauseW = max(56, ceil(pause.intrinsicContentSize.width))
        let actionsW = max(68, ceil(actions.intrinsicContentSize.width))
        return 78 + scopeW + trackW + keptW + pendingW + pauseW + actionsW + 80
    }

    private func layoutNavigation() {
        let size = window?.contentView?.bounds.size ?? .zero
        let neededWide = wideTopBarWidth()
        let wideNav = focused == nil && size.width >= max(920, neededWide)
        sectionTrack.isHidden = !wideNav
        keptButton?.isHidden = !wideNav
        pendingTabButton?.isHidden = !wideNav
        topDivider.isHidden = !wideNav
        sectionButton.isHidden = wideNav
        pendingButton.isHidden = wideNav || section == .pending
        scopeTitle.isHidden = initial.canExpand || focused != nil
        scope.isHidden = !initial.canExpand || (focused != nil && size.width < 920)
        indexHint.isHidden = section == .pending || run?.source.provider == nil || run?.namespace == nil ||
            run?.indexDisabled != true || stale || !notice.stringValue.isEmpty
        // Grid actions and safety notices can otherwise squeeze the hit count
        // out of view. Keep the comparison height independent of status changes.
        let separate = focused == nil && size.width < 920
        let destination = separate ? scanRow : tools
        let statusCluster: [NSView] = [statusDot, status, detailsButton]
        if !destination.arrangedSubviews.contains(status) {
            let source = separate ? tools : scanRow
            for view in statusCluster {
                source.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for (offset, view) in statusCluster.enumerated() {
                destination.insertArrangedSubview(view, at: offset)
            }
        }
        let hasStatus = !status.stringValue.isEmpty
        scanRow.isHidden = !separate || !hasStatus
        status.isHidden = !hasStatus
        statusDot.isHidden = !hasStatus
        detailsButton.isHidden = !hasStatus || detailsRows.isEmpty || deletionInProgress
        notice.toolTip = notice.stringValue.isEmpty ? nil : notice.stringValue
        reviewSummary.isHidden = stale || reviewSummary.stringValue.isEmpty || run?.stopped == true || run?.restoring == true
        if let focused, let index = rows.firstIndex(where: { $0.id == focused.id }) {
            let compact = "\(index + 1) / \(rows.count)"
            let title = section.groupsPhotos ? L10n.f("cleanup.ui.position", "第 %1$d / %2$d 组", index + 1, rows.count) : compact
            position.stringValue = compact
            position.toolTip = title
            position.setAccessibilityLabel(title)
        }
    }

    @objc private func toggleDetailsPopover(_ sender: NSButton) {
        if detailsPopover.isShown {
            detailsPopover.close()
        } else if !detailsRows.isEmpty {
            detailsContent.update(rows: detailsRows)
            detailsPopover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        }
    }
    @objc private func chooseSection(_ sender: NSButton) {
        sectionButton.selectItem(at: sender.tag)
        changeSection()
    }

    @objc private func reviewAction(_ sender: NSButton) {
        guard let key = reviewButtons.first(where: { $0.value === sender })?.key else { return }
        if key == "clear" { selected = []; gallery.updateSelection([]); comparison.updateSelection([]); controls(); return }
        performReviewAction(key)
    }

    @objc private func queueSuggested() { performReviewAction("suggested") }
    @objc private func clearStaleDrafts() { performReviewAction("staleDrafts") }
    @objc private func removeFromAlbum() { performReviewAction("remove") }
    @objc private func retryPending() {
        guard !checking, !mutation.isBusy, !refreshingLibrary, focused == nil,
              let run, let decisions, !run.pendingReview.unavailable.isEmpty, !unavailableNames.isEmpty else { return }
        run.pendingReview.resolve(run: run, decisions: decisions)
        updateProgress(run)
        controls()
    }
    @objc private func showIndexSettings() { SettingsWindowController.shared.show(.general) }
    @objc private func undoFeedback() {
        guard !feedbackBar.isHidden, let feedbackUndoTime, feedbackUndoTime == decisions?.lastUndoTime else { return }
        undoReview()
    }

    private func actOnPhoto(_ key: String, id: String) {
        guard focused?.ids.contains(id) == true else { return }
        performReviewAction(key, targets: [id])
    }

    var helpContext: ContextHelp {
        guard window?.attachedSheet == nil, !checking, !mutation.isBusy, !refreshingLibrary else { return .commands([]) }
        var lines = [String]()
        if canUndo && !(window?.firstResponder is NSText) {
            lines.append("⌘Z   " + (run?.source.provider == nil ? L10n.t("menu.undo", "撤销") : cleanupText("undo")))
        }
        lines.append(focused == nil ? ContextHelp.closeCleanup : "Esc   " + cleanupText("back"))
        guard !(window?.firstResponder is NSControl || window?.firstResponder is NSText), let row else { return .commands(lines) }
        var commands = [String]()
        if focused == nil {
            commands.append("↩   " + cleanupText(row.ids.count > 1 ? "focus" : "view"))
            if section == .pending, window?.firstResponder === grid, actionKeys.contains("unstage") {
                commands.append("⌫   " + cleanupText("unstage"))
            }
        } else {
            if previous.isEnabled { commands.append("←   " + previousTitle) }
            if next.isEnabled { commands.append("→   " + nextTitle) }
            if row.ids.count > 2 { commands.append("↑  ↓   " + L10n.t("cleanup.compare.candidate", "对比图") + " B") }
            for side in 0...1 where row.ids.count > 1 {
                guard let id = comparison.photoID(side: side), availableActions(for: [id]).contains("keep") else { continue }
                let title = row.ids.count == 2 ? cleanupPairChoice(side: side, compact: false)
                    : (side == 0 ? "A · " : "B · ") + actionTitle("keep", ids: [id])
                commands.append("\(side + 1)   " + title)
            }
            if let id = comparison.activeID {
                let keys = availableActions(for: [id])
                for key in ["stage", "unstage"] where keys.contains(key) {
                    let side = row.ids.count < 2 ? "" : (comparison.photoID(side: 0) == id ? " (A)" : " (B)")
                    commands.append("⌫   " + cleanupText(key) + side)
                }
            }
            let keys = actionKeys
            if keys.contains("retain") { commands.append("B   " + cleanupText("retain")) }
            if keys.contains("later") { commands.append("S   " + cleanupText("later")) }
        }
        if focused == nil || row.ids.count > 1 { commands.append("␣   " + cleanupText("preview")) }
        return .commands(commands + lines)
    }

    private func handleReviewKey(_ event: NSEvent) -> Bool {
        guard let focused, let id = comparison.activeID else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch event.keyCode {
        case 125, 126: comparison.moveCandidate(by: event.keyCode == 125 ? 1 : -1)
        case 51, 117:
            if !event.isARepeat { actOnPhoto(section == .pending ? "unstage" : "stage", id: id) }
        default:
            guard let key, ["1", "2", "b", "s"].contains(key) else { return false }
            guard !event.isARepeat else { return true }
            switch key {
            case "1", "2":
                if focused.ids.count > 1, let target = comparison.photoID(side: key == "1" ? 0 : 1) {
                    actOnPhoto("keep", id: target)
                }
            case "b": performReviewAction("retain")
            case "s": performReviewAction("later")
            default: return false
            }
        }
        return true
    }

    private(set) var minimizedAt: TimeInterval = 0
    func windowDidMiniaturize(_ notification: Notification) { minimizedAt = ProcessInfo.processInfo.systemUptime }

    func present() {
        guard !detached, onClose != nil else { return }
        UtilityWindowFrame.cleanup.restore(window, on: parent?.screen)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        guard let panel = window as? CleanupPanel, panel.handleKey == nil else { return }
        panel.handleKey = { [weak self] event in
            guard let self else { return false }
            if Shortcuts.action(for: event) == .cleanup { return true }
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "z", !(self.window?.firstResponder is NSText), self.canUndo {
                self.undo()
                return true
            }
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
            if event.keyCode == 53, self.verificationTask != nil {
                self.cancelVerification()
                return true
            }
            if event.keyCode != 53, let first = self.window?.firstResponder,
               first is NSControl || first is NSText { return false }
            guard !self.checking, !self.mutation.isBusy, !self.refreshingLibrary else { return false }
            switch event.keyCode {
            case 36, 76: if self.focused == nil { self.open(self.current) }
            case 49: self.debugTogglePreview()
            case 51, 117:
                if self.focused != nil { return self.handleReviewKey(event) }
                guard self.section == .pending, self.window?.firstResponder === self.grid else { return false }
                if !event.isARepeat { self.performReviewAction("unstage") }
            case 53: if self.focused == nil { self.finish(nil) } else { self.leave() }
            case 123 where self.focused != nil: self.moveGroup(self.previous)
            case 124 where self.focused != nil: self.moveGroup(self.next)
            default: return self.handleReviewKey(event)
            }
            return true
        }
        begin(initial, opening: true)
        window?.makeFirstResponder(grid)
    }

    private func stopLoader() {
        reloadTask?.cancel()
        reloadTask = nil
        changeRetry = .none
        loader?.stop()
        loader = nil
    }

    private func loadFailed(_ message: String) {
        refreshingLibrary = false
        stale = true
        registeredScanner?.closeWindow(self, returning: nil)
        status.stringValue = message
        controls()
    }

    /// A Photos notification invalidates the displayed generation immediately.
    /// Only a fresh, unfiltered snapshot can reconnect the same comparison.
    func libraryChanged() {
        if changeRetry == .interrupted || changeRetry == .manual {
            // Only the scanner or an explicit rescan can end this wait.
            if lostLibraryAccess { invalidate() }
            return
        }
        // During startup or a manual reload there is no run to invalidate yet.
        // Let the reservation finish and check the change before publishing any rows.
        if run == nil, !stale, !detached, onClose != nil, !full,
           let provider = initial.provider, provider.permission == .allowed, !provider.hasLimitedAccess {
            deferredLibraryChange = true
            return
        }
        recoverLibrary(.notification)
    }

    private enum ChangeReason: String {
        case notification, historyExpired, deletion, deferred
    }

    private func libraryNotice(_ status: String) -> String {
        guard let deletionFailure, deletionFailure != status else { return status }
        return deletionFailure + " · " + status
    }

    func finishLibraryCheck(deleted: Bool = false, failure: String? = nil, uncertain: Bool = false) {
        // A Photos notification can arrive inside the write callback. Keep the
        // outcome separate from the status of any subsequent refresh or retry.
        if deleted || failure != nil { deletionFailure = failure }
        guard deferredLibraryChange || deleted || uncertain else { return }
        deferredLibraryChange = false
        guard !detached else { return }
        recoverLibrary(deleted ? .deletion : .deferred)
    }

    private func waitForManualRescan() {
        invalidate(message: cleanupText("changing"))
        changeRetry = .manual
    }

    private func recoverLibrary(_ reason: ChangeReason) {
        comparison.invalidatePreviews()
        undoDestinations.removeAll()
        if let provider = run?.source.provider, !provider.isAvailable {
            interruptReview(cleanupText("backgroundLibraryChanged"), interruptedRead: reason == .historyExpired)
            registeredScanner?.scheduleAvailabilityRecovery()
            return
        }
        guard !detached, let scan = run, !full,
              case let .photos(provider, assets, title, nil, false) = scan.source,
              let history = assets.cleanupReloadScope, provider.permission == .allowed,
              !history.libraryIdentifier.isEmpty,
              history.scope == "all" || history.scope.hasPrefix("all:"),
              !provider.hasLimitedAccess, let namespace = scan.namespace, namespace == scan.source.namespace,
              namespace == "photos:" + history.libraryIdentifier, !scan.pendingReview.requiresRescan,
              (!scan.stopped && !stale) || refreshingLibrary || reason != .notification || deferredLibraryChange else {
            invalidate()
            return
        }
        if checking || mutation.isBusy {
            // A modal confirmation can run the main loop. Revoke its queue now,
            // but let the in-flight write finish before acquiring a new scope.
            deferredLibraryChange = true
            invalidate(message: cleanupText("syncing"))
            return
        }
        if scan.paused {
            pausedForChange = true
            invalidate()
            return
        }
        // Coalesce bursts before fetching. A later notification after loading
        // starts invalidates that fetch and must acquire a fresh generation.
        if reloadTask != nil { return }
        // The window owns the only scanner. After a burst, keep one delayed
        // retry even if Photos never sends another notification when it settles.
        let cooldown = recoveryAttempts >= 3
        let delay: Duration
        if cooldown {
            guard let retry = registeredScanner?.changeRetryDelay(for: self) else {
                waitForManualRescan(); return
            }
            delay = retry
        } else {
            delay = .milliseconds(250)
        }
        scan.logProgress(reason.rawValue)
        if let focused, comparisonBeforeSync == nil {
            comparisonBeforeSync = focused.ids.compactMap { scan.photoForReview($0)?.key }
        }
        if selectionBeforeSync == nil { selectionBeforeSync = selected.compactMap { scan.photoForReview($0)?.key } }
        generation = UUID()
        scan.cancel()
        stopLoader()
        stale = true
        refreshingLibrary = true
        changeRetry = cooldown ? .scheduled : .none
        clearFeedback()
        notice.stringValue = libraryNotice(cleanupText(cooldown ? "retryingChanges" : "syncing"))
        if showsBackgroundProgress { status.stringValue = cleanupText("backgroundSyncing") }
        controls()
        let token = generation
        reloadTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.reloadTask = nil
            guard provider.isAvailable else { self.recoverLibrary(.historyExpired); return }
            guard provider.permission == .allowed, !provider.hasLimitedAccess,
                  provider.cleanupNamespace.map({ "photos:" + $0 }) == namespace else {
                self.invalidate(); return
            }
            if cooldown {
                guard self.registeredScanner?.changeRetryDelay(for: self) != nil else {
                    self.waitForManualRescan(); return
                }
                self.changeRetry = .none
                self.recoveryAttempts = 0
                self.notice.stringValue = self.libraryNotice(cleanupText("syncing"))
                self.controls()
            }
            self.recoveryAttempts += 1
            self.loader = (provider as? SystemPhotoLibrarySource)?.cleanupLoader()
            let reader = self.loader ?? provider
            reader.load(albumID: nil, sort: self.librarySort) { [weak self] _, fresh in
                guard let self, self.generation == token else { return }
                guard provider.isAvailable else { self.recoverLibrary(.historyExpired); return }
                guard provider.permission == .allowed, !provider.hasLimitedAccess,
                      provider.cleanupNamespace.map({ "photos:" + $0 }) == namespace else {
                    self.invalidate(); return
                }
                guard let next = fresh.cleanupHistory, !next.token.isEmpty, next.isCurrent() else {
                    self.recoverLibrary(.historyExpired); return
                }
                guard next.libraryIdentifier == history.libraryIdentifier, next.scope == history.scope else {
                    self.invalidate(); return
                }
                self.begin(.photos(provider, fresh, title, nil, false))
            }
        }
    }

    @objc func restart() {
        guard !detached, onClose != nil, !mutation.isBusy, !checking else { return }
        libraryReview?.discard()
        generation = UUID()
        managedScope = false
        backgroundSnapshot = false
        let token = generation
        run?.cancel(); run = nil
        stopLoader()
        stale = false
        pausedForChange = false
        deletionFailure = nil
        deferredLibraryChange = false
        recoveryAttempts = 0
        refreshingLibrary = false
        comparisonBeforeSync = nil
        selectionBeforeSync = nil
        counts.removeAll(); reviewGroups.removeAll()
        reviewedSections.removeAll(); pendingSize = nil
        clearFeedback(); undoDestinations.removeAll(); otherChecks.removeAll()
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

    private var applicationBackgroundScanner: CleanupBackgroundScanner? {
        guard !QuietTest.on, let scanner = (NSApp?.delegate as? AppDelegate)?.cleanupBackgroundScanner,
              scanner.isStarted else { return nil }
        return scanner
    }

    private var showsBackgroundProgress: Bool {
        managedScope && !full && registeredScanner?.requiresExclusiveIndex == true &&
            registeredScanner?.canMaintainSnapshot(for: librarySort) == true
    }

    private var backgroundFailure: String? {
        guard showsBackgroundProgress, let status = registeredScanner?.statusText,
              cleanupText("backgroundIndexUnavailable") == status else { return nil }
        return status
    }

    @objc private func backgroundSettingsChanged(_ notification: Notification) {
        if (changeRetry == .scheduled || changeRetry == .interrupted), registeredScanner?.requiresExclusiveIndex != true {
            waitForManualRescan()
            return
        }
        if changeRetry == .manual, notification.name == CleanupStorage.backgroundScanDidChange,
           registeredScanner?.changeRetryDelay(for: self) != nil {
            recoveryAttempts = 0
            recoverLibrary(.historyExpired)
            return
        }
        guard managedScope, !detached, onClose != nil else { return }
        if let run { updateProgress(run) }
        else if stale && !showsBackgroundProgress { status.stringValue = ""; controls() }
    }

    private func begin(_ source: CleanupSource, opening: Bool = false) {
        guard !detached, onClose != nil else { return }
        guard let scanner = registeredScanner ?? backgroundScanner ?? applicationBackgroundScanner else {
            begin(source, access: .independent, opening: opening)
            return
        }
        let token = generation
        let previous = openingTask
        openingGeneration = token
        if !refreshingLibrary { status.stringValue = L10n.t("cleanup.waiting", "正在检查…") }
        controls()
        // Serialize reservations for this window even if a scope change supersedes one while it drains.
        openingTask = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == token, !self.detached, self.onClose != nil else { return }
            self.registeredScanner = scanner
            await scanner.drainWindowRun(self)
            guard self.generation == token else { return }
            let locallyResumedFull = !scanner.requiresExclusiveIndex && self.libraryReview?.full == true &&
                self.libraryReview?.canResume == true
            let access = await scanner.openWindow(self, source: source, sort: self.librarySort,
                                                  full: self.full || locallyResumedFull)
            guard self.onClose != nil else {
                scanner.closeWindow(self, returning: nil)
                return
            }
            guard self.generation == token else {
                await scanner.drainWindowRun(self)
                scanner.closeWindow(self, returning: nil)
                return
            }
            self.openingTask = nil
            self.openingGeneration = nil
            self.begin(source, access: access, opening: opening)
        }
    }

    private func begin(_ source: CleanupSource, access: CleanupBackgroundScanner.WindowAccess, opening: Bool) {
        let sharedRun: CleanupRun?
        switch access {
        case .independent:
            managedScope = false
            backgroundSnapshot = false
            sharedRun = nil
        case .managed(let run, let snapshot):
            managedScope = true
            backgroundSnapshot = snapshot
            sharedRun = run
            if opening, run == nil, let backgroundFailure {
                loadFailed(backgroundFailure)
                return
            }
        case .busy:
            managedScope = false
            backgroundSnapshot = false
            loadFailed(cleanupText("backgroundWindowBusy"))
            return
        }
        if case .folder(let folder) = source {
            reviewDirectory = folder.folderURL.flatMap { RawFileSafety.FileIdentity(at: $0, directory: true) }
        }
        let namespace = source.namespace
        do {
            if decisions == nil || decisionNamespace != namespace {
                decisions = try CleanupReviewState.store(persistent: namespace != nil)
                decisionNamespace = namespace
            }
        } catch { loadFailed(error.localizedDescription); return }
        if namespace == nil { notice.stringValue = cleanupText("readOnly") }
        let canResumeLocally = !refreshingLibrary && !managedScope && registeredScanner?.requiresExclusiveIndex != true
        let resumed = canResumeLocally ? libraryReview?.take() : nil
        if resumed != nil, let libraryReview {
            full = libraryReview.full
            if libraryReview.entire && initial.canExpand { scope.selectItem(at: 1) }
        }
        let maintainSnapshot = registeredScanner?.canMaintainSnapshot(for: librarySort) ?? true
        let index = libraryReview?.index ?? registeredScanner?.index
        let scanSource: CleanupSource
        if managedScope, sharedRun == nil, case let .photos(provider, assets, title, nil, false) = source,
           provider is SystemPhotoLibrarySource {
            // A managed run may outlive the viewer that supplied its snapshot.
            scanSource = .photos(SystemPhotoLibrarySource.backgroundCleanup(), assets, title, nil, false)
        } else {
            scanSource = source
        }
        let scan = sharedRun ?? resumed ?? CleanupRun(scanSource, full: full, index: index,
                                                      maintainSnapshot: maintainSnapshot)
        if let resumed { resumedCounts = (resumed.completed, resumed.reused, resumed.analyzed, resumed.restored) }
        else { resumedCounts = (0, 0, 0, 0) }
        run = scan
        scan.setBackground(false)
        registeredScanner?.attachWindowRun(scan, owner: self)
        if deferredLibraryChange {
            deferredLibraryChange = false
            recoverLibrary(.deferred)
            return
        }
        if !full, case let .photos(_, assets, _, nil, false) = scan.source,
           assets.cleanupHistory == nil, assets.cleanupReloadScope != nil {
            recoverLibrary(.historyExpired)
            return
        }
        scan.update = { [weak self, weak scan] batch in
            guard let self, let scan, self.run === scan, !self.detached, self.onClose != nil else { return }
            if scan.pendingReview.requiresRescan {
                self.invalidate(message: cleanupText("queueChanged"))
                return
            }
            if scan.source.provider?.isAvailable == false {
                self.recoverLibrary(.historyExpired)
                return
            }
            if scan.source.namespace != scan.namespace || scan.source.provider.map({ $0.permission != .allowed }) == true {
                self.invalidate()
                return
            }
            if !scan.historyCurrent {
                self.recoverLibrary(.historyExpired)
                return
            }
            if scan.finished { self.registeredScanner?.reviewFinished(scan, owner: self) }
            if scan.finished || (batch && scan.enumerating && scan.completed >= CleanupScanSession.batchSize) { self.recoveryAttempts = 0 }
            if self.refreshingLibrary {
                // A full walk may take minutes. Publish the new scope in batches
                // without ever enabling the old rows against the replacement run.
                if !scan.finished {
                    self.updateProgress(scan)
                    guard scan.enumerating else { return }
                    self.comparisonBeforeSync = nil
                    self.selectionBeforeSync = nil
                    self.focused = nil; self.current = nil; self.rows = []
                    self.otherChecks.removeAll()
                    self.reviewedSections.removeAll()
                    self.comparison.clear(); self.gallery.clear()
                    self.window?.makeFirstResponder(self.grid)
                }
                self.selected = Set((self.selectionBeforeSync ?? []).compactMap { key in
                    scan.photos[key.id]?.key == key ? key.id : nil
                })
                if self.focused != nil, self.selected.count != self.selectionBeforeSync?.count { self.comparisonBeforeSync = [] }
                self.selectionBeforeSync = nil
                self.refreshingLibrary = false
                self.stale = false
                self.notice.stringValue = self.deletionFailure ?? ""
                self.updateProgress(scan)
                self.refresh()
                return
            }
            self.updateProgress(scan)
            if batch {
                self.refresh(published: true)
            }
        }
        if sharedRun != nil || resumed != nil {
            scan.update?(true)
        } else {
            status.stringValue = showsBackgroundProgress ? cleanupText("backgroundSyncing") : L10n.t("cleanup.waiting", "正在检查…")
            if !refreshingLibrary { refresh() }
            scan.start(rechecking: refreshingLibrary)
        }
        if let decisions, !scan.stopped { scan.pendingReview.resolve(run: scan, decisions: decisions) }
    }

    func beginVerification(_ task: Task<Void, Never>, total: Int) {
        deletionInProgress = true
        verificationTask = task
        progress.stopAnimation(nil)
        progress.isIndeterminate = false
        progress.isHidden = false
        progress.maxValue = Double(total)
        verificationProgress(0)
        updatePauseButton(idle: false)
        layoutNavigation()
    }

    func verificationProgress(_ count: Int) {
        let total = Int(progress.maxValue)
        guard let verificationTask, !verificationTask.isCancelled,
              count == 0 || count == total || ContinuousClock.now >= nextProgressUpdate else { return }
        nextProgressUpdate = .now.advanced(by: .milliseconds(200))
        progress.doubleValue = Double(count)
        status.stringValue = L10n.f("cleanup.ui.deletionVerifying", "正在核对待删除照片 %1$d / %2$d", count, total)
        status.toolTip = status.stringValue
        status.setAccessibilityHelp(status.stringValue)
    }

    private func cancelVerification() {
        verificationTask?.cancel()
        pause.isEnabled = false
    }

    func submittingDeletion() {
        deletionInProgress = true
        verificationTask = nil
        updatePauseButton(idle: false)
        progress.isHidden = true
        status.stringValue = cleanupText("deletionWaiting")
        status.toolTip = status.stringValue
        status.setAccessibilityHelp(status.stringValue)
        layoutNavigation()
    }

    func endDeletionProgress() {
        guard deletionInProgress else { return }
        verificationTask = nil
        deletionInProgress = false
        if let run { updateProgress(run) } else { progress.isHidden = true }
        updatePauseButton(idle: false)
    }

    func removeConfirmedRows(_ ids: Set<String>) {
        guard section == .pending else { return }
        rows.removeAll { ids.contains($0.id) }
        selected.subtract(ids)
        counts[.pending] = rows.count
        pendingSize = nil
        if let run, let decisions { showGrid(run, decisions) }
    }

    func updateProgress(_ scan: CleanupRun) {
        guard !deletionInProgress else { return }
        let count = scan.completed
        let sync = scan.syncProgress
        let indeterminate = sync?.total == 0
        if progress.isIndeterminate != indeterminate {
            progress.stopAnimation(nil)
            progress.isIndeterminate = indeterminate
        }
        if indeterminate {
            if scan.paused { progress.stopAnimation(nil) } else { progress.startAnimation(nil) }
        } else {
            progress.maxValue = Double(max(1, sync?.total ?? scan.total))
            progress.doubleValue = Double(sync?.completed ?? count)
        }
        if progress.isHidden != isScanFinished {
            progress.isHidden = isScanFinished
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        var parts = [String]()
        if section == .pending, !stale, !scan.stopped {
            if !scan.finished, !CleanupPendingReview.fullLibrary(scan), !scan.pendingReview.order.isEmpty || !rows.isEmpty {
                parts.append(cleanupText("waitForScan"))
            } else if scan.pendingReview.isChecking {
                parts.append(cleanupText("pendingChecking"))
            } else if !obsoleteDrafts.isEmpty {
                parts.append(actionTitle("staleDrafts", ids: []))
            } else if let failure = pendingReadFailure(unavailableNames) {
                parts.append(failure)
            } else if !scan.finished, !scan.pendingReview.order.isEmpty, let decisions, CleanupPendingReview.fullLibrary(scan) {
                let ids = Set(scan.pendingReview.order)
                parts.append(scan.pendingReview.ready(ids: ids, run: scan, decisions: decisions)
                    ? L10n.f("cleanup.ui.pendingVerified", "已核对 %d 张待删除照片", ids.count)
                    : cleanupText("pendingBlocked"))
            }
        }
        if scan.stopped && refreshingLibrary {
            parts.append(showsBackgroundProgress ? cleanupText("backgroundSyncing") :
                L10n.f("cleanup.scanning", "正在检查 %d / %d", count, scan.total))
        } else if let sync {
            if scan.paused { parts.append(cleanupText("paused")) }
            parts.append(sync.text)
        } else if scan.stopped || (scan.paused && !scan.finished) {
            parts.append(cleanupText(scan.stopped ? "stopped" : "paused") + " \(count) / \(scan.total)")
        } else if showsBackgroundProgress, scan.finished, scan.refreshedCount == 0,
                  backgroundSnapshot || scan.snapshotPersisted {
            parts.append(cleanupText("backgroundSnapshot"))
        } else if let changes = scan.refreshedCount {
            if scan.finished && !scan.snapshotPersisted {
                parts.append(L10n.f("cleanup.scanned", "已检查 %d 张，用时 %d 秒", count, scan.elapsedSeconds))
            } else if scan.finished {
                parts.append(L10n.f("cleanup.ui.synced", "已同步 %d 项变更", changes))
            } else if showsBackgroundProgress {
                parts.append(L10n.f("cleanup.ui.backgroundSyncingCount", "正在同步 %d 项变更", changes))
            } else { parts.append(cleanupText("syncing")) }
        } else if showsBackgroundProgress, !scan.finished, !scan.enumerating {
            parts.append(cleanupText("backgroundSyncing"))
        } else if scan.finished {
            parts.append(L10n.f("cleanup.scanned", "已检查 %d 张，用时 %d 秒", count, scan.elapsedSeconds))
        } else {
            if showsBackgroundProgress { parts.append(cleanupText("backgroundBuilding")) }
            else if scan.rebuilding { parts.append(cleanupText("checkAgain")) }
            parts.append(L10n.f("cleanup.scanning", "正在检查 %d / %d", count, scan.total))
        }
        // A rejected preview publishes zero progress before the fallback walk.
        // An ordinary resumed enumeration still owns its completed prefix.
        if count < resumedCounts.completed || (scan.enumerating && count == 0) { resumedCounts = (0, 0, 0, 0) }
        let reused = max(0, scan.reused - resumedCounts.reused)
        let restored = max(0, scan.restored - resumedCounts.restored)
        let analyzed = max(0, scan.analyzed - resumedCounts.analyzed)
        if reused > 0 { parts.append(L10n.f("cleanup.ui.reused", "已复用 %d 张", reused)) }
        if resumedCounts.completed > 0 { parts.append(L10n.f("cleanup.ui.resumed", "从第 %d 张续扫", resumedCounts.completed)) }
        let metrics = L10n.f("cleanup.ui.progress", "已核对原件 %d · 跳过视频 %d · 不可用 %d", scan.verified, scan.session.skippedVideos, scan.unavailable)
        var detailParts = parts
        if sync != nil, let changes = scan.refreshedCount, changes > 0 {
            detailParts.append(L10n.f("cleanup.ui.backgroundSyncingCount", "正在同步 %d 项变更", changes))
        }
        if restored > 0 { detailParts.append(L10n.f("cleanup.ui.restored", "已从快照恢复 %d 张", restored)) }
        if analyzed > 0 { detailParts.append(L10n.f("cleanup.ui.analyzed", "新分析 %d 张", analyzed)) }
        detailParts.append(metrics)
        let summaryText = parts.joined(separator: " · ")
        status.stringValue = summaryText
        status.toolTip = detailParts.joined(separator: " · ") + "\n" + cleanupText("unverified") + " \(count - scan.verified)"
        status.setAccessibilityHelp(status.toolTip)
        statusDot.state = scan.finished ? .done : (scan.paused || scan.stopped ? .paused : .active)
        var telemetry: [(String, String)] = []
        if let changes = scan.refreshedCount, changes > 0 {
            telemetry.append((L10n.f("cleanup.ui.backgroundSyncingCount", "正在同步 %d 项变更", changes), ""))
        }
        if restored > 0 { telemetry.append((L10n.f("cleanup.ui.restored", "已从快照恢复 %d 张", restored), "")) }
        if reused > 0 { telemetry.append((L10n.f("cleanup.ui.reused", "已复用 %d 张", reused), "")) }
        if analyzed > 0 { telemetry.append((L10n.f("cleanup.ui.analyzed", "新分析 %d 张", analyzed), "")) }
        for chunk in metrics.components(separatedBy: " · ") where !chunk.isEmpty { telemetry.append((chunk, "")) }
        telemetry.append((cleanupText("unverified"), "\(max(0, count - scan.verified))"))
        detailsRows = telemetry
        if detailsPopover.isShown { detailsContent.update(rows: telemetry) }
        if scan.indexFailed && !stale && notice.stringValue.isEmpty { notice.stringValue = L10n.t("set.cleanupIndex.failed", "") }
        scope.selectedItem?.title = "\(scan.source.title) (\(scan.total))"
        scopeTitle.stringValue = scope.title
        scopeTitle.toolTip = scope.title
        layoutNavigation()
    }

    @objc private func decisionsChanged(_ notification: Notification) {
        guard notification.object as? CleanupDecisions === decisions else { return }
        if let run, let decisions { run.pendingReview.resolve(run: run, decisions: decisions) }
        if section == .pending, let run { updateProgress(run) }
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.refreshQueued else { return }
            self.refresh()
        }
    }

    @objc private func togglePause() {
        if verificationTask != nil { cancelVerification(); return }
        guard !checking, !mutation.isBusy else { return }
        guard !pausedForChange, !stale, let run, !isScanFinished else { restart(); return }
        run.paused.toggle()
        updateProgress(run)
        controls()
    }
    @objc private func changeSection() {
        guard CleanupSection.allCases.indices.contains(sectionButton.indexOfSelectedItem) else { return }
        sectionChosen = true
        undoDestinations.removeAll()
        otherChecks.removeAll()
        clearUpdateNotice()
        section = CleanupSection.allCases[sectionButton.indexOfSelectedItem]
        current = nil; selected = []; focused = nil; comparison.clear()
        if let run { updateProgress(run) }
        refresh()
    }
    private func refreshSections(_ run: CleanupRun, _ decisions: CleanupDecisions) -> [CleanupRow] {
        refreshQueued = false
        let sections = Dictionary(uniqueKeysWithValues: CleanupSection.allCases.map { category in
            (category, CleanupReviewState.rows(category, run: run, decisions: decisions))
        })
        counts = sections.mapValues(\.count)
        pendingSize = nil
        if run.source.provider == nil, !stale, let pending = sections[.pending], !pending.isEmpty, obsoleteDrafts.isEmpty {
            let keys = Set(pending.compactMap { run.photos[$0.id]?.key })
            if keys.count == pending.count, let bytes = CleanupReviewState.pendingBytes(for: keys, run: run, decisions: decisions) {
                pendingSize = L10n.f("cleanup.ui.pendingSize", "待删除文件约 %@", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
        }
        reviewGroups = [CleanupSection.duplicate, .visual, .similar].flatMap { (sections[$0] ?? []).map { Set($0.ids) } }
        if !sectionChosen && (run.finished || run.restoring) && counts[section] == 0,
           let first = [CleanupSection.duplicate, .visual, .similar, .quality, .pending, .kept].first(where: { counts[$0, default: 0] > 0 }) {
            section = first
        }
        if run.finished { sectionChosen = true }
        if let index = CleanupSection.allCases.firstIndex(of: section) { sectionButton.selectItem(at: index) }
        return sections[section] ?? []
    }

    private func updateReviewSummary() {
        var parts = [String]()
        if section.groupsPhotos && !rows.isEmpty {
            parts.append(L10n.f("cleanup.ui.remaining", "还需对比 %d 组", rows.count))
        } else if section == .quality, !rows.isEmpty {
            parts.append(section.title + " · " + L10n.f("cleanup.detail.count", "%d 张", rows.count))
        }
        if focused == nil, let run, !stale, !run.stopped, let pendingSize { parts.append(pendingSize) }
        reviewSummary.stringValue = parts.joined(separator: " · ")
        reviewSummary.toolTip = reviewSummary.stringValue
        reviewSummary.setAccessibilityLabel(reviewSummary.stringValue)
    }

    private func clearUpdateNotice() {
        if !stale && notice.stringValue.hasPrefix(cleanupText("updates")) { notice.stringValue = "" }
    }

    func refresh(published: Bool = false) {
        guard !refreshingLibrary, let run, let decisions else { return }
        if run.source.provider != nil && (run.source.namespace != run.namespace || run.source.provider?.permission != .allowed) {
            invalidate()
            return
        }
        let updated = refreshSections(run, decisions)
        if let focused {
            if comparisonBeforeSync != nil || (run.refreshedCount != nil && run.finished) {
                rows = updated
                let keys = focused.ids.compactMap { run.photoForReview($0)?.key }
                let unchanged = keys.count == focused.ids.count && (comparisonBeforeSync == nil || comparisonBeforeSync == keys)
                comparisonBeforeSync = nil
                guard unchanged, let same = updated.first(where: { $0.id == focused.id && Set($0.ids) == Set(focused.ids) }) else {
                    self.focused = nil
                    selected.removeAll()
                    comparison.clear()
                    notice.stringValue = libraryNotice(cleanupText("updates"))
                    showGrid(run, decisions)
                    return
                }
                var pinned = same
                pinned.ids = focused.ids
                self.focused = pinned
                comparison.updateSelection(selected)
            }
            // Keep the current comparison stable as more scan batches arrive.
            if published, comparisonBeforeSync == nil, notice.stringValue.isEmpty || notice.stringValue.hasPrefix(cleanupText("updates")) {
                let more = updated.count - rows.count
                notice.stringValue = cleanupText("updates") + (more > 0 && section.groupsPhotos ? " (+\(more))" : "")
            }
            comparison.refreshItems(comparisonItems(self.focused ?? focused, run: run))
            controls()
        } else {
            rows = updated
            showGrid(run, decisions)
        }
    }

    private func suggestionReason(for photo: CleanupPhoto, in row: CleanupRow) -> String? {
        if decisions?.isProtected(photo.key) == true { return cleanupText("keptHint") }
        guard row.keeper == photo.id else { return nil }
        if section == .duplicate { return cleanupText("firstCopy") }
        guard let run else { return nil }
        return row.keeperExplanation(photos: run.photos)
    }

    private func showGrid(_ run: CleanupRun, _ decisions: CleanupDecisions) {
        if !rows.contains(where: { $0.id == current }) {
            current = rows.first?.id
        }
        for (id, key) in otherChecks where run.photoForReview(id)?.key == key { selected.insert(id) }
        otherChecks.removeAll()
        selected.formIntersection(rows.flatMap(\.ids))
        gallery.show(rows.enumerated().map { index, row in
            let title = row.ids.count > 1 ? "\(row.title)  ·  \(index + 1) / \(rows.count)  ·  " + L10n.f("cleanup.detail.count", "%d 张", row.ids.count) : row.title
            return CleanupGridGroup(id: row.id, title: title, items: row.ids.compactMap { id in
                guard let photo = run.photoForReview(id) else { return nil }
                return CleanupGridItem(id: id, title: row.pendingPrefix + photo.name, detail: photo.detail,
                                       kept: decisions.isProtected(photo.key), staged: decisions.isStaged(photo.key), suggested: row.keeper == id,
                                       suggestionReason: suggestionReason(for: photo, in: row))
            })
        }, selected: selected, flat: section.flat, image: reader())
        controls()
    }

    func relatedGroupCount(for ids: Set<String>) -> Int {
        reviewGroups.reduce(0) { $0 + ($1.isDisjoint(with: ids) ? 0 : 1) }
    }

    private func upcomingPhotos() -> [String] {
        guard let focused, let index = rows.firstIndex(where: { $0.id == focused.id }) else { return [] }
        return rows.dropFirst(index + 1).prefix(3).flatMap { $0.ids.prefix(2) }
    }

    private func reader() -> @MainActor (String, Int) async -> CGImage? {
        // A surviving comparison and its thumbnail strip retain this closure
        // across runs. Resolve each new request against the active snapshot.
        { [weak self] id, size in
            guard let self, !self.refreshingLibrary, let run = self.run,
                  (run.source.provider?.permission ?? .allowed) == .allowed else { return nil }
            return await run.photoForReview(id)?.image(size, provider: run.source.provider)
        }
    }

    func previewPending(_ key: CleanupKey, in scan: CleanupRun) {
        guard run === scan, !stale, scan.valid, scan.historyCurrent, section == .pending,
              scan.photoForReview(key.id)?.key == key, decisions?.isStaged(key) == true,
              rows.contains(where: { $0.id == key.id }) else {
            notice.stringValue = cleanupText("changed")
            return
        }
        open(key.id, preferred: key.id)
    }

    private func open(_ id: String?, preferred: String? = nil, single: Bool = false) {
        guard !refreshingLibrary, let run, let row = rows.first(where: { $0.id == id }) else { return }
        sectionChosen = true
        // Only this group's checks can drive its actions. Keep other versions for the grid.
        let members = Set(row.ids)
        for id in selected.subtracting(members) { otherChecks[id] = run.photoForReview(id)?.key }
        selected.formIntersection(members)
        for id in members {
            if let key = otherChecks.removeValue(forKey: id), run.photoForReview(id)?.key == key { selected.insert(id) }
        }
        focused = row; current = id
        usesPairActions = row.ids.count == 2 && section.groupsPhotos
        comparison.show(comparisonItems(row, run: run), selected: selected, preferred: preferred, single: single,
                        preferSplit: section != .similar, image: reader())
        controls()
        window?.contentView?.layoutSubtreeIfNeeded()
        guard self.run === run, focused?.id == row.id, focused?.ids == row.ids else { return }
        comparison.focusActiveImage()
    }

    private func comparisonItems(_ row: CleanupRow, run: CleanupRun) -> [CleanupComparisonItem] {
        row.ids.compactMap { id in
            guard let photo = run.photoForReview(id) else { return nil }
            return CleanupComparisonItem(id: id, title: row.pendingPrefix + photo.name, detail: photo.detail,
                crop: id == row.ids.first ? nil : row.crop, sourceLongEdge: max(photo.pixels.width, photo.pixels.height),
                kept: decisions?.isProtected(photo.key) == true, staged: decisions?.isStaged(photo.key) == true, suggested: row.keeper == id,
                suggestionReason: suggestionReason(for: photo, in: row))
        }
    }

    func continueReview(after action: String, undoTime: TimeInterval? = nil) {
        guard let run, let decisions else { return }
        clearUpdateNotice()
        if section.groupsPhotos && ["keep", "stage", "retain", "suggested"].contains(action) {
            reviewedSections.insert(section)
        }
        let old = focused
        let index = rows.firstIndex { $0.id == old?.id } ?? 0
        let previousIDs = Set(rows.map(\.id))
        let priorIDs = rows.prefix(index).map(\.id)
        let nextIDs = rows.dropFirst(index + 1).map(\.id)
        // Other windows may invalidate individual undo entries. Follow the actual receipt.
        let destination = undoTime.flatMap { undoDestinations.removeValue(forKey: $0) }
        if action != "undo", let old, let time = decisions.lastUndoTime {
            undoDestinations[time] = (old.id, comparison.activeID)
        }
        selected = []
        rows = refreshSections(run, decisions)
        if let destination, !stale, let restored = rows.first(where: { $0.id == destination.group }),
           old?.id != restored.id || old?.ids != restored.ids || comparison.activeID != destination.active {
            open(restored.id, preferred: destination.active)
            return
        }
        guard let old else { showGrid(run, decisions); return }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let target: CleanupRow?
        if let same = byID[old.id], action == "undo" || same.ids != old.ids {
            target = same
        } else if action == "stage" || action == "retain",
                  let remainder = rows.first(where: { Set($0.ids).intersection(old.ids).count >= 2 }) {
            target = remainder
        } else {
            let predecessor = priorIDs.reversed().first { byID[$0] != nil }
            let anchor = predecessor.flatMap { id in rows.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
            target = nextIDs.lazy.compactMap { byID[$0] }.first
                ?? rows.dropFirst(anchor).first { !previousIDs.contains($0.id) }
        }
        guard let target else {
            focused = nil
            comparison.clear()
            showGrid(run, decisions)
            window?.makeFirstResponder(grid)
            return
        }
        if old.ids == target.ids {
            focused = target; current = target.id
            comparison.refreshItems(comparisonItems(target, run: run))
            comparison.updateSelection(selected)
            controls()
        } else { open(target.id) }
    }

    func feedback(_ message: String, undoable: Bool = false) {
        guard !stale else { return }
        feedbackLabel.stringValue = message
        feedbackLabel.toolTip = message
        feedbackUndoTime = undoable ? decisions?.lastUndoTime : nil
        undoButton.isHidden = feedbackUndoTime == nil
        feedbackBar.show()
    }
    private func clearFeedback() {
        feedbackUndoTime = nil
        feedbackBar.dismiss()
    }
    @objc func leave() {
        undoDestinations.removeAll()
        comparison.clear(); focused = nil
        clearUpdateNotice()
        refresh()
        if let current { gallery.focus(group: current) }
        window?.makeFirstResponder(grid)
    }
    func skipCurrentComparison() {
        guard let current, let index = rows.firstIndex(where: { $0.id == current }) else { return }
        if index + 1 < rows.count { open(rows[index + 1].id) }
        else { leave() }
    }

    @objc private func moveGroup(_ sender: NSButton) {
        guard let index = rows.firstIndex(where: { $0.id == current }) else { return }
        let target = index + (sender === previous ? -1 : 1)
        if rows.indices.contains(target) { open(rows[target].id) }
    }
    @objc private func primaryAction() {
        if section == .pending { applyDeletion(albumOnly: false) }
        else { open(current) }
    }

    // Explain the photos that would enter the queue. For Keep this is the other side of a pair.
    func reviewRestriction(_ key: String, selection: Set<String>) -> String {
        if refreshingLibrary || run?.restoring == true { return cleanupText("syncing") }
        guard !stale, let run, let decisions else { return cleanupText("changed") }
        if checking || mutation.isBusy { return L10n.t("cleanup.waiting", "正在检查…") }
        if run.stopped { return cleanupText("stopped") + " · " + cleanupText("retry") }
        if run.namespace == nil { return cleanupText("readOnly") }
        if !decisions.canDelete { return cleanupText("error") }
        let targets = key == "keep" ? Set(row?.ids ?? []).subtracting(selection) : selection
        if targets.isEmpty { return cleanupText("keepRest") }
        if key == "deleteAll" {
            if !run.historyCurrent { return cleanupText("changed") }
            let counts = Self.stagingCounts(for: targets, run: run, decisions: decisions).excluded
            let reasons = ["unverified", "pending", "protectedCompanion"].compactMap { reason in
                counts[reason].map { "\(cleanupText(reason)) (\($0))" }
            }
            if !reasons.isEmpty { return reasons.joined(separator: " · ") }
        }
        guard targets.count == 1, let id = targets.first, let photo = run.photoForReview(id) else { return cleanupText("protected") }
        var reasons = [photo.name]
        if decisions.isProtected(photo.key) { reasons.append(cleanupText("kept")) }
        if decisions.isStaged(photo.key) { reasons.append(cleanupText("pending")) }
        if run.missing.contains(id) || photo.key.version.isEmpty { reasons.append(cleanupText("unverified")) }
        guard reasons.count > 1 else { return cleanupText("protected") }
        let hint = decisions.isProtected(photo.key) ? "\n" + cleanupText("keptHint") : ""
        return reasons.joined(separator: " · ") + hint
    }

    var pendingScope: String {
        L10n.f("cleanup.ui.pendingScope", "已勾选 %1$d / %2$d，操作范围为全部 %2$d 张", selected.count, rows.count)
    }

    private var partialPendingSelection: Bool {
        section == .pending && focused == nil && !selected.isEmpty && selected.count < rows.count
    }

    private func updateReviewActions(_ keys: [String], idle: Bool) {
        let inGroup = focused != nil
        let multi = (focused?.ids.count ?? 0) > 2
        let reviewing = section.toReview
        var visible = Set<String>()
        if inGroup {
            if reviewing { visible = ["later", "retain"] }
            if section.groupsPhotos { visible.insert("deleteAll") }
            if multi && selected.count > 1 { visible.formUnion(["keep", "stage"]) }
            if let focused {
                var slots = Set<String>()
                if reviewing { slots = focused.ids.count > 1 ? ["keep", "stage"] : ["stage"] }
                comparison.updateActions(idle && !stale ? cardActions(for: focused) : [:], reserving: slots, pair: usesPairActions)
            }
        } else if !selected.isEmpty {
            visible = ["clear", "stage", "unstage"]
        }
        selectionCount.isHidden = selected.isEmpty || (inGroup && !multi)
        let bytes = selected.compactMap { run?.photos[$0]?.file?.bytes }
        if partialPendingSelection {
            selectionCount.stringValue = pendingScope
        } else if bytes.count == selected.count && !selected.isEmpty {
            let size = ByteCountFormatter.string(fromByteCount: bytes.reduce(0, +), countStyle: .file)
            selectionCount.stringValue = L10n.f("cleanup.selected", "已选 %d 张 · %@", selected.count, size)
        } else { selectionCount.stringValue = L10n.f("msg.picked", "已选 %d 张", selected.count) }
        let suggestBatch = multi && idle && selected.count == 1 && keys.contains("keep")
        let keptPair = reviewing && focused?.ids.count == 2 && focused?.ids.contains { id in
            guard let photo = run?.photos[id] else { return false }
            return decisions?.isProtected(photo.key) == true
        } == true
        batchHint.stringValue = keptPair ? cleanupText("keptHint") : suggestBatch ? cleanupText("batchHint") : ""
        selectionCount.toolTip = [selectionCount.stringValue, batchHint.stringValue, cleanupText("selectionHint")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let shortcuts = ["retain": "B", "later": "S", "unstage": "⌫"]
        for (key, button) in reviewButtons {
            let available = key == "clear" || keys.contains(key)
            let reserved = reviewing && (key == "stage" || key == "keep" || key == "deleteAll")
            button.isHidden = !visible.contains(key) || (!available && !reserved)
            guard !button.isHidden else { continue }
            let title = key == "clear" ? L10n.t("cleanup.selectNone", "全不选") : available ? actionTitle(key, ids: selected) : cleanupText(key)
            button.title = title
            let help: String?
            if reserved && (!available || !idle) {
                help = reviewRestriction(key, selection: key == "deleteAll" ? Set(focused?.ids ?? []) : selected)
            } else if ["retain", "deleteAll"].contains(key) {
                help = cleanupText(key + "Hint")
            } else { help = nil }
            button.toolTip = cleanupToolTip(help.map { title + "\n" + $0 } ?? title, shortcut: available && idle ? shortcuts[key] : nil)
            button.setAccessibilityHelp(help)
            button.setAccessibilityLabel(title)
            button.isEnabled = idle && available
        }
        footer.isHidden = (focused?.ids.count ?? 0) < 2 && selectionCount.isHidden && reviewButtons.values.allSatisfy(\.isHidden)
        layoutReviewActions()
    }

    var unavailableNames: [String] {
        guard section == .pending, !stale, let run, !run.pendingReview.isChecking,
              !run.pendingReview.unavailable.isEmpty || (run.finished && !run.missing.isEmpty),
              CleanupPendingReview.fullLibrary(run) else { return [] }
        return rows.compactMap { row in
            guard let photo = run.photoForReview(row.id), decisions?.isStaged(photo.key) == true,
                  run.pendingReview.unavailable.contains(photo.key) || (run.finished && run.missing.contains(row.id)) else { return nil }
            return row.pendingPrefix + photo.name
        }
    }

    private func pendingReadFailure(_ names: [String]) -> String? {
        guard let name = names.first else { return nil }
        if names.count == 1 { return L10n.f("cleanup.ui.pendingUnavailable", "无法核对 %@。请检查原件是否已下载。", name) }
        return cleanupText("downloadOriginals")
    }

    private var pendingRestriction: String? {
        guard let run else { return stale ? cleanupText("retry") : L10n.t("cleanup.waiting", "正在检查…") }
        if run.namespace == nil { return L10n.t("photoLibrary.review.readOnly", "只读复查，不会修改、移动或删除照片") }
        return run.stopped || stale ? cleanupText("retry") : nil
    }

    private var emptyText: String {
        if stale { return notice.stringValue }
        if run?.stopped == true { return cleanupText("stopped") }
        switch section {
        case .pending:
            if let pendingRestriction { return pendingRestriction }
            if run?.pendingReview.isChecking == true { return cleanupText("pendingChecking") }
            if !obsoleteDrafts.isEmpty { return actionTitle("staleDrafts", ids: []) }
            return L10n.f("cleanup.ui.emptyPending", "暂无待删除照片。勾选照片后，点「%@」。", cleanupText("stage"))
        case .kept: return cleanupText("empty")
        default:
            if run?.paused == true && !isScanFinished { return cleanupText("paused") }
            if reviewedSections.contains(section), run?.namespace != nil, run?.missing.isEmpty == true,
               decisions?.canDelete == true, run?.restoring != true {
                return cleanupText(isScanFinished ? "reviewedAll" : "caughtUp")
            }
            return isScanFinished || stale ? cleanupText("empty") : L10n.t("cleanup.waiting", "正在检查…")
        }
    }

    private func updatePauseButton(idle: Bool) {
        let verifying = verificationTask != nil
        pause.identifier = verifying ? .init("cleanup.cancelVerification") : nil
        pause.title = cleanupText(verifying ? "cancelVerification" : pausedForChange ? "resume" : isScanFinished || stale ? "retry" : run?.paused == true ? "resume" : "pause")
        pause.setAccessibilityLabel(pause.title)
        pause.toolTip = pause.title
        pause.isEnabled = verifying ? verificationTask?.isCancelled == false : changeRetry == .scheduled || (idle && (run != nil || stale))
    }

    func controls() {
        updateReviewSummary()
        layoutNavigation()
        let idle = !checking && !mutation.isBusy && !refreshingLibrary && !waitingForWindowAccess
        gridIcon.button.isEnabled = idle
        let keys = actionKeys
        pendingButton.isEnabled = idle
        for button in sectionButtons {
            let category = CleanupSection.allCases[button.tag]
            let total = counts[category, default: 0]
            let awaiting = total == 0 && category.toReview && (run?.finished != true || stale)
            button.update(current: section == category, count: total, awaiting: awaiting)
            if category == .pending, !stale, let pendingSize {
                button.toolTip = [button.toolTip, pendingSize].compactMap { $0 }.joined(separator: " · ")
                button.setAccessibilityHelp(pendingSize)
            } else { button.setAccessibilityHelp(nil) }
            button.isEnabled = idle
            sectionButton.item(at: button.tag)?.title = "\(category.title) (\(awaiting ? "—" : String(total)))"
        }
        let inGroup = focused != nil
        gallery.isHidden = inGroup
        if inGroup && comparison.isHidden { sizeFeedbackRow() }
        updateFeedbackRow()
        comparison.isHidden = !inGroup
        for view in [gridIcon.box, previousIcon.box, position, nextIcon.box] as [NSView] { view.isHidden = !inGroup }
        if let focused, let index = rows.firstIndex(where: { $0.id == focused.id }) {
            for (button, title, key) in [(previous, previousTitle, "←"), (next, nextTitle, "→")] {
                button.toolTip = cleanupToolTip(title, shortcut: key)
                button.setAccessibilityLabel(title)
            }
            previous.isEnabled = idle && index > 0
            next.isEnabled = idle && index + 1 < rows.count
        }
        updateReviewActions(keys, idle: idle)
        empty.isHidden = !rows.isEmpty || inGroup
        empty.stringValue = emptyText
        if let run, run.stopped { updateProgress(run) }
        updatePauseButton(idle: idle)
        scope.isEnabled = idle && initial.canExpand
        sectionButton.isEnabled = idle
        primary.isHidden = inGroup
        let single = section.flat || row?.ids.count == 1
        let action = section == .pending ? actionTitle(initial.provider == nil ? "trash" : "delete", ids: []) : cleanupText(single ? "view" : "review")
        let title = partialPendingSelection ? L10n.f("cleanup.ui.reviewAll", "审核全部 %d 张…", rows.count) : action
        let description = partialPendingSelection ? [title, action, pendingScope].joined(separator: " · ") : action
        primary.toolTip = cleanupToolTip(description, shortcut: section == .pending ? nil : "↩")
        primary.setAccessibilityLabel(description)
        primary.isEnabled = idle && !rows.isEmpty && (section != .pending || canDelete)
        let names = unavailableNames
        let failure = pendingReadFailure(names)
        unavailableButton.isHidden = inGroup || names.isEmpty
        unavailableButton.isEnabled = idle && !names.isEmpty
        unavailableButton.title = L10n.f("cleanup.ui.unavailableCount", "无法核对 (%d)", names.count) + "…"
        unavailableButton.setAccessibilityLabel(unavailableButton.title)
        unavailableButton.toolTip = failure
        retryPendingButton.isHidden = inGroup || failure == nil || run?.pendingReview.unavailable.isEmpty != false
        retryPendingButton.isEnabled = idle && !retryPendingButton.isHidden
        retryPendingButton.toolTip = failure
        if section == .pending && idle && !primary.isEnabled {
            if let pendingRestriction { primary.toolTip = pendingRestriction }
            else if let failure { primary.toolTip = failure }
            else if let run, !run.finished && !CleanupPendingReview.fullLibrary(run) { primary.toolTip = cleanupText("waitForScan") }
            else if let run, run.pendingReview.isChecking { primary.toolTip = cleanupText("pendingChecking") }
            else if !obsoleteDrafts.isEmpty { primary.toolTip = actionTitle("staleDrafts", ids: []) }
            else if !rows.isEmpty { primary.toolTip = cleanupText("pendingBlocked") }
            primary.setAccessibilityHelp(primary.toolTip)
        } else { primary.setAccessibilityHelp(partialPendingSelection ? cleanupText("pendingGuide") : nil) }
        primary.hasDestructiveAction = section == .pending
        primary.title = title
        primary.fill = section == .pending ? .systemRed : nil
        suggestedButton.isHidden = !keys.contains("suggested")
        suggestedButton.isEnabled = idle
        let staleDraftsTitle = actionTitle("staleDrafts", ids: [])
        staleDraftsButton.isHidden = !keys.contains("staleDrafts")
        staleDraftsButton.isEnabled = idle && !staleDraftsButton.isHidden
        staleDraftsButton.title = staleDraftsTitle
        staleDraftsButton.toolTip = staleDraftsTitle
        staleDraftsButton.setAccessibilityLabel(staleDraftsTitle)
        removeButton.isHidden = !keys.contains("remove") || rows.isEmpty
        removeButton.title = actionTitle("remove", ids: [])
        removeButton.toolTip = partialPendingSelection ? removeButton.title + " · " + pendingScope : removeButton.title
        removeButton.setAccessibilityLabel(removeButton.toolTip)
        removeButton.setAccessibilityHelp(partialPendingSelection ? cleanupText("pendingGuide") : nil)
        removeButton.isEnabled = idle
        actions.isEnabled = idle && !keys.isEmpty
        if let feedbackUndoTime, feedbackUndoTime != decisions?.lastUndoTime { clearFeedback() }
        undoButton.isEnabled = idle && run?.restoring != true && decisions?.canUndo == true
    }
    func cleanupIndexWillChange() {
        guard onClose != nil else { return }
        interruptReview(cleanupText("backgroundIndexUnavailable"))
    }

    private func interruptReview(_ message: String, interruptedRead: Bool = false) {
        if changeRetry == .interrupted { return }
        // A failed read sets stopped before its last update. An explicit Stop
        // removes the update callback and must never take this recovery path.
        let resume = managedScope && !detached && !full && !checking && !mutation.isBusy &&
            run?.paused == false && (run?.stopped == false || refreshingLibrary || interruptedRead) &&
            run?.pendingReview.requiresRescan == false
        if run?.paused == true { pausedForChange = true }
        invalidate(message: resume ? cleanupText("retryingChanges") : message)
        if resume, run != nil { changeRetry = .interrupted }
    }

    func revalidateCleanupLibrary(accessOnly: Bool) {
        guard managedScope, !detached, onClose != nil, let run, let provider = run.source.provider else { return }
        guard !lostLibraryAccess else { invalidate(); return }
        guard !accessOnly else { return }
        guard provider.isAvailable else { interruptReview(cleanupText("backgroundLibraryChanged")); return }
        if changeRetry == .interrupted || changeRetry == .manual {
            recoveryAttempts = 0
            recoverLibrary(.historyExpired)
        } else if !run.stopped, !run.historyCurrent {
            libraryChanged()
        }
    }

    // An unchanged library needs no urgent invalidation. Defer this optional
    // refresh while a comparison, pending check or confirmation is in progress.
    func retryIncompleteReview() -> Bool {
        guard managedScope, !detached, !stale, !refreshingLibrary, onClose != nil,
              let run, !run.paused, !run.pendingReview.requiresRescan else { return true }
        guard !checking, !mutation.isBusy, !run.pendingReview.isChecking, !deletionInProgress,
              focused == nil || window?.isKeyWindow != true else { return false }
        recoverLibrary(.historyExpired)
        return true
    }

    private var lostLibraryAccess: Bool {
        guard let run, let provider = run.source.provider else { return false }
        return provider.permission != .allowed || provider.hasLimitedAccess ||
            (provider.isAvailable && run.source.namespace != run.namespace)
    }

    func invalidate(message: String? = nil) {
        comparison.invalidatePreviews()
        usesPairActions = false
        refreshingLibrary = false
        undoDestinations.removeAll()
        otherChecks.removeAll()
        selectionBeforeSync = nil
        comparisonBeforeSync = nil
        detailsPopover.close()
        detailsRows.removeAll()
        clearFeedback()
        generation = UUID()
        stopLoader()
        run?.logProgress("invalidated")
        run?.cancel(); stale = true
        var explanation = message ?? cleanupText("changed")
        if pausedForChange { explanation = cleanupText("paused") + " · " + cleanupText("interrupted") }
        if let run, lostLibraryAccess {
            pausedForChange = false
            explanation = run.source.provider?.permission != .allowed ? L10n.t("library.denied", "") : cleanupText("changed")
            focused = nil; current = nil; rows = []; selected = []; counts = [:]
            self.run = nil
            decisions = nil
            reviewGroups = []
            status.stringValue = ""
            status.toolTip = nil
            status.setAccessibilityHelp(nil)
            scopeTitle.stringValue = ""
            scopeTitle.toolTip = nil
            scope.selectedItem?.title = cleanupText("scope")
            gallery.clear(); comparison.clear()
        }
        if run == nil {
            // The empty window must not block a review of the replacement library.
            registeredScanner?.closeWindow(self, returning: nil)
        } else if !pausedForChange && !deferredLibraryChange {
            registeredScanner?.releaseWindowIndex(self)
        }
        notice.stringValue = libraryNotice(explanation)
        controls()
    }
    private var detached = false
    private var retainUntilClose: CleanupWindowController?
    private var returningBackgroundRun: CleanupRun? {
        guard showsBackgroundProgress, (!stale || refreshingLibrary), !changed, let run, !run.isFullVerification,
              !run.stopped, run.valid, run.historyCurrent else { return nil }
        return run
    }

    @objc func parentClosed() {
        guard !detached, onClose != nil else { return }
        detached = true
        verificationTask?.cancel()
        generation = UUID()
        parent = nil
        // The viewer can release this controller before an in-flight review write finishes.
        if checking || mutation.isBusy { retainUntilClose = self }
        if returningBackgroundRun == nil { invalidate() }
        else { stopLoader() }
        window?.orderOut(nil)
        closeIfDetached()
    }
    func closeIfDetached() {
        if detached && !checking && !mutation.isBusy { window?.close() }
    }
    func finish(_ sender: Any?) { window?.performClose(sender) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !checking && !mutation.isBusy }
    func windowWillClose(_ notification: Notification) {
        guard let callback = onClose else { return }
        onClose = nil
        defer { retainUntilClose = nil }
        if let window, window.frameAutosaveName == UtilityWindowFrame.cleanup.name {
            window.saveFrame(usingName: UtilityWindowFrame.cleanup.name)
            _ = window.setFrameAutosaveName("")
        }
        detailsPopover.close()
        detailsRows.removeAll()
        clearFeedback()
        generation = UUID()
        stopLoader()
        let returning = returningBackgroundRun
        var suspended: CleanupLibraryReview?
        if let returning {
            returning.update = nil
            returning.pendingReview.cancel()
        } else if let libraryReview, let run, !managedScope, !stale, !detached, !changed,
                  registeredScanner?.requiresExclusiveIndex != true {
            libraryReview.suspend(run, entire: scope.indexOfSelectedItem == 1, full: full)
            if libraryReview.canResume { suspended = libraryReview }
        } else {
            run?.cancel()
        }
        registeredScanner?.closeWindow(self, returning: returning, suspended: suspended)
        registeredScanner = nil
        NotificationCenter.default.removeObserver(self)
        (window as? CleanupPanel)?.handleKey = nil
        comparison.clear(); gallery.clear()
        parent?.makeKeyAndOrderFront(nil)
        callback(changed)
    }
    func debugSelect(_ category: CleanupCategory) {
        let value: CleanupSection = category == .similar ? .similar : category == .duplicate ? .duplicate : .quality
        guard let index = CleanupSection.allCases.firstIndex(of: value) else { return }
        sectionButton.selectItem(at: index)
        changeSection()
    }
    func debugFocusFirst() { if let id = rows.first?.id { current = id; gallery.focus(group: id) } }
    func debugTogglePreview() {
        if focused == nil { open(current, single: true) }
        else { comparison.togglePreview() }
    }
    func debugTrash() { if section == .pending { applyDeletion(albumOnly: false) } }
}
