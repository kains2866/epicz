import AppKit
import ImageIO

/// EXIF 变量模板批量重命名：
/// 支持 {date}（拍摄日期 yyyyMMdd）、{time}（拍摄时间 HHmmss）、{camera}（相机型号）、{focal}（焦距 如 35mm）、
/// {name}（原主文件名）、{seq}（3 位序号 001）、{seq4}（4 位序号 0001）。
/// 兼容旧用法：模板里没有花括号时（例如直接填「东京旅行」），自动按「东京旅行-{seq}」重命名
enum BatchRenameEngine {
    struct Meta {
        var date: String
        var time: String
        var camera: String
        var focal: String
    }

    static let presets: [(titleKey: String, titleDefault: String, template: String)] = [
        ("br.preset.prefix", "前缀-001", "{prefix}-{seq}"),
        ("br.preset.dateSeq", "日期_序号", "{date}_{seq}"),
        ("br.preset.dateTimeCam", "日期_时间_相机_序号", "{date}_{time}_{camera}_{seq}"),
        ("br.preset.camFocal", "相机_焦距_序号", "{camera}_{focal}_{seq}"),
        ("br.preset.nameSeq", "原名_序号", "{name}_{seq}"),
    ]

    /// 读一次文件头取拍摄日期/时间/相机/焦距，缺项安全回落到文件修改时间或空串
    static func readMeta(url: URL, fallbackDate: Date? = nil) -> Meta {
        var dt: Date?
        var camera = ""
        var focal = ""
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            if let raw = ExifReader.captureDate(exif) {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy:MM:dd HH:mm:ss"
                dt = f.date(from: raw)
            }
            if let model = (tiff?[kCGImagePropertyTIFFModel as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                camera = sanitizeToken(model)
            }
            if let fl = exif?[kCGImagePropertyExifFocalLength as String] as? Double, fl > 0 {
                focal = fl < 10 ? String(format: "%.1fmm", fl) : String(format: "%.0fmm", fl)
            }
        }
        let usedDate = dt ?? fallbackDate
            ?? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
            ?? Date()
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyyMMdd"
        let tf = DateFormatter(); tf.locale = Locale(identifier: "en_US_POSIX"); tf.dateFormat = "HHmmss"
        return Meta(date: df.string(from: usedDate), time: tf.string(from: usedDate), camera: camera, focal: focal)
    }

    static func sanitizeToken(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\*?\"<>|\r\n\t")
        let cleaned = s.unicodeScalars.map { bad.contains($0) ? "-" : String($0) }.joined()
        return cleaned.replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ ."))
    }

    /// 按模板生成不含扩展名的文件名；兼容纯前缀（不含 `{` 自动追加 `-{seq}`）
    static func expand(template raw: String, url: URL, seq: Int, meta: Meta? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let tpl = trimmed.contains("{") ? trimmed : "\(trimmed)-{seq}"
        let needsMeta = tpl.lowercased().contains("{date}") || tpl.lowercased().contains("{time}")
            || tpl.lowercased().contains("{camera}") || tpl.lowercased().contains("{focal}")
        let m = needsMeta ? (meta ?? readMeta(url: url)) : Meta(date: "", time: "", camera: "", focal: "")
        let stem = url.deletingPathExtension().lastPathComponent
        var out = ""
        var rest = Substring(tpl)
        while let open = rest.firstIndex(of: "{") {
            out += rest[rest.startIndex..<open]
            let after = rest[rest.index(after: open)...]
            if let close = after.firstIndex(of: "}") {
                switch after[after.startIndex..<close].lowercased() {
                case "date": out += m.date
                case "time": out += m.time
                case "camera": out += m.camera
                case "focal": out += m.focal
                case "name": out += stem
                case "seq": out += String(format: "%03ld", max(0, seq))
                case "seq4": out += String(format: "%04ld", max(0, seq))
                default: out += "{" + after[after.startIndex..<close] + "}"
                }
                rest = after[after.index(after: close)...]
            } else {
                out += rest[open...]
                rest = ""
            }
        }
        out += rest
        // 清理缺项变量（比如截图没有相机/焦距）留下的连续下划线/连字符
        let sanitized = sanitizeToken(out)
            .replacingOccurrences(of: #"_{2,}"#, with: "_", options: .regularExpression)
            .replacingOccurrences(of: #"-{2,}"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_ ."))
        return sanitized.isEmpty ? String(format: "%03ld", max(0, seq)) : sanitized
    }

    typealias Group = [RawFileSafety.FileMove]
    typealias Review = [URL: [URL: RawFileSafety.FileIdentity]]

    // Freeze the eligible companion set before the dialog. The move plan is checked again at execution.
    static func review(_ items: [ImageItem]) -> Review {
        var result = Review()
        let selected = Set(items.map(\.url))
        for (parent, group) in Dictionary(grouping: items, by: { RawFileSafety.parent(of: $0.url) }) {
            guard let directory = RawFileSafety.Directory(at: parent) else { continue }
            for item in group {
                let url = item.url
                var files = ViewerViewController.companions(of: url).filter { !RawFileSafety.isSidecar($0) }
                if let side = directory.sidecar(for: url), RawFileSafety.pathExists(side) { files.append(side) }
                let identities = RawFileSafety.FileIdentity.snapshot([url] + files)
                guard identities.count == files.count + 1, let stamp = item.thumbnailStamp,
                      stamp == FolderWatcher.stamp(of: url) else { continue }
                result[url] = identities
            }
        }
        // A selected MOV must agree with the snapshot of its owning still.
        for (owner, members) in result {
            for (file, identity) in members where file != owner && selected.contains(file) {
                if result[file]?[file]?.matchesSnapshot(identity) != true { result[owner] = nil }
            }
        }
        return result
    }

    #if DEBUG
    // Older self-tests construct items with URLs alone. Read real fixture versions before planning.
    static func execute(items: [ImageItem], template: String, startSeq: Int, known: [URL] = []) -> Outcome {
        var fixtures = items
        for i in fixtures.indices where fixtures[i].thumbnailStamp == nil {
            guard let stamp = FolderWatcher.stamp(of: fixtures[i].url) else { continue }
            fixtures[i].modified = stamp.modified
            fixtures[i].fileSize = stamp.size
            fixtures[i].fileID = stamp.fileID
            fixtures[i].changed = stamp.changed
        }
        return execute(items: fixtures, template: template, startSeq: startSeq, known: known, reviewed: review(fixtures))
    }
    #endif
    struct Outcome {
        var newNameMap: [URL: String] = [:]
        var selectionGroups = Review()
        var renamed: Int { newNameMap.count }
        var undoGroups: [Group] = []
        var blockedReason: String?
        private(set) var rejected: Set<URL> = []
        var failed: Int { rejected.count }

        mutating func reject(_ url: URL, because error: Error) {
            rejected.insert(url)
            if blockedReason == nil || (error as? RawFileSafety.MoveError)?.remaining.isEmpty == false {
                blockedReason = error.localizedDescription
            }
        }
    }

    static func undo(_ groups: [Group], migrateMark: (URL, URL) -> Bool = CardMarks.rename(from:to:)) -> Outcome {
        var result = Outcome()
        for group in groups.reversed() {
            guard let main = group.first else { continue }
            do {
                let reversed = try ViewerViewController.renamePhoto(from: main.destination, to: main.source,
                                                                   known: [], reversing: group, migrateMark: migrateMark)
                result.newNameMap[main.destination] = main.source.lastPathComponent
                result.selectionGroups[main.destination] = Dictionary(uniqueKeysWithValues: reversed.map { ($0.destination, $0.identity) })
            } catch {
                result.reject(main.destination, because: error)
                let rolledBack = (error as? RawFileSafety.MoveError)?.rolledBack ?? [:]
                result.undoGroups.append(group.map { member in
                    guard let identity = rolledBack[member.destination], member.identity.isSameFile(as: identity) else { return member }
                    return .init(source: member.source, destination: member.destination, identity: identity)
                })
            }
        }
        result.undoGroups.reverse()
        return result
    }

    struct ExistingNames {
        private let names: Set<String>
        private let caseInsensitive: Bool

        init(in directory: URL) {
            let insensitive = (try? directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames == false
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            caseInsensitive = insensitive
            names = Set(entries.map { insensitive ? $0.lowercased() : $0 })
        }

        func contains(_ name: String) -> Bool { names.contains(caseInsensitive ? name.lowercased() : name) }
    }

    static func plan(items: [ImageItem], template: String, startSeq: Int, known: [URL] = [],
                     sampleMetas: [Meta] = [], occupied: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) })
        -> [(source: URL, destination: URL)] {
        let knownGroups = Dictionary(grouping: known + items.map(\.url), by: RawFileSafety.GroupKey.init)
        let selected = Set(items.map(\.url))
        var planned: [(source: URL, destination: URL)] = []
        var reserved = Set<String>()
        var seq = startSeq
        for (index, item) in items.enumerated() {
            let folderURL = item.url.deletingLastPathComponent()
            let ext = item.url.pathExtension
            if ext.lowercased() == "mov", let group = knownGroups[RawFileSafety.GroupKey(item.url)],
               group.contains(where: { selected.contains($0) && LivePhoto.movie(for: $0) == item.url }) {
                continue // The selected still owns this move, regardless of filmstrip order.
            }
            let meta = sampleMetas.indices.contains(index) ? sampleMetas[index] : readMeta(url: item.url, fallbackDate: item.modified)
            let initial = expand(template: template, url: item.url, seq: seq, meta: meta)
            var base = initial
            var candidate = ext.isEmpty ? base : "\(base).\(ext)"
            var suffix = 2
            while candidate != item.url.lastPathComponent,
                  occupied(folderURL.appendingPathComponent(candidate)) || reserved.contains(candidate.lowercased()) {
                // While typing, a malformed token can contain "{seq}" without expanding it.
                let next = suffix == 2 ? expand(template: template, url: item.url, seq: seq + 1, meta: meta) : base
                if next != base {
                    seq += 1
                    base = next
                } else {
                    base = "\(initial)-\(suffix)"
                    suffix += 1
                }
                candidate = ext.isEmpty ? base : "\(base).\(ext)"
            }
            reserved.insert(candidate.lowercased())
            planned.append((item.url, folderURL.appendingPathComponent(candidate)))
            seq += 1
        }
        return planned
    }

    static func execute(items: [ImageItem], template: String, startSeq: Int, known: [URL] = [], reviewed: Review) -> Outcome {
        var result = Outcome()
        guard (0...Int(Int32.max)).contains(startSeq) else {
            for item in items { result.reject(item.url, because: RawFileSafety.safetyError(invalidStart)) }
            return result
        }
        let knownGroups = Dictionary(grouping: known + items.map(\.url), by: RawFileSafety.GroupKey.init)
        for (source, destination) in plan(items: items, template: template, startSeq: startSeq, known: known) {
            let related = knownGroups[RawFileSafety.GroupKey(source)] ?? []
            do {
                guard let expected = reviewed[source] else { throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage) }
                if source.lastPathComponent == destination.lastPathComponent { result.selectionGroups[source] = expected; continue }
                let group = try ViewerViewController.renamePhoto(from: source, to: destination, known: related, expected: expected)
                result.undoGroups.append(group)
                result.newNameMap[source] = destination.lastPathComponent
                result.selectionGroups[source] = Dictionary(uniqueKeysWithValues: group.map { ($0.destination, $0.identity) })
            } catch {
                result.reject(source, because: error)
            }
        }
        return result
    }

    static var invalidStart: String { L10n.t("br.invalidStart", "起始编号须为 0 到 2147483647 之间的整数。") }
}

/// 批量重命名弹窗的附件视图：模板预设、模板输入、起始编号、前 3 张实时预览
final class BatchRenameAccessory: NSView, NSTextFieldDelegate {
    let presetPopup = NSPopUpButton(frame: .zero)
    let templateField = NSTextField(string: "")
    let startField = NSTextField(string: "1")
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let sampleItems: [ImageItem]
    private let sampleMetas: [BatchRenameEngine.Meta]
    private let folderName: String
    private let existingNames: BatchRenameEngine.ExistingNames?
    weak var confirmButton: NSButton? { didSet { refreshPreview() } }

    init(items: [ImageItem], folderName: String, sampleMetas: [BatchRenameEngine.Meta],
         existingNames: BatchRenameEngine.ExistingNames? = nil) {
        self.sampleItems = Array(items.prefix(3))
        self.sampleMetas = sampleMetas
        self.folderName = folderName
        self.existingNames = existingNames ?? items.first.map { .init(in: $0.url.deletingLastPathComponent()) }
        super.init(frame: NSRect(x: 0, y: 0, width: 410, height: 158))
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    var templateText: String { templateField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var startNumber: Int? {
        guard let value = Int32(startField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 0 else { return nil }
        return Int(value)
    }

    private func build() {
        for p in BatchRenameEngine.presets {
            presetPopup.addItem(withTitle: L10n.t(p.titleKey, p.titleDefault))
        }
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)

        templateField.stringValue = folderName
        templateField.placeholderString = L10n.t("br.tplPlaceholder", "前缀或模板，如 {date}_{camera}_{seq}")
        templateField.delegate = self
        templateField.translatesAutoresizingMaskIntoConstraints = false
        templateField.widthAnchor.constraint(equalToConstant: 240).isActive = true

        startField.alignment = .right
        startField.delegate = self
        startField.translatesAutoresizingMaskIntoConstraints = false
        startField.widthAnchor.constraint(equalToConstant: 56).isActive = true

        let lbl: (String) -> NSTextField = { s in
            let f = NSTextField(labelWithString: s)
            f.font = .systemFont(ofSize: 12)
            return f
        }
        let r1 = NSStackView(views: [lbl(L10n.t("br.preset", "常用")), presetPopup, lbl(L10n.t("br.start", "起始")), startField])
        r1.spacing = 8; r1.alignment = .centerY
        let r2 = NSStackView(views: [lbl(L10n.t("br.template", "模板")), templateField])
        r2.spacing = 8; r2.alignment = .centerY

        let hint = NSTextField(wrappingLabelWithString: L10n.t("br.tokens",
            "可用变量：{date} 日期、{time} 时间、{camera} 相机、{focal} 焦距、{name} 原名、{seq} 序号"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 394

        previewLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewLabel.textColor = .labelColor
        previewLabel.maximumNumberOfLines = 4
        previewLabel.preferredMaxLayoutWidth = 394

        let stack = NSStackView(views: [r1, r2, hint, previewLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
        refreshPreview()
    }

    @objc private func presetChanged() {
        let i = presetPopup.indexOfSelectedItem
        guard BatchRenameEngine.presets.indices.contains(i) else { return }
        let raw = BatchRenameEngine.presets[i].template
        templateField.stringValue = raw.replacingOccurrences(of: "{prefix}", with: folderName)
        refreshPreview()
    }

    func controlTextDidChange(_ obj: Notification) { refreshPreview() }

    private func refreshPreview() {
        let tpl = templateText
        confirmButton?.isEnabled = startNumber != nil && !tpl.isEmpty
        guard let start = startNumber else {
            previewLabel.textColor = .systemRed
            previewLabel.stringValue = BatchRenameEngine.invalidStart
            return
        }
        previewLabel.textColor = .labelColor
        guard !tpl.isEmpty else { previewLabel.stringValue = ""; return }
        let plan = BatchRenameEngine.plan(items: sampleItems, template: tpl, startSeq: start,
                                          sampleMetas: sampleMetas) { self.existingNames?.contains($0.lastPathComponent) == true }
        let lines = plan.map { "\($0.source.lastPathComponent)  →  \($0.destination.lastPathComponent)" }
        previewLabel.stringValue = lines.joined(separator: "\n")
    }
}
