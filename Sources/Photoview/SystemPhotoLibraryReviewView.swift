import AppKit

@MainActor
final class SystemPhotoLibraryReviewView: NSStackView {
    var onCancel: (() -> Void)?
    var onClose: (() -> Void)?
    var onSelect: ((LibraryImageItem) -> Void)?

    private let scopeLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let progressLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton()
    private let categories = NSPopUpButton()
    private let results = NSPopUpButton()
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let choices = NSStackView()
    private let scopeTotal: Int
    private var report = LibraryCleanupScan.Results()
    private var limitNote: String?
    private var lastUpdate = Date.distantPast

    private static let categoryOrder: [CleanupCategory] = [.duplicate, .similar, .closedEyes, .blurry]

    init(scopeTitle: String, total: Int) {
        scopeTotal = total
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("photoLibrary.review")
        orientation = .vertical
        alignment = .leading
        spacing = 5
        edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        Theme.paint(self, background: .windowBackgroundColor, border: Theme.overlay(0.16))
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        toolTip = L10n.t("photoLibrary.review.readOnly", "只读复查：不会修改、移动或删除照片")

        scopeLabel.stringValue = L10n.f("photoLibrary.review.scope", "复查「%@」· %d 张", scopeTitle, total)
        scopeLabel.toolTip = scopeLabel.stringValue
        scopeLabel.lineBreakMode = .byTruncatingTail
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)

        let closeTitle = L10n.t("photoLibrary.review.close", "关闭复查")
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: closeTitle) ?? NSImage(),
                             target: self, action: #selector(closeReview))
        close.setAccessibilityLabel(closeTitle)
        close.toolTip = closeTitle
        close.bezelStyle = .rounded
        close.controlSize = .small
        let heading = NSStackView(views: [scopeLabel, close])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.setAccessibilityElement(false)
        progressLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        progressLabel.lineBreakMode = .byTruncatingTail
        progressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progressLabel.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        cancelButton.title = L10n.t("alert.cancel", "取消")
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.identifier = NSUserInterfaceItemIdentifier("photoLibrary.review.cancel")
        cancelButton.target = self
        cancelButton.action = #selector(cancelScan)
        let progressRow = NSStackView(views: [spinner, progressLabel, cancelButton])

        for category in Self.categoryOrder {
            categories.addItem(withTitle: title(for: category))
            categories.lastItem?.tag = category.rawValue
        }
        categories.identifier = NSUserInterfaceItemIdentifier("photoLibrary.review.category")
        categories.target = self
        categories.action = #selector(pickCategory)
        categories.setAccessibilityLabel(L10n.t("photoLibrary.review.category", "复查类别"))
        results.identifier = NSUserInterfaceItemIdentifier("photoLibrary.review.results")
        results.target = self
        results.action = #selector(pickResult)
        results.setAccessibilityLabel(L10n.t("photoLibrary.review.results", "复查结果"))
        results.cell?.lineBreakMode = .byTruncatingTail
        results.setContentHuggingPriority(.defaultLow - 1, for: .horizontal)
        results.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        choices.addArrangedSubview(categories)
        choices.addArrangedSubview(results)
        choices.isHidden = true
        categories.isHidden = true
        results.isHidden = true

        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noteLabel.isHidden = true
        for row in [heading, progressRow, choices, noteLabel] as [NSView] {
            addArrangedSubview(row)
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12).isActive = true
        }
        spinner.startAnimation(nil)
        update(.init(total: min(total, LibraryCleanupScan.windowLimit)))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }

    func update(_ progress: LibraryCleanupScan.Progress) {
        guard Date().timeIntervalSince(lastUpdate) > 0.1 else { return }
        lastUpdate = Date()
        progressLabel.stringValue = Self.text(progress)
        progressLabel.toolTip = progressLabel.stringValue
    }

    func finish(_ report: LibraryCleanupScan.Results, limitedTo limit: Int) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        cancelButton.isHidden = true
        self.report = report
        progressLabel.stringValue = Self.text(report.progress)
        progressLabel.toolTip = progressLabel.stringValue
        limitNote = scopeTotal > limit ? L10n.f("photoLibrary.review.limit", "仅检查了前 %d 张", limit) : nil
        choices.isHidden = false
        categories.isHidden = false
        if let first = Self.categoryOrder.first(where: { report.groups[$0]?.contains(where: { !$0.isEmpty }) == true }) {
            categories.selectItem(withTag: first.rawValue)
        }
        showResults()
    }

    func showCancelled() {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        cancelButton.isHidden = true
        progressLabel.stringValue = L10n.t("photoLibrary.review.cancelled", "复查已取消")
        progressLabel.toolTip = nil
    }

    @objc private func cancelScan() { onCancel?() }
    @objc private func closeReview() { onClose?() }
    @objc private func pickCategory() { showResults() }

    @objc private func pickResult() {
        if let item = results.selectedItem?.representedObject as? LibraryImageItem { onSelect?(item) }
    }

    private func title(for category: CleanupCategory) -> String {
        if category == .similar { return L10n.t("photoLibrary.review.similar", "相似照片") }
        return category.title
    }

    private func showResults() {
        guard let tag = categories.selectedItem?.tag, let category = CleanupCategory(rawValue: tag) else { return }
        let groups = (report.groups[category] ?? []).enumerated().filter { !$0.element.isEmpty }
        let grouped = category == .duplicate || category == .similar
        var flagged: [CleanupCategory: Set<String>] = [:]
        if category == .similar {
            for issue in [CleanupCategory.closedEyes, .blurry] {
                flagged[issue] = Set((report.groups[issue] ?? []).flatMap { $0.map(\.id) })
            }
        }
        let filenames = grouped ? [:] : Dictionary(grouping: groups.flatMap { $0.element }) { report.titles[$0.id] ?? "" }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if !groups.isEmpty {
            let prompt = menu.addItem(withTitle: L10n.t("photoLibrary.review.results", "复查结果"), action: nil, keyEquivalent: "")
            prompt.isEnabled = false
        }
        for (groupIndex, group) in groups {
            if grouped, menu.numberOfItems > 1 { menu.addItem(.separator()) }
            for item in group {
                let position = (report.positions[item.id, default: 0] + 1).formatted()
                let name = report.titles[item.id] ?? "#\(position)"
                var title = grouped || (filenames[name]?.count ?? 0) > 1 ? "\(name) · #\(position)" : name
                if category == .similar {
                    var labels: [String] = []
                    if report.burstKeepers[groupIndex] == item.id { labels.append(L10n.t("cleanup.keep", "推荐保留")) }
                    for issue in [CleanupCategory.closedEyes, .blurry] where flagged[issue]?.contains(item.id) == true {
                        labels.append(issue.title)
                    }
                    title = (labels + [title]).joined(separator: " · ")
                }
                let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                entry.representedObject = item
                menu.addItem(entry)
            }
        }
        results.menu = menu
        if !groups.isEmpty { results.selectItem(at: 0) }
        results.isHidden = groups.isEmpty
        let empty = category == .similar ? L10n.t("photoLibrary.review.noSimilar", "没有发现相似照片") : category.emptyText
        noteLabel.stringValue = [groups.isEmpty ? empty : nil, limitNote].compactMap { $0 }.joined(separator: " · ")
        noteLabel.isHidden = noteLabel.stringValue.isEmpty
    }

    private static func text(_ progress: LibraryCleanupScan.Progress) -> String {
        L10n.f("photoLibrary.review.progress", "已检查 %1$@/%2$@ · 已索引 %3$@ · 已核对资源 %4$@",
               progress.checked.formatted(), progress.total.formatted(),
               progress.indexed.formatted(), progress.verified.formatted())
    }

    #if DEBUG
    var debugScopeText: String { scopeLabel.stringValue }
    var debugProgressText: String { progressLabel.stringValue }
    var debugIsScanning: Bool { !cancelButton.isHidden }
    var debugCategory: NSPopUpButton { categories }
    var debugResults: NSPopUpButton { results }
    var debugNoteText: String { noteLabel.stringValue }
    #endif
}
