import AppKit

/// Compact read-only review bar for the library viewer. It names the scope and
/// its size, reports indexing progress, can be cancelled, and lists exact
/// duplicates, similar photos, closed-eye and blurry candidates. Choosing a
/// result only displays that asset on the gallery canvas: nothing is written,
/// rated, moved, deleted or downloaded.
@MainActor
final class SystemPhotoLibraryReviewView: NSStackView {
    var onCancel: (() -> Void)?
    var onSelect: (([LibraryImageItem]) -> Void)?

    private let scopeLabel = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let progressLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton()
    private let categories = NSPopUpButton()
    private let results = NSPopUpButton()
    private let noteLabel = NSTextField(labelWithString: "")
    private var groups: [CleanupCategory: [[LibraryImageItem]]] = [:]
    private var titles: [String: String] = [:]
    private var limitNote: String?
    private let scopeTotal: Int
    private var lastUpdate = Date.distantPast

    init(scopeTitle: String, total: Int) {
        scopeTotal = total
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("photoLibrary.review")
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        toolTip = L10n.t("photoLibrary.review.readOnly", "只读复查：不会修改、移动或删除照片")
        setAccessibilityLabel(toolTip)

        scopeLabel.stringValue = L10n.f("photoLibrary.review.scope", "复查「%@」· %d 张", scopeTitle, total)
        scopeLabel.textColor = .white
        scopeLabel.lineBreakMode = .byTruncatingTail
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        progress.style = .spinning
        progress.controlSize = .small
        progress.isIndeterminate = true
        progress.setAccessibilityElement(false)

        progressLabel.textColor = .white
        progressLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        progressLabel.lineBreakMode = .byTruncatingTail
        progressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cancelButton.title = L10n.t("alert.cancel", "取消")
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .small
        cancelButton.identifier = NSUserInterfaceItemIdentifier("photoLibrary.review.cancel")
        cancelButton.target = self
        cancelButton.action = #selector(cancelScan)

        for category in [CleanupCategory.duplicate, .similar, .closedEyes, .blurry] {
            categories.addItem(withTitle: category.title)
            categories.lastItem?.tag = category.rawValue
            categories.lastItem?.representedObject = category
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

        noteLabel.textColor = .white
        noteLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noteLabel.lineBreakMode = .byTruncatingTail

        for view in [scopeLabel, progress, progressLabel, cancelButton, categories, results, noteLabel] as [NSView] {
            addArrangedSubview(view)
        }
        categories.isHidden = true
        results.isHidden = true
        noteLabel.isHidden = true
        progress.startAnimation(nil)
        progressLabel.stringValue = L10n.f("photoLibrary.review.progress", "已检查 %1$@/%2$@ · 已索引 %3$@ · 已核对资源 %4$@", "0", "0", "0", "0")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ progress: LibraryCleanupScan.Progress) {
        // Label writes are throttled; large scopes report many items per second.
        guard Date().timeIntervalSince(lastUpdate) > 0.1 else { return }
        lastUpdate = Date()
        progressLabel.stringValue = Self.text(progress)
    }

    func finish(_ results: LibraryCleanupScan.Results, limitedTo limit: Int) {
        progress.stopAnimation(nil)
        progress.isHidden = true
        cancelButton.isHidden = true
        groups = results.groups
        progressLabel.stringValue = Self.text(results.progress)
        // Photos beyond the bounded review window are reported, never dropped silently.
        limitNote = scopeTotal > limit
            ? L10n.f("photoLibrary.review.limit", "仅检查了前 %d 张", limit) : nil
        categories.isHidden = false
        // Open on the first category that has candidates; duplicates come first.
        if let first = [CleanupCategory.duplicate, .similar, .closedEyes, .blurry]
            .first(where: { !(groups[$0] ?? []).isEmpty }) {
            categories.selectItem(withTag: first.rawValue)
        }
        showResults()
    }

    func showCancelled() {
        progress.stopAnimation(nil)
        progress.isHidden = true
        cancelButton.isHidden = true
        categories.isHidden = true
        results.isHidden = true
        noteLabel.isHidden = true
        progressLabel.stringValue = L10n.t("photoLibrary.review.cancelled", "复查已取消")
    }

    func updateTitles(_ titles: [String: String]) {
        self.titles.merge(titles) { _, new in new }
        showResults()
    }

    @objc private func cancelScan() {
        onCancel?()
        showCancelled()
    }

    @objc private func pickCategory() { showResults() }

    @objc private func pickResult() {
        guard let group = selectedGroup, !group.isEmpty else { return }
        onSelect?(group)
    }

    private var selectedGroup: [LibraryImageItem]? {
        guard let category = categories.selectedItem?.representedObject as? CleanupCategory else { return nil }
        return groups[category]?[safe: results.indexOfSelectedItem]
    }

    private func showResults() {
        guard let category = categories.selectedItem?.representedObject as? CleanupCategory else { return }
        let selected = selectedGroup?.first?.id
        let list = groups[category] ?? []
        results.removeAllItems()
        for (offset, group) in list.enumerated() {
            results.addItem(withTitle: group.map { titles[$0.id] ?? "#\(offset + 1)" }.joined(separator: " · "))
        }
        results.isHidden = false
        results.isEnabled = !list.isEmpty
        noteLabel.stringValue = [list.isEmpty ? category.emptyText : nil, limitNote].compactMap { $0 }
            .joined(separator: " · ")
        noteLabel.isHidden = noteLabel.stringValue.isEmpty
        if let selected, let index = list.firstIndex(where: { $0.first?.id == selected }) {
            results.selectItem(at: index)
        }
    }

    private static func text(_ progress: LibraryCleanupScan.Progress) -> String {
        L10n.f("photoLibrary.review.progress", "已检查 %1$@/%2$@ · 已索引 %3$@ · 已核对资源 %4$@",
               progress.checked.formatted(), progress.total.formatted(),
               progress.indexed.formatted(), progress.verified.formatted())
    }

    var debugScopeText: String { scopeLabel.stringValue }
    var debugProgressText: String { progressLabel.stringValue }
    var debugResultTitles: [String] { results.itemTitles }
    var debugIsScanning: Bool { !cancelButton.isHidden }
    var debugCategory: NSPopUpButton { categories }
    var debugResults: NSPopUpButton { results }
    var debugNoteText: String { noteLabel.stringValue }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
