import AppKit

/// Keep shortcuts as selectable, searchable text, including user-assigned combinations.
final class HelpLayoutManager: NSLayoutManager {
    private static let key = NSAttributedString.Key("epicz.helpKey")
    private static let fixedKeys = try! NSRegularExpression(pattern: #"Esc\b|[⌃⌥⇧⌘]+(?:[A-Za-z0-9=\-←→/](?:–9)?)?|[↩←→↑↓␣⌫]|(?<=↩ / )X"#)

    override func drawBackground(forGlyphRange range: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, let container = textContainers.first else { return }
        storage.enumerateAttribute(Self.key, in: characterRange(forGlyphRange: range, actualGlyphRange: nil)) { value, chars, _ in
            guard value != nil else { return }
            let glyphs = self.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            var rect = self.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
            rect = rect.insetBy(dx: -1, dy: -1).integral
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            Theme.overlay(0.11).setFill()
            path.fill()
            Theme.overlay(0.22).setStroke()
            path.lineWidth = 0.75
            path.stroke()
        }
        super.drawBackground(forGlyphRange: range, at: origin)
    }

    static func line(_ string: String, shortcut: Bool = false, indent: CGFloat = 0) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        style.lineSpacing = 4
        style.paragraphSpacing = 7
        let result = NSMutableAttributedString(string: string + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
        ])
        func cap(_ range: NSRange) {
            let name = (string as NSString).substring(with: range).replacingOccurrences(of: " ", with: "\u{a0}")
            result.replaceCharacters(in: range, with: "\u{a0}" + name + "\u{a0}")
            result.addAttributes([key: true, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)],
                                 range: NSRange(location: range.location, length: range.length + 2))
        }
        if shortcut, let split = string.range(of: "   ") {
            let names = string[..<split.lowerBound].components(separatedBy: "  ")
            let width = names.reduce(CGFloat.zero) { total, name in
                total + (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width + 16
            }
            style.headIndent = indent + min(176, max(68, ceil(width)))
            style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            result.replaceCharacters(in: NSRange(split, in: string), with: "\t")
            var end = string[..<split.lowerBound].utf16.count
            for name in names.reversed() {
                end -= name.utf16.count
                cap(NSRange(location: end, length: name.utf16.count))
                end -= 2
            }
        } else {
            // Fixed shortcuts embedded in localized instructions.
            for match in fixedKeys.matches(in: string, range: NSRange(string.startIndex..., in: string)).reversed() {
                cap(match.range)
            }
        }
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return result
    }

    @MainActor static func menuView(_ lines: [String]) -> NSView {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 330, height: 1))
        text.textContainer?.replaceLayoutManager(HelpLayoutManager())
        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 10)
        for row in lines {
            text.textStorage?.append(line(row, shortcut: true))
        }
        text.sizeToFit()
        return text
    }
}

enum ContextHelp {
    case empty, desk, search, gallery
    case slideshow(library: Bool)
    case commands([String])
    case compare, beforeAfter, crop
    case edit([ShortcutAction])
    case video(library: Bool, gallery: Bool = true)
    case browse([ShortcutAction], multiple: Bool, canRate: Bool, gallery: Bool = true)

    static var title: String { L10n.t("guide.context", "当前操作") }
    static var guide: String { L10n.t("guide.title", "使用指南") }
    static var projectSteps: String {
        L10n.t("guide.desk", "点 + 添加文件夹。双击左侧项目或点铅笔修改分组、颜色和项目状态。选照片点「打开」，评星或标记后回到工作台点 ↻ 刷新进度。")
    }

    static var gallerySteps: [String] {
        [
            L10n.t("guide.galleryLayout", "「完整显示」保留整张照片，「铺满格子」会裁去缩略图边缘。"),
            L10n.t("guide.gallerySelect", "按住 ⌘ 点选多张，按住 ⇧ 连选。按 Esc 放弃本次选择并返回。"),
            L10n.t("guide.galleryKeys", "方向键选中一张缩略图，按住 ⇧ 扩选。按回车打开焦点照片并保留当前选区。"),
            L10n.t("guide.galleryOpen", "按 ↩ 或将图库内的滑杆拖到最末端再松开，打开焦点照片并保留选区。"),
            L10n.t("guide.galleryLimits", "加减按钮和缩放快捷键只在最小与最大网格尺寸之间调整。"),
        ]
    }

    @MainActor static func current(_ controller: AnyObject?) -> Self {
        if let host = controller as? GalleryHost, host.gallery.panel != nil { return .gallery }
        if let folder = controller as? ViewerViewController { return folder.helpContext }
        if let library = controller as? SystemPhotoLibraryViewController { return library.helpContext }
        return .empty
    }

    static func comparisonKey(_ count: Int) -> KeyCombo? {
        let codes: [UInt16] = [19, 20, 21, 23, 22, 26, 28, 25]
        let key =
            CompareView.counts.contains(count)
            ? KeyCombo(keyCode: codes[count - 2], mods: [.control, .command], chars: String(count))
            : KeyCombo(keyCode: 8, mods: .option, chars: "c")
        return Shortcuts.owner(of: key) == nil ? key : nil
    }

    static var selectionKey: String? {
        guard let key = comparisonKey(0) else { return nil }
        return key.display + "   " + L10n.t("guide.selection", "对比所选照片")
    }

    static var grids: String {
        let keys = CompareView.counts.compactMap { comparisonKey($0)?.display }
        let counts = keys.count == CompareView.counts.count ? "⌃⌘2–9" : keys.joined(separator: "  ")
        var parts: [String] = []
        if let selectionKey { parts.append(selectionKey) }
        if !counts.isEmpty { parts.append(counts + "  " + L10n.t("wb.view.compare", "对比")) }
        return parts.joined(separator: "    ")
    }

    static var transport: String {
        "↩  " + ShortcutAction.playVideo.title + "    ⇧← / ⇧→  ±" + L10n.f("slide.seconds", "%d 秒", 5) + " (Finder)"
    }
    static var ratings: String? {
        let stars = [ShortcutAction.rate1, .rate2, .rate3, .rate4, .rate5].map { Shortcuts.combo(for: $0)?.display }
        guard stars.contains(where: { $0 != nil }) else { return nil }
        return stars.map { $0 ?? "–" }.joined(separator: "  ") + "   " + L10n.t("menu.rating", "评分")
    }
    static var presets: String { "⌥⌘1–9  " + L10n.t("guide.presets", "在导出面板按顺序应用预设") }
    static var cleanupKeys: String {
        let grid = L10n.t("wb.view.grid", "网格") + " · ↩  " + cleanupText("focus") + "    ␣  " + cleanupText("preview") + "    Esc  " + L10n.t("alert.close", "关闭")
        let groups = ["←  " + cleanupText("previous"), "→  " + cleanupText("next"), "␣  " + cleanupText("preview"),
                      "Esc  " + cleanupText("back")].joined(separator: "    ")
        return grid + "\n" + cleanupText("review") + " · " + groups
    }
    static var closeCleanup: String { "Esc   " + L10n.t("alert.close", "关闭") + " · " + ShortcutAction.cleanup.title }
    static var reviewKeys: [String] {
        [
            "1   " + cleanupPairChoice(side: 0, compact: false),
            "2   " + cleanupPairChoice(side: 1, compact: false),
            "1  2   " + cleanupText("keepOnly") + " (A / B · 3+)",
            "↑  ↓   " + L10n.t("cleanup.compare.candidate", "对比图") + " B (3+)",
            "⌫   " + cleanupText("stage") + " · " + cleanupText("pending") + " → " + cleanupText("unstage"),
            "L   " + cleanupText("lock") + " / " + cleanupText("unlock"),
            "B   " + cleanupText("both"), "S   " + cleanupText("later"),
            "X   " + cleanupText("ignore") + " · " + CleanupSection.visual.title + " / " + CleanupSection.similar.title,
        ]
    }
    static var fixed: String {
        [
            L10n.t("sc.fixed", "Esc · ⌘O · ⌘W · ⌘= · ⌘- · ⌘0 · ⌘1"), grids,
            presets + "    ⌘/  " + L10n.t("menu.shortcuts", "快捷键说明"), transport,
            L10n.t("menu.cleanup", "清理模式") + "   " + cleanupKeys,
        ]
        .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func keys(_ actions: [ShortcutAction]) -> [String] {
        actions.compactMap { action in
            guard action.isAvailable, let combo = Shortcuts.combo(for: action) else { return nil }
            return combo.display + "   " + action.title
        }
    }

    var lines: [String] {
        switch self {
        case .gallery: return Self.keys([.thumbnailGallery]) + Self.gallerySteps
        case .empty: return ["⌘O   " + L10n.t("menu.open", "打开…")] + Self.keys([.workbench])
        case .search:
            return [
                "↩   " + L10n.t("photoSearch.field", "搜索照片"),
                "⌘A   " + L10n.t("menu.selectAll", "全选"),
                "Esc   " + L10n.t("photoSearch.stop", "停止搜索") + " / " + L10n.t("photoSearch.exit", "退出搜索"),
            ]
        case .slideshow:
            return ["↩   ⏯", "Esc   " + L10n.t("menu.slideshowStop", "停止幻灯片放映")]
        case .desk:
            return [
                "+   " + L10n.t("wb.addFolder", "添加文件夹…"), "✎   " + L10n.t("wb.status", "状态"),
                "↻   " + L10n.t("guide.refresh", "刷新进度"),
            ]
        case .compare: return Self.keys([.comparePane, .compareSync]) + ["Esc   " + L10n.t("ba.exit", "退出对比")]
        case .beforeAfter: return ["Esc   " + L10n.t("ba.exit", "退出对比")]
        case .commands(let lines): return lines
        case .crop:
            return [
                L10n.t("rot.bar.hint", "← → 微调 0.1°，按住 ⇧ 每次 1°"), "↩   " + L10n.t("rot.bar.done", "完成"),
                "Esc   " + L10n.t("alert.cancel", "取消"),
            ]
        case .edit(let actions):
            return actions.compactMap { action in
                guard let key = Shortcuts.combo(for: action) else { return nil }
                let title: String
                switch action {
                case .saveRotation: title = SystemPhotoLibraryEditView.saveTitle
                case .exportAs: title = SystemPhotoLibraryEditView.exportTitle
                default: title = action.title
                }
                return key.display + "   " + title
            }
        case .video(let library, let gallery):
            return (library ? ["↩   " + ShortcutAction.playVideo.title] + Self.keys([.playVideo]) : [Self.transport])
                + Self.keys([.prev, .next, .info, .filmstrip] + (gallery ? [.thumbnailGallery] : []))
        case .browse(let actions, let multiple, let canRate, let gallery):
            var hints = Self.keys([.prev, .next, .filmstrip] + (gallery ? [.thumbnailGallery] : []) + [.info, .photoSearch] + actions)
            if multiple, let selectionKey = Self.selectionKey { hints.insert(selectionKey, at: 0) }
            if canRate, let ratings = Self.ratings { hints.append(ratings) }
            return hints
        }
    }

    var tooltip: String {
        if case .desk = self { return Self.projectSteps }
        return ([Self.title] + lines).joined(separator: "\n")
    }
}

/// Keep keyboard focus in the viewer. NSMenu.popUp runs a tracking loop that
/// consumes the very shortcuts listed in the hint.
final class ContextHelpPanel: NSPanel {
    private var monitor: Any?
    private var actions: [Selector] = []
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func present(_ context: ContextHelp, at host: NSView, hover: Bool = false) -> ContextHelpPanel? {
        guard let window = host.window else { return nil }
        if let current = window.childWindows?.compactMap({ $0 as? ContextHelpPanel }).first {
            if hover { return nil }
            current.close()
        }
        let panel = ContextHelpPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = window.appearance
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .inactive
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 16, bottom: 10, right: 16)
        let lines = context.lines
        if !lines.isEmpty {
            let hints = HelpLayoutManager.menuView(lines)
            (hints as? NSTextView)?.textContainerInset.width = 0
            stack.addArrangedSubview(hints)
            hints.widthAnchor.constraint(equalToConstant: hints.frame.width).isActive = true
            hints.heightAnchor.constraint(equalToConstant: hints.frame.height).isActive = true
        }
        if !hover {
            func link(_ title: String, _ action: Selector) {
                let button = NSButton(title: title, target: panel, action: #selector(openLink(_:)))
                button.tag = panel.actions.count
                panel.actions.append(action)
                button.isBordered = false
                button.alignment = .left
                button.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.linkColor])
                button.heightAnchor.constraint(equalToConstant: 24).isActive = true
                stack.addArrangedSubview(button)
            }
            #if !FLIPIC_PRO
                if !(window.windowController is ProjectDesk) {
                    link(Shortcuts.tooltip(ShortcutAction.workbench.title, .workbench), #selector(AppDelegate.showProjectDesk(_:)))
                }
            #endif
            link(ContextHelp.guide, #selector(AppDelegate.showGuide(_:)))
            link(L10n.t("menu.shortcuts", "快捷键说明"), #selector(AppDelegate.showShortcuts(_:)))
        }
        let size = stack.fittingSize
        background.frame.size = size
        stack.frame = background.bounds
        background.addSubview(stack)
        panel.contentView = background
        let rect = window.convertToScreen(host.convert(host.bounds, to: nil))
        let top = host is NSButton ? rect.minY - 4 : rect.maxY - 40
        var position = NSRect(x: rect.maxX - size.width, y: top - size.height, width: size.width, height: size.height)
        if let screen = window.screen?.visibleFrame {
            position.origin.x = max(screen.minX, min(position.minX, screen.maxX - size.width))
            position.origin.y = max(screen.minY, min(position.minY, screen.maxY - size.height))
        }
        panel.setFrame(position, display: true)
        window.addChildWindow(panel, ordered: .above)
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willStartLiveResizeNotification] {
            NotificationCenter.default.addObserver(panel, selector: #selector(dismiss), name: name, object: window)
        }
        panel.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak panel, weak host] event in
            guard let panel, event.window !== panel else { return event }
            if event.type == .keyDown {
                guard let parent = panel.parent, (event.window ?? NSApp.keyWindow) === parent else { return event }
                return dismissForKey(event, in: parent) ? nil : event
            }
            panel.close()
            if !hover, event.type == .leftMouseDown, let button = host as? NSButton, event.window === button.window,
               button.bounds.contains(button.convert(event.locationInWindow, from: nil)) { return nil }
            return event
        }
        return panel
    }

    // Comparison and video monitors may receive the event before this panel's monitor.
    static func dismissForKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let panel = window.childWindows?.first(where: { $0 is ContextHelpPanel }) else { return false }
        panel.close()
        return event.keyCode == 53 && event.modifierFlags.intersection(KeyCombo.relevantMods).isEmpty
    }

    @objc private func openLink(_ sender: NSButton) {
        let action = actions[sender.tag]
        close()
        NSApp.sendAction(action, to: NSApp.delegate, from: sender)
    }

    @objc private func dismiss() { close() }

    override func close() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let parent { NotificationCenter.default.removeObserver(self, name: nil, object: parent) }
        parent?.removeChildWindow(self)
        super.close()
    }
}

extension AppDelegate {
    @MainActor @objc func showGuide(_ sender: Any?) { SettingsWindowController.shared.show(.guide) }

    @MainActor @objc func showContextHelp(_ sender: Any?) {
        let button = sender as? NSButton
        guard let window = button?.window ?? NSApp.keyWindow ?? NSApp.mainWindow, let host = button ?? window.contentView
        else {
            showGuide(nil)
            return
        }
        var context = ContextHelp.current(window.contentViewController)
        if let cleanup = window.windowController as? CleanupWindowController {
            context = cleanup.helpContext
        }
        #if !FLIPIC_PRO
            if window.windowController is ProjectDesk { context = .desk }
        #endif
        _ = ContextHelpPanel.present(context, at: host)
    }
}
