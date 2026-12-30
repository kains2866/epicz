import AppKit
import EpiczIngestCore
import Foundation

@MainActor
final class IngestWindowController: NSWindowController, NSWindowDelegate {
    static let shared = IngestWindowController()

    private struct SourceChoice {
        let title: String
        let url: URL
    }

    private var sources: [SourceChoice] = []
    private var selectedSourceURL: URL?
    private var primaryDestinationURL: URL?
    private var secondaryDestinationURL: URL?

    private var scannedUnits: [IngestUnit] = []
    private var scanCancelled = AtomicFlag()
    private var importCancelled = AtomicFlag()
    private var isScanning = false
    private var isImporting = false

    private let sourcePopup = NSPopUpButton()
    private let chooseSourceButton = NSButton(title: L10n.t("ingest.choose", "选择…"), target: nil, action: nil)
    private let refreshVolumesButton = NSButton(title: L10n.t("ingest.refresh", "刷新"), target: nil, action: nil)
    private let summaryLabel = NSTextField(labelWithString: "")

    private let primaryField = NSTextField(labelWithString: "")
    private let choosePrimaryButton = NSButton(title: L10n.t("ingest.choose", "选择…"), target: nil, action: nil)

    private let secondaryCheckbox = NSButton(checkboxWithTitle: L10n.t("ingest.enableBackup", "同时备份到第二个位置"), target: nil, action: nil)
    private let secondaryField = NSTextField(labelWithString: "")
    private let chooseSecondaryButton = NSButton(title: L10n.t("ingest.choose", "选择…"), target: nil, action: nil)

    private let layoutPopup = NSPopUpButton()
    private let renamePopup = NSPopUpButton()
    private let prefixField = NSTextField(string: "Shoot")
    private let sequenceField = NSTextField(string: "1")
    private let skipExistingCheckbox = NSButton(checkboxWithTitle: L10n.t("ingest.skipExisting", "跳过目标位置已存在的相同文件"), target: nil, action: nil)
    private let openAfterCheckbox = NSButton(checkboxWithTitle: L10n.t("ingest.openAfter", "导入完成后在 epicz 中打开主目录"), target: nil, action: nil)
    private let addToDeskCheckbox = NSButton(checkboxWithTitle: L10n.t("ingest.addToDesk", "添加到工作台项目"), target: nil, action: nil)

    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let startButton = NSButton(title: L10n.t("ingest.start", "开始导入"), target: nil, action: nil)
    private let closeButton = NSButton(title: L10n.t("ingest.close", "关闭"), target: nil, action: nil)

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.t("ingest.windowTitle", "从存储卡或文件夹导入")
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        setupUI()
        loadDefaults()
        refreshSources()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showWindowAndRefresh() {
        refreshSources()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func setupUI() {
        guard let content = window?.contentView else { return }

        let titleLabel = NSTextField(labelWithString: L10n.t("ingest.subtitle", "自动识别 RAW+JPEG / 实况照片配对与 .xmp 旁车，支持按日期/机型整理与双份备份。"))
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 12)

        chooseSourceButton.target = self
        chooseSourceButton.action = #selector(chooseSource(_:))
        refreshVolumesButton.target = self
        refreshVolumesButton.action = #selector(refreshSourcesAction(_:))
        sourcePopup.target = self
        sourcePopup.action = #selector(sourcePopupChanged(_:))

        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        summaryLabel.textColor = .secondaryLabelColor

        primaryField.lineBreakMode = .byTruncatingMiddle
        primaryField.textColor = .labelColor
        choosePrimaryButton.target = self
        choosePrimaryButton.action = #selector(choosePrimary(_:))

        secondaryCheckbox.target = self
        secondaryCheckbox.action = #selector(optionChanged(_:))
        secondaryField.lineBreakMode = .byTruncatingMiddle
        secondaryField.textColor = .secondaryLabelColor
        chooseSecondaryButton.target = self
        chooseSecondaryButton.action = #selector(chooseSecondary(_:))

        layoutPopup.addItems(withTitles: [
            L10n.t("ingest.layout.yearDate", "年 / 年-月-日（2026/2026-12-30）"),
            L10n.t("ingest.layout.date", "年-月-日（2026-12-30）"),
            L10n.t("ingest.layout.dateCamera", "年-月-日 / 相机型号"),
            L10n.t("ingest.layout.flat", "不建子文件夹（平铺）"),
        ])
        layoutPopup.target = self
        layoutPopup.action = #selector(optionChanged(_:))

        renamePopup.addItems(withTitles: [
            L10n.t("ingest.rename.keep", "保留原文件名"),
            L10n.t("ingest.rename.dateSeq", "日期_序号（20261230_0001）"),
            L10n.t("ingest.rename.dateOrig", "日期_原文件名（20261230_IMG_0001）"),
            L10n.t("ingest.rename.custom", "自定义前缀_序号"),
        ])
        renamePopup.target = self
        renamePopup.action = #selector(optionChanged(_:))

        prefixField.placeholderString = "Shoot"
        prefixField.target = self
        prefixField.action = #selector(optionChanged(_:))
        sequenceField.placeholderString = "1"
        sequenceField.target = self
        sequenceField.action = #selector(optionChanged(_:))

        skipExistingCheckbox.state = .on
        openAfterCheckbox.state = .on

        previewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.maximumNumberOfLines = 5

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle

        startButton.keyEquivalent = "\r"
        startButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(startOrCancelImport(_:))

        closeButton.keyEquivalent = "\u{1b}"
        closeButton.target = self
        closeButton.action = #selector(closeClicked(_:))

        func row(_ title: String, views: [NSView]) -> NSStackView {
            let lbl = NSTextField(labelWithString: title)
            lbl.alignment = .right
            lbl.font = .systemFont(ofSize: 12, weight: .medium)
            lbl.widthAnchor.constraint(equalToConstant: 110).isActive = true
            let s = NSStackView(views: [lbl] + views)
            s.orientation = .horizontal
            s.alignment = .centerY
            s.spacing = 8
            return s
        }

        let renameOptions = NSStackView(views: [
            renamePopup,
            NSTextField(labelWithString: L10n.t("ingest.prefix", "前缀:")),
            prefixField,
            NSTextField(labelWithString: L10n.t("ingest.seqStart", "起始:")),
            sequenceField,
        ])
        renameOptions.orientation = .horizontal
        renameOptions.spacing = 6
        prefixField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        sequenceField.widthAnchor.constraint(equalToConstant: 56).isActive = true

        let previewBox = NSBox()
        previewBox.title = L10n.t("ingest.previewTitle", "输出路径预览")
        previewBox.addSubview(previewLabel)
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            previewLabel.leadingAnchor.constraint(equalTo: previewBox.contentView!.leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(equalTo: previewBox.contentView!.trailingAnchor, constant: -10),
            previewLabel.topAnchor.constraint(equalTo: previewBox.contentView!.topAnchor, constant: 8),
            previewLabel.bottomAnchor.constraint(equalTo: previewBox.contentView!.bottomAnchor, constant: -8),
        ])

        let buttons = NSStackView(views: [statusLabel, NSView(), closeButton, startButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let stack = NSStackView(views: [
            titleLabel,
            row(L10n.t("ingest.source", "来源:"), views: [sourcePopup, chooseSourceButton, refreshVolumesButton]),
            row("", views: [summaryLabel]),
            row(L10n.t("ingest.primaryDest", "主目标位置:"), views: [primaryField, choosePrimaryButton]),
            row("", views: [secondaryCheckbox]),
            row(L10n.t("ingest.backupDest", "备份位置:"), views: [secondaryField, chooseSecondaryButton]),
            row(L10n.t("ingest.folderLayout", "目录结构:"), views: [layoutPopup]),
            row(L10n.t("ingest.renameRule", "重命名规则:"), views: [renameOptions]),
            row("", views: [skipExistingCheckbox, openAfterCheckbox, addToDeskCheckbox]),
            previewBox,
            progressBar,
            buttons,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            previewBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    private func loadDefaults() {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        let defaultPrimary = pictures.appendingPathComponent("epicz Imports", isDirectory: true)
        if let saved = UserDefaults.standard.string(forKey: "ingest.primaryPath"), !saved.isEmpty {
            primaryDestinationURL = URL(fileURLWithPath: saved)
        } else {
            primaryDestinationURL = defaultPrimary
        }
        if let savedSec = UserDefaults.standard.string(forKey: "ingest.secondaryPath"), !savedSec.isEmpty {
            secondaryDestinationURL = URL(fileURLWithPath: savedSec)
        }
        updateDestinationLabels()
    }

    private func updateDestinationLabels() {
        primaryField.stringValue = primaryDestinationURL?.path ?? L10n.t("ingest.notSet", "未选择")
        secondaryField.stringValue = secondaryDestinationURL?.path ?? L10n.t("ingest.notSet", "未选择")
        let backupOn = secondaryCheckbox.state == .on
        secondaryField.isEnabled = backupOn
        chooseSecondaryButton.isEnabled = backupOn
        let customOn = renamePopup.indexOfSelectedItem == IngestRenameMode.customSequence.rawValue
        prefixField.isEnabled = customOn
        sequenceField.isEnabled = renamePopup.indexOfSelectedItem == IngestRenameMode.dateSequence.rawValue || customOn
    }

    @objc private func refreshSourcesAction(_ sender: Any?) { refreshSources() }

    private func refreshSources() {
        var found: [SourceChoice] = []
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsEjectableKey]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        for vol in vols {
            let vals = try? vol.resourceValues(forKeys: Set(keys))
            let isExternal = (vals?.volumeIsRemovable == true) || (vals?.volumeIsEjectable == true) || (vals?.volumeIsInternal == false)
            let dcim = vol.appendingPathComponent("DCIM", isDirectory: true)
            let hasDCIM = FileManager.default.fileExists(atPath: dcim.path)
            if isExternal || hasDCIM {
                let name = vals?.volumeName ?? vol.lastPathComponent
                let target = hasDCIM ? dcim : vol
                let label = hasDCIM ? "\(name) (DCIM)" : name
                found.append(SourceChoice(title: label, url: target))
            }
        }
        if let custom = selectedSourceURL, !found.contains(where: { $0.url == custom }) {
            found.append(SourceChoice(title: custom.lastPathComponent, url: custom))
        }
        sources = found
        sourcePopup.removeAllItems()
        if sources.isEmpty {
            sourcePopup.addItem(withTitle: L10n.t("ingest.noCard", "未检测到存储卡，请点击「选择…」"))
            selectedSourceURL = nil
            scannedUnits = []
            summaryLabel.stringValue = L10n.t("ingest.selectPrompt", "请选择包含照片或视频的文件夹")
            updatePreview()
        } else {
            for s in sources { sourcePopup.addItem(withTitle: s.title) }
            if let current = selectedSourceURL, let idx = sources.firstIndex(where: { $0.url == current }) {
                sourcePopup.selectItem(at: idx)
            } else {
                sourcePopup.selectItem(at: 0)
                selectedSourceURL = sources[0].url
            }
            scanSelectedSource()
        }
        updateControlsState()
    }

    @objc private func sourcePopupChanged(_ sender: Any?) {
        let idx = sourcePopup.indexOfSelectedItem
        guard sources.indices.contains(idx) else { return }
        selectedSourceURL = sources[idx].url
        scanSelectedSource()
    }

    @objc private func chooseSource(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedSourceURL = url
        refreshSources()
    }

    @objc private func choosePrimary(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        primaryDestinationURL = url
        UserDefaults.standard.set(url.path, forKey: "ingest.primaryPath")
        updateDestinationLabels()
        updateControlsState()
    }

    @objc private func chooseSecondary(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        secondaryDestinationURL = url
        UserDefaults.standard.set(url.path, forKey: "ingest.secondaryPath")
        updateDestinationLabels()
        updateControlsState()
    }

    @objc private func optionChanged(_ sender: Any?) {
        updateDestinationLabels()
        updatePreview()
        updateControlsState()
    }

    private func currentOptions() -> IngestOptions {
        let layout = IngestFolderLayout(rawValue: layoutPopup.indexOfSelectedItem) ?? .yearAndDate
        let rename = IngestRenameMode(rawValue: renamePopup.indexOfSelectedItem) ?? .keepOriginal
        let seq = Int(sequenceField.stringValue) ?? 1
        return IngestOptions(
            folderLayout: layout,
            renameMode: rename,
            customPrefix: prefixField.stringValue,
            startSequence: max(0, seq),
            sequenceDigits: 4,
            skipExisting: skipExistingCheckbox.state == .on
        )
    }

    private func scanSelectedSource() {
        guard let url = selectedSourceURL else { return }
        scanCancelled.set()
        scanCancelled = AtomicFlag()
        let token = scanCancelled
        isScanning = true
        summaryLabel.stringValue = L10n.t("ingest.scanning", "正在扫描素材与配对文件…")
        updateControlsState()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let units = IngestPlanner.scan(sourceRoot: url, isCancelled: { token.isSet })
            DispatchQueue.main.async {
                guard let self, !token.isSet else { return }
                self.isScanning = false
                self.scannedUnits = units
                let totalFiles = units.reduce(0) { $0 + $1.files.count }
                let pairedCount = units.filter { $0.files.count > 1 }.count
                let totalBytes = units.reduce(Int64(0)) { $0 + $1.totalBytes }
                let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                self.summaryLabel.stringValue = L10n.f(
                    "ingest.summary",
                    "发现 %1$d 组素材（%2$d 个文件，含 %3$d 组配对），共 %4$@",
                    units.count, totalFiles, pairedCount, sizeText
                )
                self.updatePreview()
                self.updateControlsState()
            }
        }
    }

    private func updatePreview() {
        guard !scannedUnits.isEmpty else {
            previewLabel.stringValue = L10n.t("ingest.previewEmpty", "选择包含照片或视频的来源后，将在此预览目标路径。")
            return
        }
        let sample = Array(scannedUnits.prefix(4))
        let plans = IngestPlanner.plan(units: sample, options: currentOptions())
        let lines = plans.compactMap { p -> String? in
            guard let first = p.mappings.first else { return nil }
            let extra = p.mappings.count > 1 ? " (+\(p.mappings.count - 1))" : ""
            return "\(first.source.lastPathComponent)\(extra)  →  \(first.relativeDestination)"
        }
        previewLabel.stringValue = lines.joined(separator: "\n")
    }

    private func updateControlsState() {
        let canStart = !isScanning && !scannedUnits.isEmpty && primaryDestinationURL != nil
            && (secondaryCheckbox.state == .off || secondaryDestinationURL != nil)
        startButton.title = isImporting ? L10n.t("ingest.cancel", "取消导入") : L10n.t("ingest.start", "开始导入")
        startButton.isEnabled = isImporting || canStart
        sourcePopup.isEnabled = !isImporting
        chooseSourceButton.isEnabled = !isImporting
        refreshVolumesButton.isEnabled = !isImporting
        choosePrimaryButton.isEnabled = !isImporting
        secondaryCheckbox.isEnabled = !isImporting
        chooseSecondaryButton.isEnabled = !isImporting && secondaryCheckbox.state == .on
        layoutPopup.isEnabled = !isImporting
        renamePopup.isEnabled = !isImporting
    }

    @objc private func startOrCancelImport(_ sender: Any?) {
        if isImporting {
            importCancelled.set()
            statusLabel.stringValue = L10n.t("ingest.cancelling", "正在停止…")
            return
        }
        guard let primary = primaryDestinationURL, !scannedUnits.isEmpty else { return }
        let secondary = secondaryCheckbox.state == .on ? secondaryDestinationURL : nil
        let options = currentOptions()
        let plans = IngestPlanner.plan(units: scannedUnits, options: options)
        let shouldOpen = openAfterCheckbox.state == .on
        let shouldAddToDesk = addToDeskCheckbox.state == .on

        isImporting = true
        importCancelled = AtomicFlag()
        let token = importCancelled
        progressBar.doubleValue = 0
        progressBar.maxValue = Double(max(1, plans.count))
        statusLabel.stringValue = L10n.t("ingest.starting", "正在准备导入…")
        updateControlsState()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = IngestPlanner.execute(
                plans: plans,
                primaryDestination: primary,
                secondaryDestination: secondary,
                skipExisting: options.skipExisting,
                isCancelled: { token.isSet },
                onProgress: { progress in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.progressBar.doubleValue = Double(progress.completedUnits)
                        self.statusLabel.stringValue = progress.currentFilename.isEmpty
                            ? ""
                            : L10n.f("ingest.copying", "正在导入 (%1$d/%2$d): %3$@", progress.completedUnits + 1, progress.totalUnits, progress.currentFilename)
                    }
                }
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isImporting = false
                self.progressBar.doubleValue = Double(result.totalUnits)
                if result.cancelled {
                    self.statusLabel.stringValue = L10n.f("ingest.cancelledResult", "已取消：已复制 %d 个文件", result.copiedFiles)
                } else {
                    self.statusLabel.stringValue = L10n.f(
                        "ingest.doneResult",
                        "完成：复制 %1$d，跳过 %2$d，失败 %3$d",
                        result.copiedFiles, result.skippedFiles, result.failedFiles
                    )
                    if shouldOpen {
                        let target = result.sampleDestinationFolder ?? primary
                        if let appDelegate = NSApp.delegate as? AppDelegate {
                            appDelegate.newViewerWindow().open(target)
                        }
                    }
                    #if !FLIPIC_PRO
                    if shouldAddToDesk {
                        let target = result.sampleDestinationFolder ?? primary
                        ProjectDesk.shared.addImportedFolder(target)
                    }
                    #endif
                }
                self.updateControlsState()
            }
        }
    }

    @objc private func closeClicked(_ sender: Any?) {
        if isImporting {
            importCancelled.set()
        } else {
            window?.performClose(nil)
        }
    }
}
