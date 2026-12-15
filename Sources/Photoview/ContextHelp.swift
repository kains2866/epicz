import AppKit

enum ContextHelp {
    case empty, desk, search
    case slideshow(library: Bool)
    case review(library: Bool)
    case compare, beforeAfter, crop
    case edit([ShortcutAction])
    case video(library: Bool)
    case browse([ShortcutAction], multiple: Bool, canRate: Bool)

    static var title: String { L10n.t("guide.context", "当前操作") }
    static var guide: String { L10n.t("guide.title", "使用指南") }
    static var projectSteps: String {
        L10n.t("guide.desk", "点 + 添加文件夹。双击左侧项目或点铅笔修改分组、颜色和项目状态。选照片点「打开」，评星或标记后回到工作台点 ↻ 刷新进度。")
    }

    @MainActor static func current(_ controller: AnyObject?) -> Self {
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
        return key.display + "  " + L10n.t("guide.selection", "对比所选照片")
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
    static var cleanupKeys: String { L10n.t("cleanup.hint", "点击 勾选 / 取消 · 空格 放大检查") + "    ↩ / X   ☑ ↔ ☐" }
    static var fixed: String {
        [
            L10n.t("sc.fixed", "Esc · ⌘O · ⌘W · ⌘= · ⌘- · ⌘0 · ⌘1"), grids,
            presets + "    ⌘/  " + L10n.t("menu.shortcuts", "快捷键说明"), transport,
            L10n.t("menu.cleanup", "清理模式") + " (Finder)   " + cleanupKeys,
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
        case .empty: return ["⌘O   " + L10n.t("menu.open", "打开…")] + Self.keys([.workbench])
        case .search:
            return [
                "↩   " + L10n.t("photoSearch.field", "搜索照片"),
                "⌘A   " + L10n.t("menu.selectAll", "全选"),
                "Esc   " + L10n.t("photoSearch.stop", "停止搜索") + " / " + L10n.t("photoSearch.exit", "退出搜索"),
            ]
        case .slideshow(let library):
            let pause = library ? ["↩   ⏯"] : []
            return pause + ["Esc   " + L10n.t("menu.slideshowStop", "停止幻灯片放映")]
        case .desk:
            return [
                "+   " + L10n.t("wb.addFolder", "添加文件夹…"), "✎   " + L10n.t("wb.status", "状态"),
                "↻   " + L10n.t("guide.refresh", "刷新进度"),
            ]
        case .compare: return Self.keys([.comparePane, .compareSync]) + ["Esc   " + L10n.t("ba.exit", "退出对比")]
        case .beforeAfter: return ["Esc   " + L10n.t("ba.exit", "退出对比")]
        case .review(let library):
            let exit = "Esc   " + L10n.t("alert.close", "关闭")
            return library ? [exit] : [Self.cleanupKeys, "⌘Z   " + L10n.t("menu.undo", "撤销"), exit]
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
        case .video(let library):
            return (library ? ["↩   " + ShortcutAction.playVideo.title] + Self.keys([.playVideo]) : [Self.transport])
                + Self.keys([.prev, .next, .info, .filmstrip])
        case .browse(let actions, let multiple, let canRate):
            var hints = Self.keys([.prev, .next, .filmstrip, .info, .photoSearch] + actions)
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
        #if !FLIPIC_PRO
            if window.windowController is ProjectDesk { context = .desk }
        #endif
        let menu = NSMenu()
        menu.autoenablesItems = false
        let lines = context.lines
        if !lines.isEmpty {
            let label = NSTextField(wrappingLabelWithString: lines.joined(separator: "\n"))
            label.font = .menuFont(ofSize: 13)
            label.preferredMaxLayoutWidth = 310
            label.setFrameSize(label.fittingSize)
            let box = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 32, height: label.frame.height + 16))
            label.setFrameOrigin(NSPoint(x: 16, y: 8))
            box.addSubview(label)
            menu.addItem(withTitle: ContextHelp.title, action: nil, keyEquivalent: "").view = box
            menu.addItem(.separator())
        }
        #if !FLIPIC_PRO
            if !(window.windowController is ProjectDesk) {
                menu.addItem(
                    withTitle: Shortcuts.tooltip(ShortcutAction.workbench.title, .workbench),
                    action: #selector(showProjectDesk(_:)), keyEquivalent: ""
                ).target = self
            }
        #endif
        menu.addItem(withTitle: ContextHelp.guide, action: #selector(showGuide(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: L10n.t("menu.shortcuts", "快捷键说明"), action: #selector(showShortcuts(_:)), keyEquivalent: "")
            .target = self
        let origin = NSPoint(
            x: host.bounds.width - menu.size.width,
            y: button == nil ? host.bounds.midY : (host.isFlipped ? host.bounds.maxY + 4 : -4))
        menu.popUp(positioning: nil, at: origin, in: host)
    }
}
