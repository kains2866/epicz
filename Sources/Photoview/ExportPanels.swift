import AppKit
import UniformTypeIdentifiers

enum ExportConfirmationError: LocalizedError {
    case pendingLUT
    case interruptedLUT
    case invalidByteLimit
    case invalidLongEdge
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .pendingLUT:
            return EpiczExportPresetUI.validatingLUTTitle
        case .interruptedLUT:
            let lutMenu = L10n.t("exp.preset.lut", "LUT")
            let retry = L10n.t("pro.clip.retry", "重试")
            let none = L10n.t("wm.none", "无")
            let recovery = L10n.f("exp.preset.lutRecovery",
                                  "打开“%1$@”菜单，选择“%2$@”（如有）、重选 LUT，或选择“%3$@”。也可以应用其他导出预设。",
                                  lutMenu, retry, none)
            return "\(L10n.t("exp.preset.lutUnavailable", "LUT 无法使用"))\n\(recovery)"
        case .invalidByteLimit:
            return L10n.t("exp.invalidMaxSize", "请输入有效的文件大小上限，或取消勾选限制。")
        case .invalidLongEdge:
            return L10n.t("exp.invalidEdge", "请输入至少 64 像素的整数，或取消长边限制。")
        case .invalidFormat:
            return L10n.t("exp.invalidFormat", "请选择有效的导出格式。")
        }
    }
}

/// 导出选项那一组控件：「导出为…」面板和「批量转换格式」对话框共用
final class ExportOptionsView: NSStackView, NSTextFieldDelegate {
    var onChange: (() -> Void)?
    /// 水印那一行下面的「本次文字」出现或消失了：外面的窗口要重新量大小
    var onLayout: (() -> Void)?
    private let keepMeta = NSButton(checkboxWithTitle: L10n.t("exp.keepMeta", "保留拍摄信息、说明和版权"), target: nil, action: nil)
    private let stripGPS = NSButton(checkboxWithTitle: L10n.t("exp.stripGPS", "去掉位置信息"), target: nil, action: nil)
    private let stripSerial = NSButton(checkboxWithTitle: L10n.t("exp.stripSerial", "去掉相机和镜头序列号"), target: nil, action: nil)
    private let longCheck = NSButton(checkboxWithTitle: L10n.t("exp.longEdge", "长边不超过"), target: nil, action: nil)
    private let longField = NSTextField(string: "")
    private let sizeCheck = NSButton(checkboxWithTitle: L10n.t("exp.maxSize", "文件不超过"), target: nil, action: nil)
    private let sizeField = NSTextField(string: "")
    private let srgb = NSButton(checkboxWithTitle: L10n.t("exp.srgb", "转换为 sRGB"), target: nil, action: nil)
    /// 加边框：用「照片 › 加边框…」上次的设置（预设里存的是自己的那份）
    private let borderCheck = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var borderSpec = BorderSpec.saved
    private var appliedLongEdge: Int?
    private var sizeLimit: (bytes: Int64, display: String)?
    private var effectToken: String?
    private(set) var selectedLUT: EpiczExportPreset.LUT?
    #if FLIPIC_PRO
    /// 胶片：无 + 十款（Pro）。effectToken 是现在选的那段文字，换款以外的参数（强度等）沿用传进来的
    private let filmPopup = NSPopUpButton(frame: .zero)
    private var filmIndex = 0
    #endif

    /// 「水印」一行（免费功能，开源版也有）
    let watermarkRow: WatermarkRowView
    var onLUTChange: (() -> Void)?

    /// watermarkKey：这个窗口记住上次水印选择用的键（nil = 不记，预设编辑用）；forPreset：是预设编辑里的；preselectWatermark：「加水印导出…」进来的
    init(options o: ExportOptions, watermarkKey: String? = nil, forPreset: Bool = false, preselectWatermark: Bool = false) {
        // 「胶片」「水印」两个标签一样宽，后面的菜单才对得齐
        let labelFont = NSFont.systemFont(ofSize: 13)
        func w(_ s: String) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: labelFont]).width) + 2 }
        var labelWidth = w(WatermarkRowView.label)
        #if FLIPIC_PRO
        labelWidth = max(labelWidth, w(FilmExportUI.label))
        #endif
        watermarkRow = WatermarkRowView(job: o.watermark, memoryKey: watermarkKey, forPreset: forPreset,
                                       labelWidth: labelWidth, preselect: preselectWatermark)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        for b in [keepMeta, stripGPS, stripSerial, longCheck, sizeCheck, srgb, borderCheck] { b.target = self; b.action = #selector(changed(_:)) }
        for f in [longField, sizeField] {
            f.alignment = .right
            f.delegate = self
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 64).isActive = true
        }
        sizeCheck.toolTip = L10n.t("exp.sizePngNote", "PNG 是无损格式，不能按大小限制；JPEG 和 HEIC 可以")
        let indent = NSView()
        indent.translatesAutoresizingMaskIntoConstraints = false
        indent.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let gpsRow = NSStackView(views: [indent, stripGPS])
        gpsRow.spacing = 0
        let indent2 = NSView()
        indent2.translatesAutoresizingMaskIntoConstraints = false
        indent2.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let serialRow = NSStackView(views: [indent2, stripSerial])
        serialRow.spacing = 0
        let unit: (String) -> NSTextField = { t in
            let l = NSTextField(labelWithString: t)
            l.font = .systemFont(ofSize: 13)
            return l
        }
        let longRow = NSStackView(views: [longCheck, longField, unit(L10n.t("exp.pixels", "像素"))])
        let sizeRow = NSStackView(views: [sizeCheck, sizeField, unit("MB")])
        for r in [longRow, sizeRow] { r.spacing = 6; r.alignment = .centerY }
        for v in [keepMeta, gpsRow, serialRow, longRow, sizeRow, srgb, borderCheck] { addArrangedSubview(v) }
        setCustomSpacing(10, after: serialRow)
        #if FLIPIC_PRO
        filmPopup.addItems(withTitles: FilmExportUI.titles)
        filmPopup.target = self
        filmPopup.action = #selector(filmChanged(_:))
        let filmLabel = unit(FilmExportUI.label)
        filmLabel.translatesAutoresizingMaskIntoConstraints = false
        filmLabel.widthAnchor.constraint(equalToConstant: labelWidth).isActive = true
        let filmRow = NSStackView(views: [filmLabel, filmPopup])
        filmRow.spacing = 8
        filmRow.alignment = .centerY
        addArrangedSubview(filmRow)
        setCustomSpacing(10, after: borderCheck)
        #endif
        addArrangedSubview(watermarkRow)
        #if !FLIPIC_PRO
        setCustomSpacing(10, after: borderCheck)
        #endif
        updateControls(o)
        updateEffect(o.effect, lut: nil)
        watermarkRow.onChange = { [weak self] in self?.onChange?() }
        watermarkRow.onLayout = { [weak self] in self?.onLayout?() }
        watermarkRow.onPick = { [weak self] in self?.stripLocationForID($0) }
        if !forPreset { stripLocationForID(watermarkRow.activeID) }
        sync()
    }

    func apply(_ options: ExportOptions, lut: EpiczExportPreset.LUT? = nil) {
        autoStripped = false
        updateControls(options)
        updateEffect(options.effect, lut: lut)
        watermarkRow.applyFrozen(options.watermark)
        sync()
        onChange?()
    }

    func selectLUT(_ lut: EpiczExportPreset.LUT?) {
        updateEffect(nil, lut: lut)
        onChange?()
    }

    private func updateControls(_ options: ExportOptions) {
        keepMeta.state = options.keepMetadata ? .on : .off
        stripGPS.state = options.stripGPS ? .on : .off
        stripSerial.state = options.stripSerial ? .on : .off
        longCheck.state = options.maxLongEdge != nil ? .on : .off
        longField.stringValue = String(options.maxLongEdge ?? ExportOptions.savedLongEdge)
        appliedLongEdge = options.maxLongEdge
        sizeCheck.state = options.maxBytes != nil ? .on : .off
        let mb = options.maxBytes.map { Double($0) / 1_048_576 } ?? ExportOptions.savedSizeMB
        let display = mb.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))
            .grouping(.never).precision(.fractionLength(0...2)))
        sizeField.stringValue = display
        sizeLimit = options.maxBytes.map { ($0, display) }
        srgb.state = options.toSRGB ? .on : .off
        borderSpec = options.border ?? BorderSpec.saved
        borderCheck.state = options.border != nil ? .on : .off
        borderCheck.title = L10n.f("border.export", "加边框（%@）", borderSpec.summary)
        borderCheck.toolTip = options.border == nil ? L10n.t("border.export.tip", "用「照片 › 加边框…」上次的设置") : nil
    }

    private func updateEffect(_ token: String?, lut: EpiczExportPreset.LUT?) {
        effectToken = lut == nil && !EpiczExportLUTToken.isLUTEffect(token) ? token : nil
        selectedLUT = lut
        #if FLIPIC_PRO
        filmIndex = FilmExportUI.index(for: effectToken)
        filmPopup.selectItem(at: filmIndex)
        #endif
        onLUTChange?()
    }

    /// 是我们替用户勾上的（换成别的水印时再取消；用户自己点过就不再管）
    private var autoStripped = false

    private func stripLocationForID(_ id: UUID?) {
        if id == WatermarkBuiltIn.id.fixedID {
            guard stripGPS.state != .on else { return }
            stripGPS.state = .on
            autoStripped = true
        } else if autoStripped {
            stripGPS.state = .off
            autoStripped = false
        } else { return }
        onChange?()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// PNG 无损，没有「文件不超过」
    var isPNG = false { didSet { sync() } }

    private func sync() {
        stripGPS.isEnabled = keepMeta.state == .on
        stripSerial.isEnabled = keepMeta.state == .on
        longField.isEnabled = longCheck.state == .on
        sizeCheck.isEnabled = !isPNG
        sizeField.isEnabled = sizeCheck.state == .on && !isPNG
    }

    private var byteLimit: Int64? {
        if let sizeLimit, sizeField.stringValue == sizeLimit.display { return sizeLimit.bytes }
        let text = sizeField.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let megabytes = Double(text), megabytes >= 0.05 else { return nil }
        return Int64(exactly: (megabytes * 1_048_576).rounded(.towardZero))
    }

    private var longEdge: Int? {
        guard longCheck.state == .on,
              let edge = Int(longField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              edge > 0, edge >= SaveSize.minEdge || edge == appliedLongEdge else { return nil }
        return edge
    }

    var limitError: ExportConfirmationError? {
        if longCheck.state == .on && longEdge == nil { return .invalidLongEdge }
        if sizeCheck.state == .on && !isPNG && byteLimit == nil { return .invalidByteLimit }
        return nil
    }

    func validateLimits() throws {
        guard let error = limitError else { return }
        let field = error == .invalidLongEdge ? longField : sizeField
        field.selectText(nil)
        throw error
    }

    var options: ExportOptions {
        var o = ExportOptions()
        o.keepMetadata = keepMeta.state == .on
        o.stripGPS = o.keepMetadata && stripGPS.state == .on
        o.stripSerial = o.keepMetadata && stripSerial.state == .on
        o.maxLongEdge = longEdge
        if sizeCheck.state == .on, !isPNG { o.maxBytes = byteLimit }
        o.toSRGB = srgb.state == .on
        if let selectedLUT {
            o.effect = EpiczExportLUTToken.encode(selectedLUT)
        } else {
            #if FLIPIC_PRO
            o.effect = FilmExportUI.token(forIndex: filmIndex, initial: effectToken)
            #else
            o.effect = effectToken
            #endif
        }
        o.watermark = watermarkRow.job
        o.border = borderCheck.state == .on ? borderSpec : nil
        return o
    }

    #if FLIPIC_PRO
    @objc private func filmChanged(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem
        if FilmExportUI.allowed(index: i, in: window) {
            filmIndex = i
            if selectedLUT != nil {
                effectToken = nil
                selectedLUT = nil
                onLUTChange?()
            }
        } else {
            sender.selectItem(at: filmIndex)
        }
        changed(sender)
    }

    /// 自测用：选胶片菜单的第 i 项（0 = 无），走和点选一样的流程
    func debugSelectFilm(_ i: Int) {
        filmPopup.selectItem(at: i)
        filmChanged(filmPopup)
    }
    var debugFilmPopup: NSPopUpButton { filmPopup }
    #endif

    @objc private func changed(_ sender: Any?) {
        if (sender as AnyObject?) === stripGPS { autoStripped = false }
        sync()
        onChange?()
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === sizeField { sizeLimit = nil }
        if (obj.object as? NSTextField) === longField { appliedLongEdge = nil }
        onChange?()
    }

    func enableBorder() {
        borderCheck.state = .on
        sync()
    }

    /// 「调整尺寸…」进来：勾上长边限制，光标放在像素数上，直接改数字
    func focusLongEdge() {
        longCheck.state = .on
        sync()
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.longField.window else { return }
            w.makeFirstResponder(self.longField)
            self.longField.currentEditor()?.selectAll(nil)
        }
    }

    /// 自测用：直接设各项
    func debugSet(long: Int, megabytes: Double, srgb on: Bool, strip: Bool) {
        longCheck.state = .on; longField.stringValue = String(long)
        sizeCheck.state = .on; sizeField.stringValue = String(megabytes)
        appliedLongEdge = nil
        sizeLimit = nil
        srgb.state = on ? .on : .off
        stripGPS.state = strip ? .on : .off
        sync()
    }
}

/// 「导出为…」保存面板下面的附件：格式、质量、导出选项、预计大小
final class ExportAccessory: NSObject, NSOpenSavePanelDelegate {
    private(set) var view: NSView
    let popup: NSPopUpButton
    let slider: NSSlider
    let qualityLabel: NSTextField
    let estimateLabel: NSTextField
    let lutStoreProvider: EpiczExportPresetUI.LUTStoreProvider
    let options: ExportOptionsView
    private let presetControls: EpiczExportPresetUI
    private var sourceURL: URL?
    /// 右边的预览：照片按现在的选项导出后的样子
    let preview: ExportPreviewPane
    /// 控件那一列的宽度、预览的宽度、两列之间的空隙、左右的边距
    static let controlsWidth: CGFloat = 320
    static let previewWidth: CGFloat = 360
    static let columnGap: CGFloat = 24
    static let sideInset: CGFloat = 20

    init(formats: [String], formatIndex: Int, quality: Double, initialLUT: EpiczExportPreset.LUT? = nil,
         preselectWatermark: Bool = false, presetStore: EpiczExportPresetStore = .shared,
         lutStore: @escaping EpiczExportPresetUI.LUTStoreProvider = { try EpiczLUTStore.applicationSupport() },
         onChange: @escaping () -> Void) {
        let quality = EpiczExportPresetUI.initialQuality(quality)
        let qualityRange = EpiczExportPreset.qualityRange
        let lutStore = EpiczExportPresetUI.debugLUTStore ?? lutStore
        lutStoreProvider = lutStore
        preview = ExportPreviewPane(width: Self.previewWidth, lutStoreProvider: lutStore)
        popup = NSPopUpButton(frame: .zero)
        popup.addItems(withTitles: formats)
        popup.selectItem(at: formats.indices.contains(formatIndex) ? formatIndex : -1)
        qualityLabel = NSTextField(labelWithString: L10n.f("exp.quality", "质量 %d", Int(quality)))
        qualityLabel.font = .systemFont(ofSize: 12)
        slider = NSSlider(value: quality, minValue: qualityRange.lowerBound, maxValue: qualityRange.upperBound, target: nil, action: nil)
        slider.isContinuous = true
        estimateLabel = NSTextField(wrappingLabelWithString: L10n.t("exp.estimating", "预计大小：计算中…"))
        estimateLabel.font = .systemFont(ofSize: 12)
        estimateLabel.textColor = .secondaryLabelColor
        estimateLabel.maximumNumberOfLines = 2
        var initial = ExportOptions.saved
        #if FLIPIC_PRO
        initial.effect = FilmEffect.defaultToken   // 现在开着哪一款，默认就导出带哪一款；没开就是无
        #endif
        options = ExportOptionsView(options: initial, watermarkKey: WatermarkMemory.exportKey, preselectWatermark: preselectWatermark)
        presetControls = EpiczExportPresetUI(store: presetStore, lutStore: lutStore, popup: popup, slider: slider,
                                           options: options, formats: formats.map { title in
            BatchConvert.formats.first { $0.name == title }.flatMap { EpiczExportPreset.Format(rawValue: $0.uti) }
        })
        let q = NSStackView(views: [qualityLabel, slider])
        q.spacing = 8
        qualityLabel.translatesAutoresizingMaskIntoConstraints = false
        qualityLabel.widthAnchor.constraint(equalToConstant: 78).isActive = true
        let sep = NSBox()
        sep.boxType = .separator
        let stack = NSStackView(views: [presetControls.view, popup, q, sep, options, estimateLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        #if FLIPIC_PRO
        let presetButton = NSButton(title: L10n.t("preset.saveAs", "存为预设…"), target: nil, action: nil)
        presetButton.controlSize = .small
        presetButton.bezelStyle = .rounded
        stack.addArrangedSubview(presetButton)
        #endif
        let width = Self.controlsWidth
        for v in [presetControls.view, popup, q, sep, estimateLabel] { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalToConstant: width).isActive = true }
        estimateLabel.preferredMaxLayoutWidth = width
        estimateLabel.heightAnchor.constraint(equalToConstant: 32).isActive = true
        // 左边控件，右边预览（和控件那一列一样高）；新系统上附件区贴着保存面板的左右边，自己留出和面板上半部分一样的边距
        let outer = NSStackView(views: [stack, preview])
        outer.orientation = .horizontal
        outer.alignment = .top
        outer.spacing = Self.columnGap
        outer.edgeInsets = NSEdgeInsets(top: 8, left: Self.sideInset, bottom: 6, right: Self.sideInset)
        preview.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true
        outer.layoutSubtreeIfNeeded()
        outer.frame = NSRect(origin: .zero, size: outer.fittingSize)
        view = outer
        super.init()
        slider.target = self
        slider.action = #selector(sliderMoved(_:))
        popup.target = self
        popup.action = #selector(popupMoved(_:))
        #if FLIPIC_PRO
        presetButton.target = self
        presetButton.action = #selector(saveAsPreset(_:))
        #endif
        self.onChange = onChange
        self.presetControls.onApply = { [weak self] formatIndex, quality in
            guard let self else { return }
            self.popup.selectItem(at: formatIndex)
            self.slider.doubleValue = quality
            self.qualityLabel.stringValue = L10n.f("exp.quality", "质量 %d", Int(quality))
            self.slider.isEnabled = !self.options.isPNG
        }
        options.onChange = { [weak self] in
            self?.confirmedDestination = nil
            self?.preview.scheduleUpdate()
            self?.presetControls.interruptValidationForEdit()
            self?.onChange?()
        }
        preview.inputError = { [weak self] in self?.presetControls.inputError }
        preview.optionsProvider = { [weak self] in self?.options.options ?? ExportOptions() }
        options.watermarkRow.previewSource = { [weak self] in
            guard let self, self.presetControls.confirmationError == nil else { return nil }
            return self.preview.watermarkSource
        }
        preview.encodingProvider = { [weak self] in
            guard let self, let format = BatchConvert.formats.first(where: { $0.name == self.popup.titleOfSelectedItem }) else {
                return nil
            }
            return .init(uti: format.uti, quality: self.slider.doubleValue, batchIndex: nil)
        }
        // 「本次文字」那一行出现或消失：附件的大小跟着变，保存面板会按新的大小排
        options.onLayout = { [weak self] in
            guard let self, let stack = self.view as? NSStackView else { return }
            stack.layoutSubtreeIfNeeded()
            stack.setFrameSize(stack.fittingSize)
        }
        preview.scheduleUpdate()
        if let initialLUT { presetControls.validateInheritedLUT(initialLUT) }
    }

    func focusPresetMenu() {
        presetControls.focusPresetMenu()
    }

    func validateConfirmation() throws {
        do { try presetControls.validateInput() }
        catch { confirmedDestination = nil; throw error }
    }

    var allowsReplacement = true
    var checkDestination: ((URL) throws -> Void)?
    private(set) var confirmedDestination: ImageExporter.ConfirmedDestination?

    func panel(_ sender: Any, validate url: URL) throws {
        confirmedDestination = nil
        try validateConfirmation()
        try checkDestination?(url)
        if let sourceURL { confirmedDestination = try ImageExporter.confirmDestination(url, source: sourceURL, allowReplacement: allowsReplacement) }
    }

    /// 预览用哪张照片：和导出时一样带上旋转、拉直、裁剪
    func setPhoto(url: URL, turns: Int, degrees: Double, crop: Straighten.CropSpec?) {
        sourceURL = url
        preview.setSource(url: url, turns: turns, degrees: degrees, crop: crop)
    }

    private var onChange: (() -> Void)?
    @objc private func sliderMoved(_ s: NSSlider) {
        confirmedDestination = nil
        preview.scheduleUpdate()
        presetControls.interruptValidationForEdit()
        qualityLabel.stringValue = L10n.f("exp.quality", "质量 %d", Int(s.doubleValue))
        onChange?()
    }
    @objc private func popupMoved(_ s: NSPopUpButton) {
        confirmedDestination = nil
        options.isPNG = s.titleOfSelectedItem == "PNG"
        preview.scheduleUpdate()
        presetControls.interruptValidationForEdit()
        onChange?()
    }

    #if FLIPIC_PRO
    /// 「存为预设…」：按现在的格式、质量和选项建一个预设，保存位置是「每次问」
    @objc private func saveAsPreset(_ sender: NSButton) {
        guard (try? validateConfirmation()) != nil, let format = popup.titleOfSelectedItem else { return }
        PresetSaveAs.run(from: sender, format: format, quality: slider.integerValue,
                         options: options.options, destination: PresetDestination(kind: .ask))
    }
    #endif
}

/// 批量转换 / 批量导出对话框的附件：格式、质量、导出选项、保存位置
final class BatchAccessory: NSObject {
    enum Mode { case convert, export, resize }

    let mode: Mode
    private(set) var view: NSView
    let popup = NSPopUpButton(frame: .zero)
    let slider: NSSlider
    let qualityLabel: NSTextField
    let options: ExportOptionsView
    private let presetControls: EpiczExportPresetUI
    /// 右边的预览：用这一批的第一张照片。对话框里控件那一列很高，预览不跟着拉长，固定高度、贴在上面
    let preview: ExportPreviewPane
    static let previewWidth: CGFloat = 300
    private let pathLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var outDir: URL
    /// 为 true 表示默认位置因为原来的盘是存储卡或只读的而改了
    private(set) var redirected: Bool
    private(set) var userChose = false
    private let source: URL?
    private var appliedPresetFormatIndex: Int?
    /// 装着这个附件的对话框（水印那一行高度变了要让它重新排）
    weak var alert: NSAlert?

    private var folderPrefix: String { mode == .convert ? "Converted" : "Exported" }

    init(source: URL?, formatIndex: Int, quality: Double, mode: Mode = .convert, directory: URL? = nil,
         preselectWatermark: Bool = false, presetStore: EpiczExportPresetStore = .shared,
         lutStore: @escaping EpiczExportPresetUI.LUTStoreProvider = { try EpiczLUTStore.applicationSupport() }) {
        let quality = EpiczExportPresetUI.initialQuality(quality)
        let qualityRange = EpiczExportPreset.qualityRange
        let lutStore = EpiczExportPresetUI.debugLUTStore ?? lutStore
        preview = ExportPreviewPane(width: Self.previewWidth, height: 240, lutStoreProvider: lutStore)
        self.mode = mode
        self.source = source
        popup.addItems(withTitles: BatchConvert.formats.map(\.name))
        popup.selectItem(at: BatchConvert.formats.indices.contains(formatIndex) ? formatIndex : -1)
        qualityLabel = NSTextField(labelWithString: L10n.f("bc.quality", "质量 %d", Int(quality)))
        qualityLabel.font = .systemFont(ofSize: 12)
        slider = NSSlider(value: quality, minValue: qualityRange.lowerBound, maxValue: qualityRange.upperBound, target: nil, action: nil)
        var initial = ExportOptions.saved
        #if FLIPIC_PRO
        initial.effect = FilmEffect.defaultToken
        #endif
        let wmKey = mode == .convert ? WatermarkMemory.batchKey : WatermarkMemory.exportKey
        options = ExportOptionsView(options: initial, watermarkKey: wmKey, preselectWatermark: preselectWatermark)
        presetControls = EpiczExportPresetUI(store: presetStore, lutStore: lutStore, popup: popup, slider: slider,
                                           options: options, formats: BatchConvert.formats.map {
            EpiczExportPreset.Format(rawValue: $0.uti)
        })
        let prefix = mode == .convert ? "Converted" : "Exported"
        if let source, BatchConvert.formats.indices.contains(formatIndex) {
            let d = BatchConvert.defaultOutputFolder(for: source, ext: BatchConvert.formats[formatIndex].ext, prefix: prefix)
            outDir = d.url
            redirected = d.redirected
        } else {
            outDir = directory ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            userChose = directory != nil
            redirected = false
        }
        view = NSView()
        super.init()
        slider.target = self; slider.action = #selector(sliderMoved(_:))
        popup.target = self; popup.action = #selector(formatMoved(_:))
        let q = NSStackView(views: [qualityLabel, slider])
        q.spacing = 8
        qualityLabel.translatesAutoresizingMaskIntoConstraints = false
        qualityLabel.widthAnchor.constraint(equalToConstant: 78).isActive = true
        let sep1 = NSBox(), sep2 = NSBox()
        sep1.boxType = .separator; sep2.boxType = .separator

        let saveTitle = NSTextField(labelWithString: L10n.t("bc.saveTo", "保存到"))
        saveTitle.font = .systemFont(ofSize: 12)
        pathLabel.font = .systemFont(ofSize: 12)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let choose = NSButton(title: L10n.t("bc.choose", "选择…"), target: self, action: #selector(chooseFolder))
        choose.controlSize = .small
        choose.bezelStyle = .rounded
        let pathRow = NSStackView(views: [saveTitle, pathLabel, choose])
        pathRow.spacing = 8
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.maximumNumberOfLines = 3

        let stack = NSStackView(views: [presetControls.view, popup, q, sep1, options, sep2, pathRow, noteLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        #if FLIPIC_PRO
        let presetButton = NSButton(title: L10n.t("preset.saveAs", "存为预设…"), target: self, action: #selector(saveAsPreset(_:)))
        presetButton.controlSize = .small
        presetButton.bezelStyle = .rounded
        stack.addArrangedSubview(presetButton)
        #endif
        let width: CGFloat = 340
        for v in [presetControls.view, popup, q, sep1, sep2, pathRow, noteLabel] { v.translatesAutoresizingMaskIntoConstraints = false; v.widthAnchor.constraint(equalToConstant: width).isActive = true }
        noteLabel.preferredMaxLayoutWidth = width
        noteLabel.heightAnchor.constraint(equalToConstant: 44).isActive = true
        refresh()
        // 左边控件，右边预览（和控件那一列一样高）
        let outer = NSStackView(views: source == nil ? [stack] : [stack, preview])
        outer.orientation = .horizontal
        outer.alignment = .top
        outer.spacing = 24
        outer.layoutSubtreeIfNeeded()
        outer.frame = NSRect(origin: .zero, size: outer.fittingSize)
        view = outer
        formatMoved(popup)
        presetControls.onApply = { [weak self] formatIndex, quality in
            guard let self else { return }
            self.appliedPresetFormatIndex = formatIndex
            self.popup.selectItem(at: formatIndex)
            self.slider.doubleValue = quality
            self.sliderMoved(self.slider)
            self.formatMoved(self.popup)
        }
        presetControls.onValidationChange = { [weak self] _ in self?.refresh() }
        preview.inputError = { [weak self] in self?.presetControls.inputError }
        preview.optionsProvider = { [weak self] in self?.options.options ?? ExportOptions() }
        options.watermarkRow.previewSource = { [weak self] in
            guard let self, self.presetControls.confirmationError == nil else { return nil }
            return self.preview.watermarkSource
        }
        preview.encodingProvider = { [weak self] in
            guard let self, BatchConvert.formats.indices.contains(self.formatIndex) else { return nil }
            return .init(uti: BatchConvert.formats[self.formatIndex].uti, quality: self.slider.doubleValue, batchIndex: 1)
        }
        options.onChange = { [weak self] in
            self?.preview.scheduleUpdate()
            self?.presetControls.interruptValidationForEdit()
            self?.refresh()
        }
        if let source { preview.setSource(url: source) }
        // 「本次文字」那一行出现或消失：附件和对话框的大小跟着变
        options.onLayout = { [weak self] in
            guard let self, let stack = self.view as? NSStackView else { return }
            stack.layoutSubtreeIfNeeded()
            stack.setFrameSize(stack.fittingSize)
            self.alert?.layout()
        }
    }

    var formatIndex: Int { popup.indexOfSelectedItem }
    private var shouldReencode: Bool {
        guard BatchConvert.formats.indices.contains(formatIndex) else { return false }
        return mode != .convert || (appliedPresetFormatIndex == formatIndex && ImageExporter.isLossy(BatchConvert.formats[formatIndex].uti))
    }

    var settings: BatchConvert.Settings {
        get throws {
            guard BatchConvert.formats.indices.contains(formatIndex) else { throw ExportConfirmationError.invalidFormat }
            if let error = presetControls.inputError { throw error }
            let f = BatchConvert.formats[formatIndex]
            return BatchConvert.Settings(uti: f.uti, ext: f.ext, quality: slider.doubleValue, options: options.options, outDir: outDir,
                                         forceReencode: shouldReencode)
        }
    }

    func confirmedSettings() throws -> BatchConvert.Settings {
        try presetControls.validateInput()
        return try settings
    }

    fileprivate func validateInheritedLUT(_ lut: EpiczExportPreset.LUT) {
        presetControls.validateInheritedLUT(lut)
    }

    func focusPresetMenu() {
        presetControls.focusPresetMenu()
    }

    fileprivate func refresh() {
        pathLabel.stringValue = (outDir.path as NSString).abbreviatingWithTildeInPath
        pathLabel.toolTip = outDir.path
        let error = presetControls.inputError
        alert?.buttons.first?.isEnabled = (source != nil || userChose) && presetControls.confirmationError == nil && error == nil
        noteLabel.textColor = error == nil ? .secondaryLabelColor : .systemRed
        if let error { noteLabel.stringValue = error.localizedDescription; return }
        guard BatchConvert.formats.indices.contains(formatIndex) else { return }
        let ext = BatchConvert.formats[formatIndex].ext
        if source == nil {
            noteLabel.stringValue = L10n.t("photoLibrary.batch.collision", "同名文件将自动编号。")
        } else if mode == .convert {
            var note = redirected && !userChose
                ? L10n.t("bc.cardNote", "原照片在存储卡或只读的盘上，默认存到「图片」文件夹，不往那个盘里写。")
                : L10n.f("bc.defaultNote", "默认放在原照片旁边的 Converted-%@ 文件夹，同名文件不会被覆盖。", ext)
            let current = options.options
            let reencodesSameFormat = shouldReencode || current.effect != nil || current.watermark != nil
                || current.border != nil || !current.keepMetadata || current.stripSerial
            note += " " + (reencodesSameFormat
                ? L10n.t("bc.reencodeNote", "同格式的静态照片也会重新编码。")
                : L10n.t("bc.sameNote", "已经是这个格式的照片，没设限制时会跳过。"))
            noteLabel.stringValue = note
        } else {
            noteLabel.stringValue = redirected && !userChose
                ? L10n.t("bc.cardNote", "原照片在存储卡或只读的盘上，默认存到「图片」文件夹，不往那个盘里写。")
                : L10n.f("exp.batch.defaultNote", "默认放在原照片旁边的 Exported-%@ 文件夹，同名文件不会被覆盖。", ext)
        }
    }

    #if FLIPIC_PRO
    /// 现在的输出位置对应的预设保存位置：默认的「原照片旁的 Converted-…」是子文件夹，自己选的是固定文件夹，存储卡改放「图片」的是每次问
    var presetDestination: PresetDestination {
        if userChose { return PresetDestination(kind: .fixed, path: outDir.path) }
        if redirected { return PresetDestination(kind: .ask) }
        return PresetDestination(kind: .subfolder, subfolder: outDir.lastPathComponent)
    }

    @objc private func saveAsPreset(_ sender: NSButton) {
        guard (try? confirmedSettings()) != nil else { return }
        PresetSaveAs.run(from: sender, format: BatchConvert.formats[formatIndex].name, quality: Int(slider.doubleValue),
                         options: options.options, destination: presetDestination)
    }
    #endif

    /// 自测用：当作用户在选择面板里选了这个文件夹
    func debugChoose(_ url: URL) { outDir = url; userChose = true; refresh() }

    @objc private func sliderMoved(_ s: NSSlider) {
        preview.scheduleUpdate()
        presetControls.interruptValidationForEdit()
        qualityLabel.stringValue = L10n.f("bc.quality", "质量 %d", Int(s.doubleValue))
    }

    @objc private func formatMoved(_ s: NSPopUpButton) {
        defer { preview.scheduleUpdate() }
        presetControls.interruptValidationForEdit()
        let selectedIndex = s.indexOfSelectedItem
        if appliedPresetFormatIndex != selectedIndex { appliedPresetFormatIndex = nil }
        guard BatchConvert.formats.indices.contains(selectedIndex) else { slider.isEnabled = false; refresh(); return }
        let png = BatchConvert.formats[selectedIndex].uti == UTType.png.identifier
        slider.isEnabled = !png
        options.isPNG = png
        if !userChose, let source {
            let d = BatchConvert.defaultOutputFolder(for: source, ext: BatchConvert.formats[selectedIndex].ext, prefix: folderPrefix)
            outDir = d.url
            redirected = d.redirected
        }
        refresh()
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("bc.choosePrompt", "选择")
        panel.directoryURL = outDir.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outDir = url
        userChose = true
        refresh()
    }
}

/// 看图窗口与工作台共用的批量导出 / 批量转换弹窗与后台执行器
enum BatchExportUI {
    static let exportFormats: [(name: String, uti: UTType, ext: String)] = [
        ("JPEG", .jpeg, "jpg"), ("PNG", .png, "png"), ("HEIC", .heic, "heic"),
    ]

    /// 测试用：拦截弹窗并直接返回要执行的设置（nil 表示取消）
    static var debugBatchHandler: ((_ urls: [URL], _ mode: BatchAccessory.Mode, _ acc: BatchAccessory) -> BatchConvert.Settings?)?
    /// 测试用：最近一次批量执行的小结
    static var debugLastSummary: BatchConvert.Summary?
    /// 测试用：跳过完成后的结果弹窗，避免阻塞自动测试
    static var debugSkipDoneAlert = false

    static func buildAlert(source: URL?, count: Int, picked: Bool, mode: BatchAccessory.Mode = .convert,
                           directory: URL? = nil, initialLUT: EpiczExportPreset.LUT? = nil,
                           preselectWatermark: Bool = false) -> (NSAlert, BatchAccessory) {
        let alert = NSAlert()
        let d = UserDefaults.standard
        let fmtKey = mode == .convert ? "batch.format" : "export.format"
        let qualKey = mode == .convert ? "batch.quality" : "export.quality"
        switch mode {
        case .convert:
            alert.messageText = L10n.t("bc.title", "批量转换格式")
            alert.informativeText = picked ? L10n.f("bc.info.picked", "将转换选中的 %d 张照片。", count)
                : L10n.f("bc.info.shown", "将转换当前显示的 %d 张照片。", count)
        case .export:
            alert.messageText = L10n.t("exp.batch.title", "批量导出")
            alert.informativeText = L10n.f("exp.batch.info", "将按以下设置导出选中的 %d 张照片。", count)
        case .resize:
            alert.messageText = L10n.t("exp.batch.resizeTitle", "批量调整尺寸")
            alert.informativeText = L10n.f("exp.batch.resizeInfo", "填长边的像素数，批量导出选中的 %d 张照片，原图不变。", count)
        }
        let acc = BatchAccessory(source: source, formatIndex: d.integer(forKey: fmtKey),
                                 quality: d.object(forKey: qualKey) as? Double ?? 85, mode: mode, directory: directory,
                                 preselectWatermark: preselectWatermark)
        alert.accessoryView = acc.view
        acc.alert = alert
        if mode == .resize { acc.options.focusLongEdge() }
        alert.addButton(withTitle: mode == .convert ? L10n.t("bc.start", "开始转换") : L10n.t("exp.batch.start", "开始导出"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        acc.refresh()
        if let initialLUT { acc.validateInheritedLUT(initialLUT) }
        return (alert, acc)
    }

    static func promptAndRun(urls: [URL], picked: Bool, mode: BatchAccessory.Mode, in window: NSWindow,
                             initialLUT: EpiczExportPreset.LUT? = nil, focusPresets: Bool = false, preselectWatermark: Bool = false,
                             setProcessing: @escaping (Bool) -> Void, onComplete: ((BatchConvert.Summary) -> Void)? = nil) {
        guard let first = urls.first else { return }
        let (alert, acc) = buildAlert(source: first, count: urls.count, picked: picked, mode: mode, initialLUT: initialLUT,
                                     preselectWatermark: preselectWatermark)
        let settings: BatchConvert.Settings
        if let hook = debugBatchHandler {
            let selection = hook(urls, mode, acc)
            acc.preview.cancel()
            guard let s = selection else { return }
            settings = s
        } else {
            let focusTimer = focusPresets ? Timer(timeInterval: 0, repeats: false) { [weak acc] _ in
                acc?.focusPresetMenu()
            } : nil
            if let focusTimer { RunLoop.main.add(focusTimer, forMode: .modalPanel) }
            while true {
                let response = alert.runModal()
                focusTimer?.invalidate()
                acc.preview.cancel()
                guard response == .alertFirstButtonReturn else { return }
                do {
                    settings = try acc.confirmedSettings()
                    break
                } catch {
                    NSAlert(error: error).runModal()
                    acc.preview.resume()
                }
            }
            ExportOptions.saved = settings.options
            acc.options.watermarkRow.rememberChoice()
            let fmtKey = mode == .convert ? "batch.format" : "export.format"
            let qualKey = mode == .convert ? "batch.quality" : "export.quality"
            UserDefaults.standard.set(acc.formatIndex, forKey: fmtKey)
            UserDefaults.standard.set(settings.quality, forKey: qualKey)
        }
        runBatch(urls: urls, settings: settings, in: window, exported: mode != .convert,
                 setProcessing: setProcessing, onComplete: onComplete)
    }

    /// 后台逐张转换 / 导出，窗口上挂一个带进度和「取消」的 sheet；完成后弹出小结
    static func runBatch(urls: [URL], settings: BatchConvert.Settings, in window: NSWindow,
                         exported: Bool = false, summaryNote: String? = nil,
                         setProcessing: @escaping (Bool) -> Void, onComplete: ((BatchConvert.Summary) -> Void)? = nil) {
        setProcessing(true)
        ViewerViewController.folderWrites.enter()
        let progress = NSAlert()
        let progressKey = exported ? "exp.batch.progress" : "bc.progress"
        let progressFallback = exported ? "正在导出 %1$d / %2$d" : "正在转换 %1$d / %2$d"
        progress.messageText = L10n.f(progressKey, progressFallback, 0, urls.count)
        progress.informativeText = " "
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 14))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = Double(urls.count)
        progress.accessoryView = bar
        progress.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        let cancelled = AtomicFlag()
        var finished = false
        var sheetShown = false
        // 极短的批量导出（几张小图 < 0.15s）不闪一下进度条，也避免 macOS beginSheetModal 进场动画未结束时 endSheet 失效导致 sheet 卡住窗口
        let showSheet = DispatchWorkItem {
            guard !finished else { return }
            sheetShown = true
            progress.beginSheetModal(for: window) { _ in
                if !finished { cancelled.set() }
                if finished && debugSkipDoneAlert { window.makeKey() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: showSheet)
        DispatchQueue.global(qos: .userInitiated).async {
            let sum = BatchConvert.run(urls, settings: settings, isCancelled: { cancelled.isSet }) { done in
                DispatchQueue.main.async {
                    bar.doubleValue = Double(done)
                    progress.messageText = L10n.f(progressKey, progressFallback, done, urls.count)
                }
            }
            DispatchQueue.main.async {
                finished = true
                showSheet.cancel()
                if sheetShown {
                    if let sheet = window.attachedSheet {
                        window.endSheet(sheet, returnCode: .OK)
                    } else if let parent = progress.window.sheetParent {
                        parent.endSheet(progress.window, returnCode: .OK)
                    }
                    window.makeKey()
                }
                setProcessing(false)
                ViewerViewController.folderWrites.leave()
                debugLastSummary = sum
                onComplete?(sum)
                guard !debugSkipDoneAlert else { return }
                let done = NSAlert()
                if sum.outputDirectoryChanged {
                    done.alertStyle = .warning
                    done.messageText = L10n.t("bc.outputDirectoryChangedTitle", "输出文件夹已变更")
                } else if exported {
                    done.messageText = sum.cancelled ? L10n.t("exp.batch.cancelledTitle", "导出已取消") : L10n.t("exp.batch.doneTitle", "导出完成")
                } else {
                    done.messageText = sum.cancelled ? L10n.t("bc.cancelledTitle", "转换已取消") : L10n.t("bc.doneTitle", "转换完成")
                }
                done.informativeText = BatchConvert.message(sum, limit: settings.options.maxBytes, exported: exported) + (summaryNote.map { "\n" + $0 } ?? "")
                done.addButton(withTitle: L10n.t("bc.ok", "好"))
                if !sum.outputs.isEmpty { done.addButton(withTitle: L10n.t("bc.reveal", "在访达中显示")) }
                done.beginSheetModal(for: window) { resp in
                    if resp == .alertSecondButtonReturn, let first = sum.outputs.first {
                        NSWorkspace.shared.activateFileViewerSelecting([first])
                    }
                }
            }
        }
    }
}
