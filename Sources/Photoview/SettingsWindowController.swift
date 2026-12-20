import AppKit
#if canImport(CleanupCore)
import CleanupCore
#endif
import UniformTypeIdentifiers

/// 设置窗口（⌘,）：通用 / 看图 / 鼠标与触控板 / 快捷键 / Pro。改动直接写进 UserDefaults，
/// 需要看图界面跟着变的（排序、幻灯片间隔）通过通知告诉它
final class SettingsWindowController: NSWindowController {
    static let didChange = Notification.Name("FlipicSettingsDidChange")
    static let shared = SettingsWindowController()

    enum Pane { case general, viewing, mouse, shortcuts, guide, pro }

    private let root = SettingsRoot()

    private init() {
        // 和看图窗口一个样子：标题栏透明、内容铺满；深浅色跟设置里的外观
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = Theme.gray(dark: 0.055, light: 0.95)
        window.isMovableByWindowBackground = true
        window.title = L10n.t("menu.settings", "设置…").replacingOccurrences(of: "…", with: "")
        super.init(window: window)
        root.panes = [
            (.general, L10n.t("set.tab.general", "通用"), "gearshape", GeneralSettingsPane()),
            (.viewing, L10n.t("set.tab.viewing", "看图"), "photo", ViewingSettingsPane()),
            (.mouse, L10n.t("set.tab.mouse", "鼠标与触控板"), "computermouse", MouseSettingsPane()),
            (.shortcuts, L10n.t("set.tab.shortcuts", "快捷键"), "keyboard", ShortcutSettingsPane()),
            (.guide, ContextHelp.guide, "book", GuidePane()),
        ]
        #if FLIPIC_PRO
        root.panes.append((.pro, "Pro", "seal", ProSettingsPane()))
        #endif
        window.contentViewController = root
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ pane: Pane? = nil) {
        let opening = window?.isVisible != true
        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let restored = opening && UtilityWindowFrame.settings.restore(window, on: screen)
        root.select(pane.flatMap { p in root.panes.firstIndex { $0.id == p } } ?? root.selected,
                    openingOn: opening && !restored ? screen : nil)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// 测试用：在快捷键页找到某一项的录制按钮
    func debugRecorder(for action: ShortcutAction) -> ShortcutRecorder? {
        func find(_ v: NSView) -> ShortcutRecorder? {
            if let r = v as? ShortcutRecorder, r.shortcut == action { return r }
            for sub in v.subviews { if let r = find(sub) { return r } }
            return nil
        }
        func table(_ v: NSView) -> NSTableView? {
            if let t = v as? NSTableView { return t }
            for sub in v.subviews { if let t = table(sub) { return t } }
            return nil
        }
        // 表格只给可见行建视图，先把目标行滚进来
        if let t = window?.contentView.flatMap(table) {
            for row in 0..<t.numberOfRows {
                if let v = t.view(atColumn: 0, row: row, makeIfNecessary: true), let r = find(v) {
                    t.scrollRowToVisible(row)
                    return t.view(atColumn: 0, row: row, makeIfNecessary: false).flatMap(find) ?? r
                }
            }
        }
        return window?.contentView.flatMap(find)
    }

    /// 测试用：某一项右边的「清除」
    func debugClearButton(for action: ShortcutAction) -> ShortcutClearButton? {
        (debugRecorder(for: action)?.superview as? NSStackView)?.arrangedSubviews.lazy.compactMap { $0 as? ShortcutClearButton }.first
    }

    func checkSearchIndexRetentionControl() -> Bool {
        root.select(0)
        window?.layoutIfNeeded()
        func find(_ view: NSView, id: String) -> NSView? {
            if view.identifier?.rawValue == id { return view }
            return view.subviews.lazy.compactMap { find($0, id: id) }.first
        }
        guard let content = window?.contentView,
              let popup = find(content, id: "search-index-retention") as? NSPopUpButton,
              let label = find(content, id: "search-index-retention-label") as? NSTextField,
              let backgroundScan = find(content, id: "cleanup-background-scan") as? NSButton,
              let backgroundNote = find(content, id: "cleanup-background-scan-note") as? NSTextField,
              let needsIndex = L10n.optional("set.cleanupIndex.backgroundScanNeedsIndex") else { return false }
        popup.scrollToVisible(popup.bounds)
        let frame = popup.convert(popup.bounds, to: content)
        let labelFits = label.intrinsicContentSize.width <= label.bounds.width + 1
        popup.menu?.update()
        let titles = ["disabled", "sevenDays", "thirtyDays", "oneYear", "forever"].compactMap {
            L10n.optional("set.searchIndex.\($0)")
        }
        let passed = popup.itemArray.map(\.tag) == [0, 7, 30, 365, -1] && popup.selectedTag() == 30
            && popup.itemTitles == titles && popup.isEnabled && popup.itemArray.allSatisfy(\.isEnabled)
            && frame.width >= 40 && content.bounds.contains(frame) && labelFits
            && PhotoSearchIndexIntegrationSelfTest.checkCleanupRetention(in: content, search: popup)
        root.select(0)
        window?.layoutIfNeeded()
        return passed && PhotoSearchIndexIntegrationSelfTest.checkCleanupRetention(in: content, search: popup)
            && backgroundScan.state == .off && !backgroundScan.isEnabled
            && backgroundNote.stringValue.contains(needsIndex)
    }

    /// --settingspanes <输出文件夹>：依次打开每一页并截图，看分页后每页的内容和长度
    func debugShotAllPanes(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        showWindow(nil)
        for (i, p) in root.panes.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 + Double(i) * 0.8) { [self] in
                root.select(i)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                    guard let w = window, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber),
                                                                         [.bestResolution, .boundsIgnoreFraming]),
                          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/\(i)-\(p.id).png") as CFURL,
                                                                     "public.png" as CFString, 1, nil) else { return }
                    CGImageDestinationAddImage(dest, img, nil)
                    CGImageDestinationFinalize(dest)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + Double(root.panes.count) * 0.8) { NSApp.terminate(nil) }
    }

    /// --settingstabtest <输出文件夹>：选中鼠标页截图，并量每个分页按钮里图标和标题的位置
    func debugTabTest(outDir: String) {
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["SETTAB_LAYOUT"] == "1", let w = window {
            show(.general)
            DispatchQueue.main.async { [self] in
                guard let visible = w.screen?.visibleFrame else { fatalError("Missing settings screen") }
                func capture(_ view: NSView, _ name: String) {
                    view.layoutSubtreeIfNeeded()
                    let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: image) }
                    let snapshot = NSImage(size: view.bounds.size)
                    snapshot.lockFocus()
                    view.effectiveAppearance.performAsCurrentDrawingAppearance {
                        view.window?.backgroundColor.setFill()
                        NSRect(origin: .zero, size: view.bounds.size).fill()
                        image.draw(in: NSRect(origin: .zero, size: view.bounds.size), from: .zero,
                                   operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                    snapshot.unlockFocus()
                    let bitmap = NSBitmapImageRep(data: snapshot.tiffRepresentation!)!
                    try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
                }
                func checkCenter() {
                    precondition(abs(w.frame.midX - visible.midX) <= 1 && abs(w.frame.midY - visible.midY) <= 1)
                }
                checkCenter()
                w.setFrameOrigin(NSPoint(x: visible.maxX - w.frame.width, y: visible.minY))
                for index in [1, 2, 3, 4, 0, 1] {
                    root.select(index)
                    w.layoutIfNeeded()
                    print("settings", index, w.frame, visible)
                    precondition(visible.contains(w.frame))
                    capture(root.view, "pane-\(index)")
                    if index == 0 || index == 1, let scroll = root.view.subviews.flatMap(\.subviews).first(where: { $0 is NSScrollView }) as? NSScrollView,
                       let document = scroll.documentView {
                        let bottom = document.bounds.height - scroll.contentView.bounds.height
                        precondition(bottom > 0)
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        w.layoutIfNeeded()
                        precondition(abs(document.visibleRect.maxY - document.bounds.maxY) <= 1)
                        capture(root.view, index == 0 ? "general-bottom" : "viewing-bottom")
                    }
                }
                let previous = w.frame
                w.orderOut(nil)
                show(.guide)
                precondition(visible.contains(w.frame) && abs(w.frame.minX - previous.minX) <= 1)
                let field = root.panes[root.selected].vc.view.subviews.flatMap(\.subviews).compactMap { $0 as? NSSearchField }.first!
                field.stringValue = "RAW"
                field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
                capture(root.view, "guide-search")
                let hints = HelpLayoutManager.menuView(ContextHelp.browse([.mark, .exportAs], multiple: true, canRate: true).lines)
                let panel = NSPanel(contentRect: hints.frame, styleMask: .borderless, backing: .buffered, defer: false)
                panel.contentView = hints
                panel.backgroundColor = .windowBackgroundColor
                print("help", hints.frame)
                capture(hints, "help")
                print(root.debugTabReport())
                NSApp.terminate(nil)
            }
            return
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        let mouse = root.panes.firstIndex { $0.id == .mouse } ?? 0
        // SETTAB_ALL=1：每一页都截一张 pane-<序号>.png（给人看新加的设置项）
        if ProcessInfo.processInfo.environment["SETTAB_ALL"] == "1" {
            func shoot(_ i: Int) {
                guard i < root.panes.count else { NSApp.terminate(nil); return }
                root.select(i)
                window?.layoutIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [self] in
                    if let w = window, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber),
                                                                      [.bestResolution, .boundsIgnoreFraming]),
                       let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/pane-\(i).png") as CFURL,
                                                                  "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, img, nil)
                        CGImageDestinationFinalize(dest)
                    }
                    shoot(i + 1)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { shoot(0) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            root.select(mouse)
            window?.layoutIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
                if let w = window, let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber),
                                                                  [.bestResolution, .boundsIgnoreFraming]),
                   let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(outDir)/tabs.png") as CFURL,
                                                              "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, img, nil)
                    CGImageDestinationFinalize(dest)
                }
                let report = root.debugTabReport()
                print(report)
                fflush(stdout)
                NSApp.terminate(nil)
            }
        }
    }

    func debugStatus() -> String {
        func find(_ v: NSView) -> String? {
            if let t = v as? NSTextField, t.font?.pointSize == NSFont.smallSystemFontSize, t.lineBreakMode == .byTruncatingTail { return t.stringValue }
            for sub in v.subviews { if let r = find(sub) { return r } }
            return nil
        }
        return window?.contentView.flatMap(find) ?? ""
    }
    #endif

    static func notify(_ what: ViewerSettingsChange) {
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: ["what": what.rawValue])
    }
}

protocol SettingsPane: AnyObject { func reload() }

/// 默认看图软件：按常见图片格式与各家相机 RAW 的真实系统 UTType 逐个设置，不抢 PSD / SVG / ICNS 等编辑格式
enum DefaultViewer {
    static let types: [UTType] = {
        let ids = [
            // 常见位图 / 现代图片格式
            "public.jpeg", "public.png", "public.heic", "public.heif", "public.tiff", "com.compuserve.gif",
            "org.webmproject.webp", "com.microsoft.bmp", "public.avif", "public.jpeg-xl",
            "public.jpeg-2000", "com.microsoft.ico", "com.truevision.tga-image", "com.ilm.openexr-image", "public.radiance",
            // 相机 RAW（按 macOS 真实 UTType 全覆盖：DNG / Sony / Canon / Nikon / Fuji / Panasonic / Olympus / Pentax / Leica / Hasselblad / Phase One / Samsung / Epson / Kodak / Minolta / Leaf）
            "public.camera-raw-image", "com.adobe.raw-image",
            "com.sony.arw-raw-image", "com.sony.sr2-raw-image", "com.sony.raw-image",
            "com.canon.cr2-raw-image", "com.canon.cr3-raw-image", "com.canon.crw-raw-image",
            "com.nikon.raw-image", "com.nikon.nrw-raw-image",
            "com.fuji.raw-image", "com.panasonic.rw2-raw-image",
            "com.olympus.raw-image", "com.olympus.or-raw-image",
            "com.pentax.raw-image", "com.leica.rwl-raw-image",
            "com.hasselblad.3fr-raw-image", "com.hasselblad.fff-raw-image",
            "com.phaseone.raw-image", "com.samsung.raw-image",
            "com.epson.raw-image", "com.kodak.raw-image",
            "com.konicaminolta.raw-image", "com.leafamerica.raw-image",
        ]
        var seen = Set<String>()
        return ids.compactMap { id -> UTType? in
            guard seen.insert(id).inserted else { return nil }
            return UTType(id)
        }
    }()

    enum Status: Equatable {
        case allDefault
        case partial(matched: Int, total: Int)
        case other(String)
    }

    struct MakeResult {
        let succeeded: Int
        let failed: Int
        let firstError: Error?
    }

    /// 设为默认成功、或在别处改过后发出：设置页刷新，看图窗口收起底部的提示条
    static let didChange = Notification.Name("FlipicDefaultViewerDidChange")

    #if DEBUG
    /// 自测用：替换「这个格式是不是 Flipic 打开」的判断、「是不是在临时位置」和真正的设置动作，测试时不碰系统默认
    static var isFlipicOverride: ((UTType) -> Bool)?
    static var temporaryLocationOverride: Bool?
    static var makeOverride: (() -> MakeResult)?
    #endif

    /// 按 bundle id 比：同一个 App 装了几份时，系统打开的可能是另一份
    static func isFlipic(_ type: UTType) -> Bool {
        #if DEBUG
        if let o = isFlipicOverride { return o(type) }
        #endif
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: type) else { return false }
        return Bundle(url: url)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// 检查全部目标格式，避免只改了 JPG 却误判全部已设默认并隐藏按钮
    static var status: Status {
        let matched = types.filter(isFlipic).count
        if !types.isEmpty && matched == types.count { return .allDefault }
        if matched > 0 { return .partial(matched: matched, total: types.count) }
        return .other(currentName)
    }

    static var isDefault: Bool { status == .allDefault }

    static var currentName: String {
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: .jpeg) else { return "-" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// 当前是否正从 DMG / 只读磁盘映像或 AppTranslocation 临时路径运行
    static var isInTemporaryLocation: Bool {
        #if DEBUG
        if let o = temporaryLocationOverride { return o }
        #endif
        let url = Bundle.main.bundleURL
        return Volumes.isReadOnlyOrRemovable(url) || url.path.contains("/AppTranslocation/")
    }

    static func make(_ done: @escaping () -> Void) {
        makeWithResult { _ in done() }
    }

    static func makeWithResult(_ done: @escaping (MakeResult) -> Void) {
        #if DEBUG
        if let o = makeOverride {
            let r = o()
            DispatchQueue.main.async { done(r) }
            return
        }
        #endif
        let group = DispatchGroup()
        let lock = NSLock()
        var succeeded = 0
        var failed = 0
        var firstError: Error?
        for t in types {
            group.enter()
            NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: t) { err in
                lock.lock()
                if let err {
                    failed += 1
                    if firstError == nil { firstError = err }
                    NSLog("DefaultViewer %@: %@", t.identifier, "\(err)")
                } else {
                    succeeded += 1
                }
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) {
            done(MakeResult(succeeded: succeeded, failed: failed, firstError: firstError))
        }
    }

    /// 设置里的按钮、看图窗口底部的提示条、菜单「设为默认看图软件」共用：
    /// 先看是不是从磁盘映像 / 临时位置运行，再逐个格式设置，系统一个都没让改时提示去访达 ⌘I 手动改。
    /// done 的参数：是否至少改成了一个格式（从临时位置运行时不改，done(false)）
    static func makeInteractively(from window: NSWindow?, done: ((Bool) -> Void)? = nil) {
        func show(_ alert: NSAlert) {
            if let w = window, w.isVisible { alert.beginSheetModal(for: w) } else { alert.runModal() }
        }
        if isInTemporaryLocation {
            let alert = NSAlert()
            alert.messageText = L10n.t("set.defaultMoveTitle", "请先把 Flipic 移到「应用程序」文件夹")
            alert.informativeText = L10n.t("set.defaultMoveMsg", "当前正在从磁盘映像或临时位置运行，设为默认会在推出映像后失效。请把 Flipic 拖进「应用程序」再从那里打开并设置。")
            alert.addButton(withTitle: L10n.t("bc.ok", "好"))
            show(alert)
            done?(false)
            return
        }
        makeWithResult { res in
            NotificationCenter.default.post(name: didChange, object: nil)
            if res.succeeded == 0 && res.failed > 0 {
                let alert = NSAlert()
                alert.messageText = L10n.t("set.defaultFailedTitle", "系统未允许自动更改默认打开方式")
                alert.informativeText = L10n.t("set.defaultFailedMsg", "请在访达里选中照片按 ⌘I（显示简介），在「打开方式」中选 Flipic，然后点击「全部更改…」。")
                alert.addButton(withTitle: L10n.t("bc.ok", "好"))
                show(alert)
                done?(false)
                return
            }
            done?(res.succeeded > 0)
        }
    }
}

/// 顶部一排分页按钮 + 下方当前页；切页时窗口高度跟着内容走，左上角不动
private final class SettingsRoot: NSViewController {
    var panes: [(id: SettingsWindowController.Pane, title: String, symbol: String, vc: NSViewController)] = []
    private(set) var selected = 0
    private var buttons: [SettingsTabButton] = []
    private let container = NSView()
    private var current: NSView?

    override func loadView() {
        let v = NSView()
        let bar = NSStackView()
        bar.spacing = 6
        bar.translatesAutoresizingMaskIntoConstraints = false
        for (i, p) in panes.enumerated() {
            let b = SettingsTabButton(title: p.title, symbol: p.symbol)
            b.target = self
            b.action = #selector(tabClicked(_:))
            b.tag = i
            buttons.append(b)
            bar.addArrangedSubview(b)
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(bar)
        v.addSubview(container)
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 600),
            bar.topAnchor.constraint(equalTo: v.topAnchor, constant: 34),
            bar.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            container.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 14),
            container.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: v.bottomAnchor),
        ])
        view = v
    }

    #if DEBUG
    /// 测试用：每个分页按钮的图标、标题位置（相对按钮，原点在左上）
    func debugTabReport() -> String {
        var lines: [String] = []
        var titleY: [CGFloat] = []
        var fails = 0
        for b in buttons {
            b.layoutSubtreeIfNeeded()
            // 按钮是翻转坐标（原点在左上）；符号图带对齐边距，frame 比格子大，量格子用对齐矩形
            let icon = b.iconView.alignmentRect(forFrame: b.iconView.frame), lab = b.label.frame
            let h = b.bounds.height
            let imgH = b.iconView.image?.size.height ?? 0
            let topGap = icon.minY + (icon.height - imgH) / 2
            let titleTop = lab.minY
            let need = b.label.intrinsicContentSize.width
            let fit = need <= lab.width + 0.5
            let ok = topGap >= 6 && fit
            if !ok { fails += 1 }
            titleY.append(lab.minY)
            let f = { (v: CGFloat) in String(format: "%.1f", v) }
            lines.append("SETTAB \(ok ? "ok" : "FAIL") \(b.label.stringValue) btn=\(f(b.bounds.width))x\(f(h)) iconTopGap=\(f(topGap)) iconFrame=\(f(icon.minX)),\(f(icon.minY)),\(f(icon.width)),\(f(icon.height)) titleTop=\(f(titleTop)) titleBottomGap=\(f(h - lab.maxY)) titleFrame=\(f(lab.minX)),\(f(lab.minY)),\(f(lab.width)),\(f(lab.height)) need=\(f(need))")
        }
        let same = Set(titleY.map { Int(($0 * 10).rounded()) }).count <= 1
        if !same { fails += 1 }
        if let window = view.window, let original = buttons.first(where: { $0.isSelected }),
           let other = buttons.first(where: { !$0.isSelected }) {
            for (button, code, character) in [(other, UInt16(49), " "), (original, UInt16(36), "\r")] {
                guard window.makeFirstResponder(button), window.firstResponder === button,
                      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  characters: character, charactersIgnoringModifiers: character,
                                                  isARepeat: false, keyCode: code) else { fails += 1; continue }
                button.keyDown(with: event)
                if !button.isSelected || window.firstResponder !== button { fails += 1 }
            }
        } else { fails += 1 }
        lines.append("SETTAB summary tabs=\(buttons.count) titleMinYSame=\(same) fails=\(fails) \(fails == 0 ? "ok" : "FAIL")")
        return lines.joined(separator: "\n")
    }
    #endif

    @objc private func tabClicked(_ sender: NSButton) { select(sender.tag) }

    func select(_ index: Int, openingOn screen: NSScreen? = nil) {
        _ = view
        let previous = view.window?.frame ?? .zero
        let visible = (screen ?? view.window?.screen ?? NSScreen.main)?.visibleFrame
        selected = index
        for b in buttons { b.isSelected = b.tag == index }
        let pane = panes[index].vc
        current?.removeFromSuperview()
        let pv = pane.view
        pv.translatesAutoresizingMaskIntoConstraints = false
        (pane as? SettingsPane)?.reload()
        // 长页面在标签栏下滚动，小屏幕还要留出标签栏和窗口边距。
        let maxHeight = min(620, (visible?.height ?? 800) - 150)
        // 按窗口宽度量高度，不限宽时文字排成一长行，量出来偏矮
        let widthPin = pv.widthAnchor.constraint(equalToConstant: 600)
        widthPin.isActive = true
        // 先排两遍：第一遍定出说明文字的实际宽度（NoteLabel 据此改折行宽度），第二遍按新的行数算高度
        pv.layoutSubtreeIfNeeded()
        pv.layoutSubtreeIfNeeded()
        let fit = pv.fittingSize.height
        widthPin.isActive = false
        if fit > maxHeight {
            let doc = FlippedDocView()
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(pv)
            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.documentView = doc
            container.addSubview(scroll)
            NSLayoutConstraint.activate([
                pv.topAnchor.constraint(equalTo: doc.topAnchor),
                pv.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                pv.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                pv.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                scroll.topAnchor.constraint(equalTo: container.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                scroll.heightAnchor.constraint(equalToConstant: maxHeight),
            ])
            current = scroll
        } else {
            container.addSubview(pv)
            NSLayoutConstraint.activate([
                pv.topAnchor.constraint(equalTo: container.topAnchor),
                pv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                pv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                pv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
            current = pv
        }
        guard let window = view.window else { return }
        view.layoutSubtreeIfNeeded()
        view.layoutSubtreeIfNeeded()
        let content = window.frameRect(forContentRect: NSRect(origin: .zero, size: view.fittingSize))
        var frame = NSRect(x: previous.minX, y: previous.maxY - content.height, width: content.width, height: content.height)
        if let visible {
            if screen != nil {
                frame.origin = NSPoint(x: (visible.midX - frame.width / 2).rounded(),
                                       y: (visible.midY - frame.height / 2).rounded())
            }
            // Keep the tabs under the pointer unless the larger pane would extend past the Dock.
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
        }
        window.setFrame(frame, display: true, animate: false)
    }
}

/// 滚动视图的内容从顶上排起
private final class FlippedDocView: NSView {
    override var isFlipped: Bool { true }
}

/// 分页按钮：图标在上、文字在下，选中时垫一块浅色圆角底，悬停略亮（同看图工具条）
/// 内容自己排：图标放在固定高度的格子里居中，各页标题才在同一条线上
private final class SettingsTabButton: NSButton {
    var isSelected = false { didSet { setAccessibilitySelected(isSelected); restyle() } }
    private var hovering = false { didSet { restyle() } }
    private var trackingArea: NSTrackingArea?
    let iconView = NSImageView()
    let label = NSTextField(labelWithString: "")
    private let name: String

    convenience init(title: String, symbol: String) {
        self.init(frame: .zero, name: title, symbol: symbol)
    }

    private init(frame: NSRect, name: String, symbol: String) {
        self.name = name
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 9
        self.title = ""
        setAccessibilityLabel(name)
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        iconView.translatesAutoresizingMaskIntoConstraints = false
        label.stringValue = name
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(iconView)
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            // 上边距 8、图标格 22、图标到标题 5、下边距约 7
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            iconView.heightAnchor.constraint(equalToConstant: 22),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            label.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 5),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            heightAnchor.constraint(equalToConstant: 56),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
        ])
        restyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: label.intrinsicContentSize.width + 24, height: 56)
    }

    // 点击一律落到按钮自己，不被图标和文字截走
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override var acceptsFirstResponder: Bool { isEnabled }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
    }

    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat { performClick(nil) }
            return
        }
        super.keyDown(with: event)
    }

    private func restyle() {
        let color: NSColor = isSelected ? .labelColor : .secondaryLabelColor
        iconView.contentTintColor = color
        label.textColor = color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelected ? Theme.overlay(0.12).cgColor : hovering ? Theme.overlay(0.06).cgColor : nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

/// 无边框按钮：浅色圆角底，悬停略亮，同看图工具条
final class PillButton: NSButton {
    private var trackingArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }
    override func mouseEntered(with event: NSEvent) { Theme.paint(self, background: Theme.overlay(0.16)) }
    override func mouseExited(with event: NSEvent) { Theme.paint(self, background: Theme.overlay(0.1)) }
    override var intrinsicContentSize: NSSize {
        var s = super.intrinsicContentSize
        s.width += 22
        s.height = 26
        return s
    }
}

func pillButton(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let b = PillButton(title: title, target: target, action: action)
    b.isBordered = false
    b.wantsLayer = true
    b.layer?.cornerRadius = 7
    Theme.paint(b, background: Theme.overlay(0.1))
    b.attributedTitle = NSAttributedString(string: title, attributes: [
        .foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 12.5, weight: .medium)])
    return b
}

/// 圆角半透明面板，同看图界面右上角的照片信息
func settingsPanel() -> NSVisualEffectView {
    let p = NSVisualEffectView()
    p.material = .hudWindow
    p.blendingMode = .withinWindow
    p.state = .active
    p.wantsLayer = true
    p.layer?.cornerRadius = 12
    p.layer?.masksToBounds = true
    p.layer?.borderWidth = 1
    Theme.paint(p, border: Theme.overlay(0.08))
    p.translatesAutoresizingMaskIntoConstraints = false
    return p
}

// MARK: - 共用的小控件

func label(_ s: String) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.alignment = .right
    return l
}

/// 说明文字：按实际排出来的宽度重新算高度。左边标签很长的语言（俄语、德语）右栏会比 340 窄，
/// 只按 340 算高度的话会少算几行，最后几行被截掉
final class NoteLabel: NSTextField {
    /// 高度直接按当前宽度让 cell 量（和真正画的时候一样的内边距），不靠 preferredMaxLayoutWidth 估
    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let w = bounds.width
        guard w > 40, let cell else { return base }
        let h = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 10_000)).height
        return NSSize(width: base.width, height: max(base.height, ceil(h)))
    }

    override func layout() {
        super.layout()
        let w = bounds.width.rounded(.down)
        if w > 40, abs(preferredMaxLayoutWidth - w) > 0.5 {
            preferredMaxLayoutWidth = w
            invalidateIntrinsicContentSize()
        }
    }
}

func note(_ s: String) -> NSTextField {
    let l = NoteLabel(wrappingLabelWithString: s)
    l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    l.textColor = .secondaryLabelColor
    l.preferredMaxLayoutWidth = 340
    return l
}

/// 文字很长的复选框：超过 maxWidth 就换行。英文、德文这类长语言下不会把设置页撑得比面板还宽（撑宽了左边的标签会被裁掉）
final class WrapCheckbox: NSButton {
    var maxWidth: CGFloat = 360 { didSet { invalidateIntrinsicContentSize() } }

    convenience init(title: String, maxWidth: CGFloat = 360) {
        self.init(checkboxWithTitle: title, target: nil, action: nil)
        self.maxWidth = maxWidth
        cell?.wraps = true
        cell?.lineBreakMode = .byWordWrapping
        cell?.truncatesLastVisibleLine = false
    }

    override var intrinsicContentSize: NSSize {
        guard let cell else { return super.intrinsicContentSize }
        let big: CGFloat = 10_000
        let one = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: big, height: big))
        if one.width <= maxWidth { return one }
        let wrapped = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxWidth, height: big))
        return NSSize(width: maxWidth, height: wrapped.height)
    }
}

func grid(_ rows: [[NSView]]) -> NSGridView {
    let g = NSGridView(views: rows)
    g.translatesAutoresizingMaskIntoConstraints = false
    g.rowSpacing = 10
    g.columnSpacing = 10
    g.column(at: 0).xPlacement = .trailing
    g.rowAlignment = .firstBaseline
    return g
}

func host(_ g: NSGridView, width: CGFloat = 600) -> NSView {
    let v = NSView()
    let p = settingsPanel()
    v.addSubview(p)
    p.addSubview(g)
    NSLayoutConstraint.activate([
        v.widthAnchor.constraint(equalToConstant: width),
        p.topAnchor.constraint(equalTo: v.topAnchor),
        p.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -24),
        p.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 24),
        p.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -24),
        g.topAnchor.constraint(equalTo: p.topAnchor, constant: 22),
        g.bottomAnchor.constraint(equalTo: p.bottomAnchor, constant: -22),
        g.centerXAnchor.constraint(equalTo: p.centerXAnchor),
        // 内容再宽也不能超出面板（超出会两边一起被裁）
        g.leadingAnchor.constraint(greaterThanOrEqualTo: p.leadingAnchor, constant: 16),
        g.trailingAnchor.constraint(lessThanOrEqualTo: p.trailingAnchor, constant: -16),
    ])
    return v
}

/// 网格里给说明文字留的空行（第一列空着）
func spacerRow(_ v: NSView) -> [NSView] { [NSGridCell.emptyContentView, v] }

// MARK: - 通用

private final class GeneralSettingsPane: NSViewController, SettingsPane {
    private let languagePopup = NSPopUpButton()
    private let cleanupPopup = NSPopUpButton()
    private let cleanupDescription = L10n.t("set.cleanupIndex.note", "从上次扫描起计时。关闭存储或清除索引会将索引移到废纸篓，保留审核决定。")
    private lazy var cleanupNote = note(cleanupDescription)
    // 给俄语等较长的左栏标签留足空间。
    private let backgroundCleanup = WrapCheckbox(
        title: L10n.t("set.cleanupIndex.backgroundScan", "软件运行时，允许后台清理模式扫描图库"), maxWidth: 312)
    private let backgroundCleanupDescription = L10n.t("set.cleanupIndex.backgroundScanNote", "epicz 运行时维护未筛选的「所有照片」清理快照，关闭清理窗口后仍会继续。需要开启清理索引保留并允许完整访问照片图库。")
    private let backgroundCleanupNote = note("")
    private var backgroundScanner: CleanupBackgroundScanner? { (NSApp.delegate as? AppDelegate)?.cleanupBackgroundScanner }
    private lazy var retryCleanup = pillButton(L10n.t("photoLibrary.retry", "重试"), self, #selector(retryCleanupChange))
    private lazy var clearCleanup = pillButton(L10n.t("set.cleanupIndex.clear", "清除清理索引"), self, #selector(clearCleanupIndex))
    private lazy var resetCleanup = pillButton(L10n.t("set.cleanupIndex.reset", "重置审核决定…"), self, #selector(resetCleanupDecisions))
    private enum CleanupAction { case clear, retention(CleanupIndexRetention) }
    private var failedCleanup: CleanupAction?

    private let indexRetentionPopup = NSPopUpButton()
    private let indexRetentionDescription = L10n.t("set.searchIndex.note", "识别文字和内容保存在本机。从上次打开文件夹或图库起计时。选择不存储时，已有索引移到废纸篓。")
    private lazy var indexRetentionNote = note(indexRetentionDescription)
    private lazy var retryIndexCleanup = pillButton(L10n.t("photoLibrary.retry", "重试"), self, #selector(retryIndexRetentionChange))
    private var failedIndexRetention: PhotoSearchIndexRetention?
    private var applyingIndexRetention = false
    private let sortPopup = NSPopUpButton()
    private let descending = NSButton(checkboxWithTitle: L10n.t("sort.descending", "倒序"), target: nil, action: nil)
    private let newWindow = NSButton(checkboxWithTitle: L10n.t("set.newWindowCheck", "在新窗口里打开，可以同时开几个"), target: nil, action: nil)
    private let openPeek = NSButton(checkboxWithTitle: L10n.t("set.openPeekCheck", "窗口贴合照片比例"), target: nil, action: nil)
    private let peekNote = note("")
    private let peekKeep = WrapCheckbox(title: L10n.t("set.peekKeep", "贴合预览翻上一张、下一张时，窗口留在原地"))
    private let autoUpdate = NSButton(checkboxWithTitle: L10n.t("set.autoUpdate", "自动检查更新（每天一次）"), target: nil, action: nil)
    /// App Store 版没有这个功能，行是隐藏的
    private let crashAsk = NSButton(checkboxWithTitle: L10n.t("set.crashAsk", "意外退出后，问我要不要发送崩溃报告"), target: nil, action: nil)
    private let keepRunning = NSButton(checkboxWithTitle: L10n.t("set.keepRunning", "关掉窗口后留在后台，再打开图片更快"), target: nil, action: nil)
    private let themePopup = NSPopUpButton()
    private let editorName = NSTextField(labelWithString: "")
    private let editorIcon = NSImageView()
    private lazy var clearEditor = pillButton(L10n.t("set.clear", "清除"), self, #selector(clearEditorApp))
    private let defaultStatus = NSTextField(labelWithString: "")
    private lazy var makeDefault = pillButton(L10n.t("set.makeDefault", "设为默认看图软件"), self, #selector(makeDefaultViewer))

    override func loadView() {
        let languageLabel = label(L10n.t("set.language", "语言："))
        languagePopup.identifier = NSUserInterfaceItemIdentifier("app-language")
        languagePopup.setAccessibilityLabel(languageLabel.stringValue)
        languagePopup.addItem(withTitle: L10n.t("set.language.system", "跟随系统"))
        let languages = AppLanguage.available.map { identifier in
            (identifier: identifier, title: Locale(identifier: identifier).localizedString(forIdentifier: identifier) ?? identifier)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        for language in languages {
            languagePopup.addItem(withTitle: language.title)
            languagePopup.lastItem?.representedObject = language.identifier
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)

        sortPopup.addItem(withTitle: L10n.t("sort.finder", "跟随访达")); sortPopup.lastItem?.tag = -1
        let sep = NSMenuItem.separator(); sep.tag = -2   // 分隔线默认 tag 0，会和「文件名」撞
        sortPopup.menu?.addItem(sep)
        for key in SortKey.menuOrder { sortPopup.addItem(withTitle: key.title); sortPopup.lastItem?.tag = key.rawValue }
        sortPopup.target = self; sortPopup.action = #selector(sortChanged)
        descending.target = self; descending.action = #selector(sortChanged)
        keepRunning.target = self; keepRunning.action = #selector(keepRunningChanged)
        for (m, title) in [(Theme.Mode.dark, L10n.t("set.theme.dark", "深色")), (.light, L10n.t("set.theme.light", "浅色")),
                           (.system, L10n.t("set.theme.system", "跟随系统"))] {
            themePopup.addItem(withTitle: title)
            themePopup.lastItem?.tag = m.rawValue
        }
        themePopup.target = self; themePopup.action = #selector(themeChanged)
        openPeek.target = self; openPeek.action = #selector(openPeekChanged)
        peekKeep.target = self; peekKeep.action = #selector(peekKeepChanged)
        let peekRow = NSStackView(views: [openPeek, peekKeep])
        peekRow.orientation = .vertical
        peekRow.alignment = .leading
        peekRow.spacing = 6
        newWindow.target = self; newWindow.action = #selector(newWindowChanged)
        autoUpdate.target = self; autoUpdate.action = #selector(autoUpdateChanged)
        let checkNow = pillButton(L10n.t("set.checkNow", "现在检查"), self, #selector(checkNow))
        checkNow.isEnabled = UpdateChecker.feedURL != nil
        crashAsk.target = self; crashAsk.action = #selector(crashAskChanged)
        let updateRow = NSStackView(views: [autoUpdate, checkNow])
        updateRow.spacing = 12
        let choose = pillButton(L10n.t("set.choose", "选择…"), self, #selector(chooseEditorApp))

        editorIcon.translatesAutoresizingMaskIntoConstraints = false
        editorIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        editorIcon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let editorRow = NSStackView(views: [editorIcon, editorName, choose, clearEditor])
        editorRow.spacing = 6
        editorRow.setCustomSpacing(12, after: editorName)
        let sortRow = NSStackView(views: [sortPopup, descending])
        sortRow.spacing = 12
        let defaultRow = NSStackView(views: [defaultStatus, makeDefault])
        defaultRow.spacing = 12
        let defaultNoteText = L10n.t("set.defaultNote", "JPEG、PNG、HEIC、TIFF、GIF、WebP 和相机 RAW 双击都用 Flipic 打开。也可以在访达里选中图片按 ⌘I（显示简介）→「打开方式」选 Flipic → 点「全部更改…」。")
        var rows: [[NSView]] = [
            [label(L10n.t("set.default", "默认看图：")), defaultRow],
            spacerRow(note(defaultNoteText)),
            [label(L10n.t("set.openPeek", "打开照片时：")), newWindow],
            [NSGridCell.emptyContentView, peekRow],
            spacerRow(peekNote),
            [label(L10n.t("set.sort", "排序方式：")), sortRow],
            spacerRow(note(L10n.t("set.sortFinderNote", "跟随访达：打开文件夹时，按它在访达里的排序方式翻页。"))),
            [label(L10n.t("set.editor", "后期软件：")), editorRow],
            spacerRow(note(L10n.t("set.editorNote", "可一次打开多张照片。文件夹中的 JPEG 只有一个匹配的 RAW 时优先打开 RAW，否则打开所选文件。"))),
            [label(L10n.t("set.appearance", "外观：")), themePopup],
            spacerRow(note(L10n.t("set.appearanceNote", "工作台、设置等窗口跟着变；看图窗口一直是深色，方便看曝光和颜色。"))),
            [label(L10n.t("set.background", "后台：")), keepRunning],
        ]
        if UpdateChecker.feedURL != nil {
            rows.append([label(L10n.t("set.update", "更新：")), updateRow])
            rows.append(spacerRow(note(AppUpdate.enabled
                ? L10n.t("set.updateInApp", "启动时从 GitHub 检查新版本。你可以选择何时下载和重启。")
                : L10n.t("set.updateNote", "启动时从 GitHub 检查新版本。下载后需手动安装。"))))
        }
        if CrashReporter.endpoint() != nil {
            rows.append([label(L10n.t("set.crash", "崩溃报告：")), crashAsk])
            rows.append(spacerRow(note(L10n.t("set.crashNote", "只有你点「发送」才会发出，不会自动上传。内容是崩在哪里、软件和系统版本、Mac 型号，不含照片、文件名和路径，发送前可以先看到完整内容。"))))
        }
        let g = grid(rows)
        for r in rows.indices where rows[r].last is NoteLabel { g.row(at: r).topPadding = -4 }
        let restartNote = note(L10n.t("set.language.restart", "更改语言后，退出并重新打开应用即可生效。"))
        restartNote.identifier = NSUserInterfaceItemIdentifier("app-language-restart")
        let indexLabel = label(L10n.t("set.searchIndex.retention", "搜索索引保留"))
        indexLabel.identifier = NSUserInterfaceItemIdentifier("search-index-retention-label")
        configureIndexRetention(label: indexLabel)
        let indexOptions = NSStackView(views: [indexRetentionPopup, retryIndexCleanup])
        indexOptions.spacing = 8
        retryIndexCleanup.isHidden = true
        g.insertRow(at: 0, with: [languageLabel, languagePopup])
        g.insertRow(at: 1, with: spacerRow(restartNote)).topPadding = -4
        g.insertRow(at: 2, with: [indexLabel, indexOptions])
        g.insertRow(at: 3, with: spacerRow(indexRetentionNote)).topPadding = -4
        let cleanupLabel = label(L10n.t("set.cleanupIndex.retention", "清理索引保留"))
        cleanupLabel.identifier = NSUserInterfaceItemIdentifier("cleanup-index-retention-label")
        cleanupPopup.identifier = NSUserInterfaceItemIdentifier("cleanup-index-retention")
        cleanupPopup.setAccessibilityLabel(cleanupLabel.stringValue)
        for option in indexRetentionPopup.itemArray {
            cleanupPopup.addItem(withTitle: option.title)
            cleanupPopup.lastItem?.tag = option.tag
        }
        cleanupPopup.target = self
        cleanupPopup.action = #selector(cleanupRetentionChanged)
        retryCleanup.isHidden = true
        let options = NSStackView(views: [cleanupPopup, retryCleanup])
        options.spacing = 8
        backgroundCleanup.identifier = NSUserInterfaceItemIdentifier("cleanup-background-scan")
        backgroundCleanup.target = self
        backgroundCleanup.action = #selector(backgroundCleanupChanged)
        backgroundCleanupNote.identifier = NSUserInterfaceItemIdentifier("cleanup-background-scan-note")
        g.insertRow(at: 4, with: [cleanupLabel, options])
        g.insertRow(at: 5, with: spacerRow(cleanupNote)).topPadding = -4
        g.insertRow(at: 6, with: spacerRow(backgroundCleanup))
        g.insertRow(at: 7, with: spacerRow(backgroundCleanupNote)).topPadding = -4
        g.insertRow(at: 8, with: spacerRow(clearCleanup))
        g.insertRow(at: 9, with: spacerRow(resetCleanup))
        view = host(g)
        reload()
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(defaultViewerChanged), name: DefaultViewer.didChange, object: nil)
        for name in [CleanupStorage.backgroundScanDidChange, CleanupStorage.didChangeIndex, CleanupBackgroundScanner.didChange] {
            notifications.addObserver(self, selector: #selector(reloadBackgroundCleanup), name: name, object: nil)
        }
    }

    @objc private func backgroundCleanupChanged() {
        guard backgroundCleanup.isEnabled else { return }
        let enabled = backgroundCleanup.state == .on
        guard enabled != CleanupStorage.backgroundScanEnabled else { return }
        CleanupStorage.setBackgroundScanEnabled(enabled)
        if enabled { backgroundScanner?.requestAuthorization() }
    }

    @objc private func reloadBackgroundCleanup() {
        let enabled = CleanupStorage.backgroundScanEnabled
        let retainsIndex = CleanupStorage.retention != .disabled
        backgroundCleanup.state = enabled ? .on : .off
        backgroundCleanup.isEnabled = retainsIndex && cleanupPopup.isEnabled
        let status: String?
        if !retainsIndex {
            status = L10n.t("set.cleanupIndex.backgroundScanNeedsIndex", "请先开启清理索引保留，再使用后台扫描。")
        } else {
            status = enabled ? backgroundScanner?.statusText : nil
        }
        let text = [backgroundCleanupDescription, status].compactMap { $0 }.joined(separator: "\n")
        guard backgroundCleanupNote.stringValue != text else { return }
        backgroundCleanupNote.stringValue = text
        backgroundCleanupNote.invalidateIntrinsicContentSize()
    }

    @objc private func cleanupRetentionChanged() {
        if let value = CleanupIndexRetention(rawValue: cleanupPopup.selectedTag()) { applyCleanup(.retention(value)) }
    }

    @objc private func retryCleanupChange() {
        if let failedCleanup { applyCleanup(failedCleanup) }
    }

    @objc private func clearCleanupIndex() { applyCleanup(.clear) }

    private func applyCleanup(_ action: CleanupAction) {
        guard cleanupPopup.isEnabled else { return }
        cleanupPopup.isEnabled = false
        clearCleanup.isEnabled = false
        retryCleanup.isHidden = true
        if case .clear = action { CleanupStorage.setBackgroundScanEnabled(false) }
        reloadBackgroundCleanup()
        Task { @MainActor in
            await backgroundScanner?.stopForIndexChange()
            do {
                switch action {
                case .clear: try await CleanupStorage.index.clear()
                case .retention(let value): try await CleanupStorage.index.applyRetention(value)
                }
                failedCleanup = nil
                if case .clear = action { cleanupNote.stringValue = cleanupText("indexCleared") }
                else { cleanupNote.stringValue = cleanupDescription }
            } catch {
                failedCleanup = action
                retryCleanup.isHidden = false
                if case .retention(.disabled) = action, CleanupStorage.retention == .disabled {
                    cleanupNote.stringValue = L10n.t("set.searchIndex.trashFailed", "索引存储已关闭，但原有索引尚未移到废纸篓。")
                } else {
                    cleanupNote.stringValue = L10n.t("set.cleanupIndex.failed", "无法更新清理索引。")
                }
            }
            cleanupNote.invalidateIntrinsicContentSize()
            cleanupPopup.selectItem(withTag: CleanupStorage.retention.rawValue)
            cleanupPopup.isEnabled = true
            clearCleanup.isEnabled = true
            CleanupStorage.notifyIndexChanged()
        }
    }

    @objc private func resetCleanupDecisions() {
        guard let reset = CleanupStorage.resetDecisions else { resetCleanup.isEnabled = false; return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = resetCleanup.title
        alert.informativeText = L10n.t("set.cleanupIndex.confirm", "将清除所有文件夹和图库的锁定、忽略、审核记录及待删除草稿。照片不会被删除。此操作无法撤销。")
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        alert.addButton(withTitle: resetCleanup.title).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try reset() } catch {
            let failure = NSAlert(error: error)
            failure.messageText = cleanupText("error")
            failure.informativeText = error.localizedDescription
            failure.runModal()
        }
    }

    private func configureIndexRetention(label: NSTextField) {
        let options: [(PhotoSearchIndexRetention, String)] = [
            (.disabled, L10n.t("set.searchIndex.disabled", "不存储索引")),
            (.sevenDays, L10n.t("set.searchIndex.sevenDays", "7 天")),
            (.thirtyDays, L10n.t("set.searchIndex.thirtyDays", "30 天")),
            (.oneYear, L10n.t("set.searchIndex.oneYear", "一年")),
            (.forever, L10n.t("set.searchIndex.forever", "永不清空")),
        ]
        indexRetentionPopup.identifier = NSUserInterfaceItemIdentifier("search-index-retention")
        indexRetentionPopup.setAccessibilityLabel(label.stringValue)
        for (option, title) in options {
            indexRetentionPopup.addItem(withTitle: title)
            indexRetentionPopup.lastItem?.tag = option.rawValue
        }
        indexRetentionPopup.target = self
        indexRetentionPopup.action = #selector(indexRetentionChanged)
    }

    @objc private func indexRetentionChanged() {
        guard let retention = PhotoSearchIndexRetention(rawValue: indexRetentionPopup.selectedTag()) else { return }
        applyIndexRetention(retention)
    }

    @objc private func retryIndexRetentionChange() {
        guard let failedIndexRetention else { return }
        applyIndexRetention(failedIndexRetention)
    }

    private func applyIndexRetention(_ retention: PhotoSearchIndexRetention) {
        guard !applyingIndexRetention else { return }
        applyingIndexRetention = true
        indexRetentionPopup.isEnabled = false
        retryIndexCleanup.isEnabled = false
        Task { @MainActor [weak self] in
            do {
                try await PhotoSearchIndex.shared.applyRetention(retention)
                self?.finishIndexRetentionChange(failed: nil)
            } catch {
                self?.finishIndexRetentionChange(failed: retention)
            }
        }
    }

    private func finishIndexRetentionChange(failed: PhotoSearchIndexRetention?) {
        applyingIndexRetention = false
        failedIndexRetention = failed
        indexRetentionPopup.isEnabled = true
        indexRetentionPopup.selectItem(withTag: PhotoSearchIndexRetention.selected.rawValue)
        retryIndexCleanup.isEnabled = true
        retryIndexCleanup.isHidden = failed == nil
        switch failed {
        case .disabled where PhotoSearchIndexRetention.selected == .disabled:
            indexRetentionNote.stringValue = L10n.t("set.searchIndex.trashFailed", "索引存储已关闭，但原有索引尚未移到废纸篓。")
        case .some:
            indexRetentionNote.stringValue = L10n.t("set.searchIndex.cleanupFailed", "无法清理搜索索引")
        case nil:
            indexRetentionNote.stringValue = indexRetentionDescription
        }
        indexRetentionNote.invalidateIntrinsicContentSize()
    }

    @objc private func themeChanged() {
        Theme.mode = Theme.Mode(rawValue: themePopup.selectedTag()) ?? .dark
    }

    @objc private func languageChanged() {
        AppLanguage.select(languagePopup.selectedItem?.representedObject as? String)
    }

    func reload() {
        peekNote.stringValue = L10n.f("set.openPeekNote", "从访达双击照片打开时，窗口直接收成照片的比例；按%1$@或 Esc 回到普通窗口。打开文件夹时还是普通窗口。", Shortcuts.combo(for: .peek)?.display ?? ShortcutAction.peek.title)
        let language = AppLanguage.selection
        languagePopup.select(languagePopup.itemArray.first { $0.representedObject as? String == language })
        if cleanupPopup.isEnabled { cleanupPopup.selectItem(withTag: CleanupStorage.retention.rawValue) }
        reloadBackgroundCleanup()
        resetCleanup.isEnabled = CleanupStorage.resetDecisions != nil
        if !applyingIndexRetention { indexRetentionPopup.selectItem(withTag: PhotoSearchIndexRetention.selected.rawValue) }
        let follows = FolderModel.followsFinder
        sortPopup.selectItem(withTag: follows ? -1 : UserDefaults.standard.integer(forKey: "sortKey"))
        descending.state = UserDefaults.standard.bool(forKey: "sortReversed") ? .on : .off
        descending.isEnabled = !follows   // 跟随访达时方向也跟访达
        keepRunning.state = AppDelegate.keepRunning ? .on : .off
        themePopup.selectItem(withTag: Theme.mode.rawValue)
        openPeek.state = ViewerViewController.openInPeek ? .on : .off
        peekKeep.state = ViewerViewController.peekKeepsPosition ? .on : .off
        newWindow.state = AppDelegate.openInNewWindow ? .on : .off
        autoUpdate.state = UpdateChecker.autoCheck ? .on : .off
        autoUpdate.isEnabled = UpdateChecker.feedURL != nil
        crashAsk.state = CrashReporter.askEnabled ? .on : .off
        crashAsk.isEnabled = CrashReporter.endpoint() != nil
        let status = DefaultViewer.status
        switch status {
        case .allDefault:
            defaultStatus.stringValue = L10n.t("set.isDefault", "Flipic 已是默认看图软件")
            defaultStatus.textColor = .labelColor
        case .partial(let matched, let total):
            defaultStatus.stringValue = L10n.f("set.partialDefault", "部分图片格式已是默认（%1$d / %2$d）", matched, total)
            defaultStatus.textColor = .secondaryLabelColor
        case .other(let name):
            defaultStatus.stringValue = L10n.f("set.currentDefault", "现在双击照片用「%@」打开", name)
            defaultStatus.textColor = .secondaryLabelColor
        }
        switch status {
        case .allDefault:
            makeDefault.isHidden = true
        case .partial:
            makeDefault.title = L10n.t("set.makeDefaultAll", "将全部格式设为默认")
            makeDefault.isHidden = false
        case .other:
            makeDefault.title = L10n.t("set.makeDefault", "设为默认看图软件")
            makeDefault.isHidden = false
        }
        if let app = ViewerViewController.storedEditorAppURL {
            editorName.stringValue = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
            editorName.textColor = .labelColor
            editorIcon.image = NSWorkspace.shared.icon(forFile: app.path)
            editorIcon.isHidden = false
            clearEditor.isHidden = false
        } else {
            editorName.stringValue = L10n.t("set.editorNone", "未设置")
            editorName.textColor = .secondaryLabelColor
            editorIcon.isHidden = true
            clearEditor.isHidden = true
        }
    }

    @objc private func makeDefaultViewer() {
        makeDefault.isEnabled = false
        DefaultViewer.makeInteractively(from: view.window) { [weak self] _ in
            guard let self else { return }
            self.makeDefault.isEnabled = true
            self.reload()
        }
    }

    /// 在看图窗口的提示条或菜单里设好了：设置开着时这一行跟着变
    @objc private func defaultViewerChanged() {
        if isViewLoaded { reload() }
    }

    @objc private func sortChanged() {
        let tag = sortPopup.selectedTag()
        FolderModel.followsFinder = tag == -1
        if tag >= 0 {
            UserDefaults.standard.set(tag, forKey: "sortKey")
            UserDefaults.standard.set(descending.state == .on, forKey: "sortReversed")
        }
        descending.isEnabled = tag != -1
        SettingsWindowController.notify(.sort)
    }

    @objc private func autoUpdateChanged() { UpdateChecker.autoCheck = autoUpdate.state == .on }
    @objc private func crashAskChanged() { CrashReporter.askEnabled = crashAsk.state == .on }

    @objc private func checkNow() {
        (NSApp.delegate as? AppDelegate)?.checkForUpdates(nil)
    }

    @objc private func newWindowChanged() { AppDelegate.openInNewWindow = newWindow.state == .on }
    @objc private func openPeekChanged() { ViewerViewController.openInPeek = openPeek.state == .on }
    @objc private func peekKeepChanged() { ViewerViewController.peekKeepsPosition = peekKeep.state == .on }
    @objc private func keepRunningChanged() { AppDelegate.keepRunning = keepRunning.state == .on }

    @objc private func chooseEditorApp() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("panel.chooseEditor", "选择后期软件")
        panel.prompt = L10n.t("panel.choose", "选择")
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            ViewerViewController.storedEditorAppURL = url
            self?.reload()
        }
    }

    @objc private func clearEditorApp() {
        ViewerViewController.storedEditorAppURL = nil
        reload()
    }
}

// MARK: - 看图

/// 看图时的样子和手感：翻页、星级、工具条、背景、缩略图、HDR、Esc、幻灯片
private final class ViewingSettingsPane: NSViewController, SettingsPane {
    private let fade = NSButton(checkboxWithTitle: L10n.t("menu.fadeTransition", "翻页渐变"), target: nil, action: nil)
    private let wrap = NSButton(checkboxWithTitle: L10n.t("set.wrap", "翻过最后一张回到第一张"), target: nil, action: nil)
    private let intervalPopup = NSPopUpButton()
    private let thumbPopup = NSPopUpButton()
    private let galleryLayout = NSPopUpButton()
    private let gallerySize = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let slideFade = NSButton(checkboxWithTitle: L10n.t("set.slideFade", "切换时渐变"), target: nil, action: nil)
    private let fadePopup = NSPopUpButton()
    private let escCloses = NSButton(checkboxWithTitle: L10n.t("menu.escCloses", "按 Esc 关闭窗口"), target: nil, action: nil)
    private let hdr = NSButton(checkboxWithTitle: L10n.t("set.hdrCheck", "显示 HDR 照片的高光"), target: nil, action: nil)
    private let hdrNote = note("")
    private let extCacheCheck = NSButton(checkboxWithTitle: L10n.t("set.extCacheCheck", "外接硬盘照片缓存到本机 SSD（翻图更快）"), target: nil, action: nil)
    private let extCacheSize = NSTextField(labelWithString: "")
    private lazy var clearExtCache = pillButton(L10n.t("set.extCacheClear", "清除缓存"), self, #selector(clearExtDiskCache))
    private let ratingBadge = NSButton(checkboxWithTitle: L10n.t("set.ratingBadge", "在照片底部显示星级"), target: nil, action: nil)
    private let videosCheck = NSButton(checkboxWithTitle: L10n.t("set.videosCheck", "在文件夹里显示视频"), target: nil, action: nil)
    private let mergeRawJPEG = WrapCheckbox(title: L10n.t("menu.mergePairs", "合并显示 JPG 和 RAW"))
    private let toolbarPopup: NSPopUpButton = {
        let p = NSPopUpButton()
        for (mode, title) in [(ViewerViewController.ToolbarMode.edges, L10n.t("set.toolbar.edges", "鼠标移到边上时显示")),
                              (.mouseMove, L10n.t("set.toolbar.move", "移动鼠标就显示")),
                              (.never, L10n.t("set.toolbar.never", "不显示"))] {
            p.addItem(withTitle: title)
            p.lastItem?.representedObject = mode.rawValue
        }
        return p
    }()
    private let fileNameCheck = WrapCheckbox(title: L10n.t("set.fileNameCheck2", "在左上角显示文件名"))
    private let backdropPopup = NSPopUpButton()
    private let recentsCheck = NSButton(checkboxWithTitle: L10n.t("set.recentsCheck", "记录并显示最近打开的文件夹"), target: nil, action: nil)
    private let transparencyCheck = NSButton(checkboxWithTitle: L10n.t("set.transparencyGrid", "透明的地方显示棋盘格"), target: nil, action: nil)
    private let liveText = NSButton(checkboxWithTitle: L10n.t("set.liveText", "自动识别图中文字"), target: nil, action: nil)
    private let rotSavePopup = NSPopUpButton()
    private let rotRemind = WrapCheckbox(title: L10n.t("set.rotRemind", "翻到别的照片时，提醒没保存的修改"))
    private let autoTranslate = WrapCheckbox(title: L10n.t("set.autoTranslate", "自动翻译照片说明"))
    private let infoLevel = WrapCheckbox(title: L10n.t("set.infoLevelAll", "默认显示全部照片信息"))
    private let infoMapCheck = WrapCheckbox(title: L10n.t("set.infoMap", "在信息面板里显示位置地图"))
    private let infoDockCheck = WrapCheckbox(title: L10n.t("set.infoDock", "照片信息贴在窗口右边，不挡住照片"))
    private let fitFillPopup: NSPopUpButton = {
        let p = NSPopUpButton()
        p.addItems(withTitles: [L10n.t("set.fill.off", "不铺满，整张放下"),
                                L10n.t("set.fill.fullscreen", "只在全屏时铺满"),
                                L10n.t("set.fill.always", "始终铺满")])
        return p
    }()

    override func loadView() {
        for sec in ViewerViewController.slideshowIntervals {
            intervalPopup.addItem(withTitle: L10n.f("slide.seconds", "%d 秒", sec))
            intervalPopup.lastItem?.tag = sec
        }
        for d in ViewerViewController.slideshowFadeDurations {
            fadePopup.addItem(withTitle: L10n.f("slide.fadeSeconds", "%@ 秒", Self.secondsText(d)))
            fadePopup.lastItem?.representedObject = d
        }
        let thumbNames = [L10n.t("set.thumbSmall", "小"), L10n.t("set.thumbMedium", "中"), L10n.t("set.thumbLarge", "大"), L10n.t("set.thumbXL", "特大")]
        for (name, size) in zip(thumbNames, FilmstripView.thumbSizes) {
            thumbPopup.addItem(withTitle: name)
            thumbPopup.lastItem?.tag = Int(size)
        }
        thumbPopup.action = #selector(thumbSizeChanged)
        galleryLayout.addItems(withTitles: [GalleryPreferences.fitTitle, GalleryPreferences.fillTitle])
        galleryLayout.setAccessibilityLabel(ShortcutAction.thumbnailGallery.title)
        galleryLayout.target = self
        galleryLayout.action = #selector(galleryLayoutChanged)
        gallerySize.widthAnchor.constraint(equalToConstant: 180).isActive = true
        gallerySize.setAccessibilityLabel(GalleryPreferences.sizeTitle)
        gallerySize.isContinuous = true
        gallerySize.target = self
        gallerySize.action = #selector(gallerySizeChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(galleryDidChange(_:)),
                                               name: SettingsWindowController.didChange, object: nil)
        for c in [intervalPopup, fadePopup, thumbPopup] as [NSControl] { c.target = self }
        fadePopup.action = #selector(slideFadeChanged)
        slideFade.target = self; slideFade.action = #selector(slideFadeChanged)
        intervalPopup.action = #selector(intervalChanged)
        fade.target = self; fade.action = #selector(fadeChanged)
        wrap.target = self; wrap.action = #selector(wrapChanged)
        escCloses.target = self; escCloses.action = #selector(escChanged)
        ratingBadge.target = self; ratingBadge.action = #selector(ratingBadgeChanged)
        toolbarPopup.target = self; toolbarPopup.action = #selector(toolbarChanged)
        videosCheck.target = self; videosCheck.action = #selector(videosChanged)
        mergeRawJPEG.target = self; mergeRawJPEG.action = #selector(mergeRawJPEGChanged)
        fileNameCheck.target = self; fileNameCheck.action = #selector(fileNameChanged)
        hdr.target = self; hdr.action = #selector(hdrChanged)
        extCacheCheck.target = self; extCacheCheck.action = #selector(extCacheChanged)
        extCacheSize.font = .systemFont(ofSize: 11.5)
        extCacheSize.textColor = .secondaryLabelColor
        let extCacheMetaRow = NSStackView(views: [extCacheSize, clearExtCache])
        extCacheMetaRow.spacing = 10
        extCacheMetaRow.alignment = .centerY
        let extCacheBox = NSStackView(views: [extCacheCheck, extCacheMetaRow])
        extCacheBox.orientation = .vertical
        extCacheBox.alignment = .leading
        extCacheBox.spacing = 6
        liveText.target = self; liveText.action = #selector(liveTextChanged)
        // 文件名的勾选单独一行；包一层 NSStackView，不当成说明行往上贴
        let fileNameRow = NSStackView(views: [fileNameCheck])
        fileNameRow.orientation = .vertical
        fileNameRow.alignment = .leading
        for (t, title) in [(2, L10n.t("set.bg.photo", "照片色磨砂")), (1, L10n.t("set.bg.glass", "磨砂玻璃")), (0, L10n.t("set.bg.black", "纯黑"))] {
            backdropPopup.addItem(withTitle: title)
            backdropPopup.lastItem?.tag = t
        }
        backdropPopup.target = self; backdropPopup.action = #selector(backdropChanged)
        transparencyCheck.target = self; transparencyCheck.action = #selector(transparencyChanged)
        recentsCheck.target = self; recentsCheck.action = #selector(recentsChanged)
        let backdropRow = NSStackView(views: [backdropPopup, transparencyCheck])
        backdropRow.orientation = .vertical
        backdropRow.alignment = .leading
        backdropRow.spacing = 8
        let pagingRow = NSStackView(views: [fade, wrap, mergeRawJPEG])
        pagingRow.orientation = .vertical
        pagingRow.alignment = .leading
        pagingRow.spacing = 6
        for (t, title) in [(Straighten.Target.ask, L10n.t("set.rotSave.ask", "每次询问")),
                           (.overwrite, L10n.t("rot.overwrite", "覆盖原文件")), (.copy, L10n.t("rot.exportCopy", "导出副本"))] {
            rotSavePopup.addItem(withTitle: title)
            rotSavePopup.lastItem?.representedObject = t.rawValue
        }
        rotSavePopup.target = self; rotSavePopup.action = #selector(rotSaveChanged)
        rotRemind.target = self; rotRemind.action = #selector(rotRemindChanged)
        let rotRow = NSStackView(views: [rotSavePopup, rotRemind])
        rotRow.orientation = .vertical
        rotRow.alignment = .leading
        rotRow.spacing = 8
        let slideFadeRow = NSStackView(views: [slideFade, fadePopup])
        slideFadeRow.spacing = 12
        var rows: [[NSView]] = [
            [label(L10n.t("set.paging", "翻页：")), pagingRow],
            [label(L10n.t("set.rating", "评分：")), ratingBadge],
            [label(L10n.t("set.infoDockLabel", "照片信息：")), infoDockCheck],
            spacerRow(infoLevel),
            [label(L10n.t("set.fitFillLabel", "适应窗口：")), fitFillPopup],
            spacerRow(note(L10n.t("set.fitFillNote3", "铺满按照片的长边放大：横图左右铺满，比屏幕高的话上下裁掉一点；竖图上下铺满，两边留边，不裁。适合全屏翻看、放幻灯片；挑片时要看整张，就选不铺满。裁剪和拉直时照样显示整张。"))),
            [label(L10n.t("set.videos", "视频：")), videosCheck],
            spacerRow(note(L10n.t("set.videosNote", "MP4、MOV、M4V 和照片一起列出，回车播放。只播系统自带能播的格式，不额外下载解码器。"))),
            [label(L10n.t("set.toolbar", "工具条：")), toolbarPopup],
            spacerRow(note(L10n.t("set.toolbarNote", "工具条显示时，悬停在右上角的问号上查看键位，点按可打开指南。隐藏工具条后仍可从「帮助」菜单查看。"))),
            spacerRow(fileNameRow),
            [label(L10n.t("set.backdrop", "背景：")), backdropRow],
            [label(L10n.t("set.thumbs", "缩略图：")), thumbPopup],
            [label(ShortcutAction.thumbnailGallery.title), galleryLayout],
            [label(GalleryPreferences.sizeTitle), gallerySize],
            [label(L10n.t("set.rotSave", "保存修改：")), rotRow],
            spacerRow(rotationNote),
            [label(L10n.t("set.recents", "最近打开：")), recentsCheck],
            spacerRow(note(L10n.t("set.recentsNote", "关掉后，开始页和「文件 › 最近打开」都不再列出文件夹，也不再记录。开会投屏前可以关掉。已有的记录不会删除。"))),
            [label(L10n.t("set.hdr", "HDR：")), hdr],
            spacerRow(hdrNote),
            [label(L10n.t("set.extCache", "外接盘加速：")), extCacheBox],
            spacerRow(note(L10n.t("set.extCacheNote", "把外接硬盘、存储卡、网络盘上的预览图与缩略图缓存到 Mac 内置 SSD（上限 500 MB，自动清理最旧的）。再次打开或重插同一块硬盘时翻图接近本地速度；原图改过会自动更新，放大到 100% 仍读原图。"))),
            [label(L10n.t("set.esc", "Esc 键：")), escCloses],
            spacerRow(note(L10n.t("set.escNote", "适应窗口时按 Esc 直接关闭，放大时先恢复。配合访达的 ⌘↓ 打开，可以当快速查看用。"))),
            [label(L10n.t("set.slideInterval", "幻灯片间隔：")), intervalPopup],
            [label(L10n.t("set.slideFadeLabel", "幻灯片渐变：")), slideFadeRow],
        ]
        // 系统没有翻译框架（macOS 15 之前）时整行不出现
        if CaptionTranslation.isAvailable {
            autoTranslate.target = self; autoTranslate.action = #selector(autoTranslateChanged)
            rows.insert(contentsOf: [
                [label(L10n.t("set.caption", "照片说明：")), autoTranslate],
                spacerRow(note(L10n.t("set.autoTranslateNote", "用系统自带的翻译在这台 Mac 上完成，译成界面语言，排在原文下面。只在翻译语言已经下载时自动翻译；还没下载的，点说明下面的「翻译」，系统会问要不要下载。"))),
            ], at: rows.firstIndex { ($0.first as? NSTextField)?.stringValue == L10n.t("set.recents", "最近打开：") } ?? rows.count)
        }
        infoMapCheck.target = self; infoMapCheck.action = #selector(infoMapChanged)
        infoLevel.target = self
        infoLevel.action = #selector(infoLevelChanged)
        infoDockCheck.target = self; infoDockCheck.action = #selector(infoDockChanged)
        fitFillPopup.target = self; fitFillPopup.action = #selector(fitFillChanged)
        rows.insert(contentsOf: [
            [label(L10n.t("set.infoMapLabel", "位置地图：")), infoMapCheck],
            spacerRow(note(L10n.t("set.infoMapNote", "地图来自 Apple 地图，和系统「地图」App 一样需要联网加载这一带的地图。关闭时，信息面板里只显示一个「显示地图」按钮，点了才加载。没有位置信息的照片不会加载地图。"))),
        ], at: rows.firstIndex { ($0.first as? NSTextField)?.stringValue == L10n.t("set.recents", "最近打开：") } ?? rows.count)
        // 系统不支持实况文本时整行不出现
        if TextRecognition.liveTextSupported {
            rows.insert(contentsOf: [
                [label(L10n.t("set.text", "文字：")), liveText],
                spacerRow(note(L10n.t("set.liveTextNote", "在一张照片上停留片刻后识别图中文字，可以直接选中、复制、查询。关掉后，「复制图中全部文字」仍可使用。"))),
            ], at: rows.firstIndex { $0.first is NSTextField && ($0.first as? NSTextField)?.stringValue == L10n.t("set.esc", "Esc 键：") } ?? rows.count)
        }
        let g = grid(rows)
        // 说明行紧贴上一行
        for (i, r) in rows.enumerated() where r.first === NSGridCell.emptyContentView && i > 0 && !(r.last is NSStackView) {
            g.row(at: i).topPadding = -4
        }
        view = host(g)
        reload()
    }

    private let rotationNote = note("")

    func reload() {
        func binding(_ action: ShortcutAction) -> String { Shortcuts.combo(for: action)?.display ?? action.title }
        rotationNote.stringValue = L10n.f("set.rotSaveNote", "旋转（%1$@）、裁剪和拉直（%2$@）后可按 %3$@ 保存。",
                                         binding(.rotateCW) + " / " + binding(.rotateCCW), binding(.straighten), binding(.saveRotation))
        fade.state = ZoomableImageView.fadeTransition ? .on : .off
        wrap.state = ViewerViewController.wrapAround ? .on : .off
        mergeRawJPEG.state = FolderModel.mergeRawJPEG ? .on : .off
        let sec = ViewerPeekSlideshowCoordinator.interval(in: .standard)
        intervalPopup.selectItem(withTag: sec)
        escCloses.state = ViewerViewController.escCloses ? .on : .off
        ratingBadge.state = ViewerViewController.showRatingBadge ? .on : .off
        if let item = toolbarPopup.itemArray.first(where: { ($0.representedObject as? String) == ViewerViewController.toolbarMode.rawValue }) {
            toolbarPopup.select(item)
        }
        videosCheck.state = Video.enabled ? .on : .off
        fileNameCheck.state = ViewerViewController.showFileName ? .on : .off
        backdropPopup.selectItem(withTag: ZoomableImageView.backdropStyle.rawValue)
        transparencyCheck.state = ZoomableImageView.showsTransparencyGrid ? .on : .off
        recentsCheck.state = Recents.enabled ? .on : .off
        thumbPopup.selectItem(withTag: Int(FilmstripView.thumbSize))
        reloadGallery()
        slideFade.state = ViewerViewController.slideshowFade ? .on : .off
        let hdrOK = ImageLoader.hdrSupported
        hdr.state = ImageLoader.hdrEnabled && hdrOK ? .on : .off
        hdr.isEnabled = hdrOK
        extCacheCheck.state = ExtDiskCache.enabled ? .on : .off
        refreshExtCacheSize()
        hdrNote.stringValue = hdrOK
            ? L10n.t("set.hdrNote", "iPhone 等拍的 HDR 照片，亮部会比普通白更亮，和系统「预览」看到的一样。HDR 照片占用的内存是普通照片的两倍。")
            : L10n.t("set.hdrUnsupported", "需要 macOS 14 或更新版本，以及支持 HDR 的屏幕（如 MacBook Pro 的 XDR 屏）。")
        let fd = ViewerViewController.slideshowFadeDuration
        if let item = fadePopup.itemArray.first(where: { ($0.representedObject as? Double) == fd }) { fadePopup.select(item) }
        fadePopup.isEnabled = slideFade.state == .on
        liveText.state = TextRecognition.autoAnalyze ? .on : .off
        if let item = rotSavePopup.itemArray.first(where: { ($0.representedObject as? String) == Straighten.saveTarget.rawValue }) {
            rotSavePopup.select(item)
        }
        rotRemind.state = Straighten.remindUnsaved ? .on : .off
        autoTranslate.state = CaptionTranslation.autoTranslate ? .on : .off
        infoLevel.state = InfoLevel.current == .all ? .on : .off
        infoMapCheck.state = LocationMap.autoShow ? .on : .off
        infoDockCheck.state = ViewerViewController.infoPanelDocked ? .on : .off
        fitFillPopup.selectItem(at: ZoomableImageView.fillMode)
    }

    @objc private func infoDockChanged() {
        ViewerViewController.infoPanelDocked = infoDockCheck.state == .on
        SettingsWindowController.notify(.infoDock)
    }

    @objc private func mergeRawJPEGChanged() {
        FolderModel.mergeRawJPEG = mergeRawJPEG.state == .on
        SettingsWindowController.notify(.mergeRawJPEG)
    }

    @objc private func fitFillChanged() {
        ZoomableImageView.fillMode = fitFillPopup.indexOfSelectedItem
        SettingsWindowController.notify(.fitFills)
    }

    @objc private func infoMapChanged() {
        LocationMap.autoShow = infoMapCheck.state == .on
    }

    @objc private func autoTranslateChanged() { CaptionTranslation.autoTranslate = autoTranslate.state == .on }
    @objc private func infoLevelChanged() { InfoLevel.current = infoLevel.state == .on ? .all : .common }

    @objc private func rotSaveChanged() {
        Straighten.saveTarget = Straighten.Target(rawValue: rotSavePopup.selectedItem?.representedObject as? String ?? "") ?? .ask
        SettingsWindowController.notify(.rotation)
    }

    @objc private func rotRemindChanged() {
        Straighten.remindUnsaved = rotRemind.state == .on
        SettingsWindowController.notify(.rotation)
    }

    @objc private func liveTextChanged() {
        TextRecognition.autoAnalyze = liveText.state == .on
        SettingsWindowController.notify(.liveText)
    }

    @objc private func intervalChanged() {
        UserDefaults.standard.set(intervalPopup.selectedTag(), forKey: ViewerPeekSlideshowCoordinator.intervalKey)
        SettingsWindowController.notify(.slideshow)
    }

    @objc private func fadeChanged() { ZoomableImageView.fadeTransition = fade.state == .on }
    @objc private func wrapChanged() { ViewerViewController.wrapAround = wrap.state == .on }
    @objc private func hdrChanged() {
        ImageLoader.hdrEnabled = hdr.state == .on
        SettingsWindowController.notify(.hdr)
    }

    @objc private func extCacheChanged() { ExtDiskCache.enabled = extCacheCheck.state == .on }

    @objc private func clearExtDiskCache() {
        clearExtCache.isEnabled = false
        ExtDiskCache.shared.clearAll { [weak self] in
            self?.refreshExtCacheSize()
        }
    }

    private func refreshExtCacheSize() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let bytes = ExtDiskCache.shared.diskUsageBytes()
            let text = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            DispatchQueue.main.async {
                guard let self else { return }
                self.extCacheSize.stringValue = L10n.f("set.extCacheUsage", "当前占用：%@", text)
                self.clearExtCache.isEnabled = bytes > 0
            }
        }
    }

    @objc private func slideFadeChanged() {
        ViewerViewController.slideshowFade = slideFade.state == .on
        if let d = fadePopup.selectedItem?.representedObject as? Double { ViewerViewController.slideshowFadeDuration = d }
        fadePopup.isEnabled = slideFade.state == .on
    }

    /// 0.5、1、1.5 这样按系统语言写小数
    static func secondsText(_ v: Double) -> String {
        let f = NumberFormatter()
        f.minimumFractionDigits = 0
        f.maximumFractionDigits = 1
        return f.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    private func reloadGallery() {
        galleryLayout.selectItem(at: GalleryPreferences.fill ? 1 : 0)
        gallerySize.doubleValue = GalleryPreferences.size
    }

    @objc private func galleryDidChange(_ note: Notification) {
        if ViewerSettingsChange.read(note) == .gallery { reloadGallery() }
    }

    @objc private func galleryLayoutChanged() {
        GalleryPreferences.fill = galleryLayout.indexOfSelectedItem == 1
        SettingsWindowController.notify(.gallery)
    }

    @objc private func gallerySizeChanged() {
        GalleryPreferences.size = gallerySize.doubleValue
        SettingsWindowController.notify(.gallery)
    }

    @objc private func thumbSizeChanged() {
        FilmstripView.thumbSize = CGFloat(thumbPopup.selectedTag())
        SettingsWindowController.notify(.thumbs)
    }

    @objc private func backdropChanged() {
        ZoomableImageView.backdropStyle = ZoomableImageView.BackdropStyle(rawValue: backdropPopup.selectedTag()) ?? .photo
        SettingsWindowController.notify(.backdrop)
    }

    @objc private func recentsChanged() { Recents.enabled = recentsCheck.state == .on }

    @objc private func transparencyChanged() {
        ZoomableImageView.showsTransparencyGrid = transparencyCheck.state == .on
        SettingsWindowController.notify(.transparencyGrid)
    }

    @objc private func fileNameChanged() {
        ViewerViewController.showFileName = fileNameCheck.state == .on
        SettingsWindowController.notify(.fileName)
    }

    @objc private func videosChanged() {
        Video.enabled = videosCheck.state == .on
        SettingsWindowController.notify(.videos)
    }

    @objc private func toolbarChanged() {
        ViewerViewController.toolbarMode = ViewerViewController.ToolbarMode(rawValue: toolbarPopup.selectedItem?.representedObject as? String ?? "") ?? .edges
        SettingsWindowController.notify(.toolbar)
    }

    @objc private func ratingBadgeChanged() {
        ViewerViewController.showRatingBadge = ratingBadge.state == .on
        SettingsWindowController.notify(.rating)
    }

    @objc private func escChanged() { ViewerViewController.escCloses = escCloses.state == .on }
}

// MARK: - 鼠标与触控板

private final class MouseSettingsPane: NSViewController, SettingsPane {
    private let wheelZoom = NSButton(radioButtonWithTitle: L10n.t("wheel.zoom", "缩放图片"), target: nil, action: nil)
    private let wheelNav = NSButton(radioButtonWithTitle: L10n.t("wheel.navigate", "切换上一张 / 下一张"), target: nil, action: nil)
    private let invert = NSButton(checkboxWithTitle: L10n.t("wheel.invert", "反转缩放方向"), target: nil, action: nil)
    private let invertNav = NSButton(checkboxWithTitle: L10n.t("wheel.invertNav", "反转翻页方向"), target: nil, action: nil)
    private let wheelNote = note("")
    private let mouseWheelAction = NSSegmentedControl(labels: [L10n.t("wheel.navigate", "切换上一张 / 下一张"),
                                                              L10n.t("wheel.zoom", "缩放图片")],
                                                     trackingMode: .selectOne, target: nil, action: nil)
    private let horizontalWheelAction = NSPopUpButton()
    private let commandWheelAction = note("")

    override func loadView() {
        horizontalWheelAction.addItems(withTitles: [L10n.t("hwheel.navigate", "切换上一张 / 下一张"), L10n.t("hwheel.pan", "放大后左右平移")])
        horizontalWheelAction.setAccessibilityLabel(L10n.t("set.hwheel", "鼠标横向滚轮："))
        horizontalWheelAction.target = self
        horizontalWheelAction.action = #selector(horizontalWheelChanged)
        mouseWheelAction.target = self
        mouseWheelAction.action = #selector(mouseWheelChanged)
        mouseWheelAction.setAccessibilityLabel(L10n.t("set.mouseWheel", "鼠标滚轮："))
        for b in [wheelZoom, wheelNav] { b.target = self; b.action = #selector(wheelChanged(_:)) }
        invert.target = self; invert.action = #selector(invertChanged)
        invertNav.target = self; invertNav.action = #selector(invertNavChanged)
        let radios = NSStackView(views: [wheelZoom, wheelNav])
        radios.orientation = .vertical
        radios.alignment = .leading
        radios.spacing = 6
        let g = grid([
            [label(L10n.t("set.mouseWheel", "鼠标滚轮：")), mouseWheelAction],
            [label(L10n.t("set.commandMouseWheel", "⌘ + 鼠标滚轮：")), commandWheelAction],
            [label(L10n.t("set.wheel", "触控板双指上下：")), radios],
            spacerRow(wheelNote),
            [label(L10n.t("set.navDirection", "翻页方向：")), invertNav],
            spacerRow(note(L10n.t("set.invertNavNote", "默认向下滚是下一张；勾选后方向相反，更接近手机滑动。"))),
            [label(L10n.t("set.zoomDirection", "缩放方向：")), invert],
            spacerRow(note(L10n.t("set.invertNote", "用 Mos 等工具改过滚轮方向导致缩放相反时勾选（不影响双指捏合）。"))),
            [label(L10n.t("set.trackpad", "触控板与侧键：")), note(L10n.t("set.trackpadNote", "触控板双指左右滑翻页、捏合缩放、双指轻点切换 100%；鼠标前进 / 后退侧键固定用于翻页。"))],
            [label(L10n.t("set.hwheel", "鼠标横向滚轮：")), horizontalWheelAction],
            spacerRow(note(L10n.t("set.hwheelNote", "仅对带拇指滚轮或左右拨轮的鼠标生效（如 MX Master）。"))),
        ])
        g.cell(atColumnIndex: 0, rowIndex: 2).yPlacement = .top
        g.row(at: 2).rowAlignment = .none
        g.row(at: 3).topPadding = -4
        g.row(at: 5).topPadding = -4
        g.row(at: 7).topPadding = -4
        view = host(g)
        reload()
    }

    func reload() {
        horizontalWheelAction.selectItem(at: ZoomableImageView.hWheelNavigates ? 0 : 1)
        let mouseZooms = ZoomableImageView.mouseWheelZooms
        mouseWheelAction.selectedSegment = mouseZooms ? 1 : 0
        commandWheelAction.stringValue = mouseZooms ? L10n.t("wheel.navigate", "切换上一张 / 下一张") : L10n.t("wheel.zoom", "缩放图片")
        let nav = ZoomableImageView.wheelNavigates
        wheelZoom.state = nav ? .off : .on
        wheelNav.state = nav ? .on : .off
        invert.state = ZoomableImageView.wheelZoomInverted ? .on : .off
        invertNav.state = ZoomableImageView.wheelNavInverted ? .on : .off
        wheelNote.stringValue = nav ? L10n.t("wheel.navigate.on", "按住 ⌘ 并用双指上下滑动即可缩放。")
                                    : L10n.t("wheel.zoom.on", "按住 ⌘ 并用双指滑动即可平移。")
    }

    @objc private func horizontalWheelChanged() {
        ZoomableImageView.hWheelNavigates = horizontalWheelAction.indexOfSelectedItem == 0
    }

    @objc private func mouseWheelChanged() {
        ZoomableImageView.mouseWheelZooms = mouseWheelAction.selectedSegment == 1
        reload()
    }

    @objc private func wheelChanged(_ sender: NSButton) {
        ZoomableImageView.wheelNavigates = sender === wheelNav
        reload()
    }

    @objc private func invertNavChanged() { ZoomableImageView.wheelNavInverted = invertNav.state == .on }

    @objc private func invertChanged() { ZoomableImageView.wheelZoomInverted = invert.state == .on }
}

// MARK: - 快捷键

/// 点一下进入录制，按下新的键或组合就保存（单个 ⌫、⌦、字母都可以）；Esc 取消。清除用这一行右边的「清除」
final class ShortcutRecorder: NSButton {
    var shortcut: ShortcutAction!
    var onRecord: ((KeyCombo?) -> Void)?
    private var suspension: HotKey.Suspension?
    private(set) var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            suspension = isRecording ? HotKey.suspend() : nil
            refresh()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            isRecording = false
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                center.removeObserver(self, name: name, object: window)
                if let newWindow { center.addObserver(self, selector: #selector(stopRecording), name: name, object: newWindow) }
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func stopRecording() { isRecording = false }

    convenience init(action: ShortcutAction) {
        self.init(frame: .zero)
        shortcut = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        target = self
        self.action = #selector(clicked)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 120).isActive = true
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    /// 键帽样式：平时是浅色描边的小方块，录制时换成强调色
    func refresh() { effectiveAppearance.performAsCurrentDrawingAppearance { restyleKey() } }

    private func restyleKey() {
        let text: String
        let color: NSColor
        if isRecording {
            text = L10n.t("sc.recording", "按下快捷键…")
            color = .white
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else if let c = Shortcuts.combo(for: shortcut) {
            text = c.display
            color = .labelColor
            layer?.backgroundColor = Theme.overlay(0.09).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(Shortcuts.isCustomized(shortcut) ? 0.45 : 0.12).cgColor
        } else {
            text = L10n.t("sc.none", "无")
            color = .tertiaryLabelColor
            layer?.backgroundColor = Theme.overlay(0.04).cgColor
            layer?.borderColor = Theme.overlay(0.08).cgColor
        }
        let weight: NSFont.Weight = Shortcuts.isCustomized(shortcut) ? .semibold : .medium
        attributedTitle = NSAttributedString(string: text, attributes: [
            .foregroundColor: color, .font: NSFont.systemFont(ofSize: 12.5, weight: weight)])
    }

    @objc private func clicked() {
        guard let window, window.makeFirstResponder(self) else { return }
        isRecording = window.firstResponder === self
    }

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        return super.resignFirstResponder()
    }

    /// 录制时连 ⌘ 组合也自己收下，不让菜单先响应
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        record(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { return super.keyDown(with: event) }
        record(event)
    }

    private func record(_ event: NSEvent) {
        guard let combo = KeyCombo(event: event) else { return }
        let mods = combo.modifiers
        if combo.keyCode == 53 && mods.isEmpty {
            isRecording = false
            return
        }
        withExtendedLifetime(suspension) {
            isRecording = false
            onRecord?(combo)
        }
    }

    /// 「清除」：这一项不再有快捷键
    func clear() {
        withExtendedLifetime(suspension) {
            isRecording = false
            onRecord?(nil)
        }
    }
}

/// 快捷键一行右边的「清除」：小号文字按钮，悬停时变亮
final class ShortcutClearButton: NSButton {
    private(set) weak var recorder: ShortcutRecorder?
    private var trackingArea: NSTrackingArea?

    convenience init(recorder: ShortcutRecorder) {
        self.init(frame: .zero)
        self.recorder = recorder
        isBordered = false
        target = self
        action = #selector(clicked)
        refusesFirstResponder = true
        toolTip = L10n.t("sc.clearTip", "去掉这一项的快捷键")
        setContentHuggingPriority(.required, for: .horizontal)
        // 「清除」和「恢复默认」两种文字宽度不同，按宽的那个定宽，各行的按键框保持对齐
        let font = NSFont.systemFont(ofSize: 11.5)
        let w = [L10n.t("sc.clear", "清除"), L10n.t("sc.restoreDefault", "恢复默认")]
            .map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 40
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: ceil(w) + 8).isActive = true
        style(hover: false)
    }

    /// 改过的项：按钮是「恢复默认」，点了回到默认键；默认就是现在这个键时才是「清除」
    var restores = false {
        didSet {
            toolTip = restores ? L10n.t("sc.restoreTip", "改回默认的快捷键") : L10n.t("sc.clearTip", "去掉这一项的快捷键")
            style(hover: false)
        }
    }

    private func style(hover: Bool) {
        attributedTitle = NSAttributedString(string: restores ? L10n.t("sc.restoreDefault", "恢复默认") : L10n.t("sc.clear", "清除"), attributes: [
            .foregroundColor: hover ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            .font: NSFont.systemFont(ofSize: 11.5)])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }
    override func mouseEntered(with event: NSEvent) { style(hover: true) }
    override func mouseExited(with event: NSEvent) { style(hover: false) }

    @objc private func clicked() { recorder?.clear() }
}

private final class ShortcutSettingsPane: NSViewController, SettingsPane, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    @objc private func updateRegistrationStatus() {
        let warning = L10n.t("sc.registrationFailed", "全局快捷键不可用，请换一个组合。")
        if HotKey.registrationFailed { status.stringValue = warning }
        else if status.stringValue == warning { status.stringValue = "" }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(updateRegistrationStatus), name: HotKey.registrationChanged, object: nil)
        updateRegistrationStatus()
    }
    private enum Row { case header(ShortcutAction.Group), item(ShortcutAction) }
    private var rows: [Row] = []
    private let search = NSSearchField()
    private let fixed = note("")
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")

    override func loadView() {
        let col = NSTableColumn(identifier: .init("main"))
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 32
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.gridStyleMask = []
        table.selectionHighlightStyle = .none
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let hint = note(L10n.t("sc.hint", "点右侧的按键，再按下新的组合，单个键也行（比如 ⌫）。Esc 取消，点「清除」去掉快捷键。带 ⌘ 的组合在菜单里也能看到。"))
        hint.preferredMaxLayoutWidth = 500
        search.identifier = .init("shortcuts.search")
        search.placeholderString = L10n.t("set.tab.shortcuts", "快捷键") + "   ·   " + ShortcutAction.info.title + ", ⌘F, …"
        search.setAccessibilityLabel(L10n.t("set.tab.shortcuts", "快捷键"))
        search.delegate = self
        fixed.preferredMaxLayoutWidth = 500
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let reset = pillButton(L10n.t("sc.reset", "全部恢复默认"), self, #selector(resetAll))
        let bottom = NSStackView(views: [status, reset])
        bottom.distribution = .fill
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let p = settingsPanel()
        p.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: p.topAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: p.bottomAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: p.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: p.trailingAnchor),
        ])
        let stack = NSStackView(views: [search, hint, p, fixed, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let v = NSView()
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 600),
            v.heightAnchor.constraint(equalToConstant: 580),
            stack.topAnchor.constraint(equalTo: v.topAnchor),
            stack.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            p.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            search.widthAnchor.constraint(equalTo: p.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: p.widthAnchor),
        ])
        view = v
    }

    private func name(for action: ShortcutAction) -> String {
        action == .playVideo ? L10n.t("guide.library", "系统照片图库") + " · " + action.title : action.title
    }

    func controlTextDidChange(_ obj: Notification) {
        reload()
        if !rows.isEmpty { table.scrollRowToVisible(0) }
    }

    func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        rows.removeAll(keepingCapacity: true)
        for group in ShortcutAction.Group.allCases {
            let matches = group.actions.filter { action in
                query.isEmpty || group.title.localizedStandardContains(query) || name(for: action).localizedStandardContains(query)
                    || Shortcuts.combo(for: action)?.display.localizedStandardContains(query) == true
            }
            guard !matches.isEmpty else { continue }
            rows.append(.header(group))
            rows.append(contentsOf: matches.map(Row.item))
        }
        fixed.stringValue = ContextHelp.fixed
        status.stringValue = rows.isEmpty ? "0   ·   “\(query)”" : ""
        updateRegistrationStatus()
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return row == 0 ? 28 : 40 }
        return 32
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let g):
            // 分组标题贴在行底部，上面留出和上一组的间隔
            let l = NSTextField(labelWithString: g.title)
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            l.textColor = .tertiaryLabelColor
            l.translatesAutoresizingMaskIntoConstraints = false
            let v = NSView()
            v.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18),
                l.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
            ])
            return v
        case .item(let a):
            let title = NSTextField(labelWithString: name(for: a))
            title.toolTip = title.stringValue
            title.lineBreakMode = .byTruncatingTail
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let rec = ShortcutRecorder(action: a)
            rec.onRecord = { [weak self] combo in self?.assign(combo, to: a) }
            // 没有快捷键时「清除」隐藏但占着位置，各行的按键框保持对齐
            let clear = ShortcutClearButton(recorder: rec)
            clear.restores = Shortcuts.isCustomized(a) && a.defaultCombo != nil
            // 没有可点的就透明并禁用，但照样占位，各行的按键框对齐
            let showsButton = Shortcuts.combo(for: a) != nil || clear.restores
            clear.alphaValue = showsButton ? 1 : 0
            clear.isEnabled = showsButton
            let row = NSStackView(views: [title, rec, clear])
            row.detachesHiddenViews = false
            row.setCustomSpacing(4, after: rec)
            row.distribution = .fill
            row.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 12)
            return row
        }
    }

    private func assign(_ combo: KeyCombo?, to action: ShortcutAction) {
        let freed = Shortcuts.combo(for: action)
        // 改过的项点「恢复默认」：回到默认键（默认键被别的操作占着时照常挪过来，并提示）
        if combo == nil, Shortcuts.isCustomized(action), let def = action.defaultCombo {
            assign(def, to: action)
            if status.stringValue.isEmpty {
                status.stringValue = L10n.f("sc.restoredDefault", "「%1$@」已恢复默认的 %2$@", action.title, def.display)
            }
            return
        }
        guard let combo else {
            let restored = Shortcuts.transaction {
                Shortcuts.set(nil, for: action)
                return freed.flatMap { Shortcuts.restoreDefaultOwner(of: $0, excluding: action) }
            }
            reload()
            if let restored, let freed {
                status.stringValue = L10n.f("sc.restored", "%1$@ 已还给「%2$@」", freed.display, restored.title)
            }
            return
        }
        if action == .toggleApp && !combo.isMenuCombo {
            NSSound.beep()
            reload()
            status.stringValue = L10n.t("sc.needsModifier", "全局快捷键要带 ⌘、⌥ 或 ⌃，单个键会和别的软件冲突")
            return
        }
        if Shortcuts.isReserved(combo) {
            NSSound.beep()
            reload()
            status.stringValue = L10n.f("sc.reserved", "%@ 是固定按键，不能改给别的操作", combo.display)
            return
        }
        let previous = Shortcuts.owner(of: combo, excluding: action)
        Shortcuts.transaction {
            if let previous { Shortcuts.set(nil, for: previous) }
            Shortcuts.set(combo, for: action)
            if let freed, !(freed.keyCode == combo.keyCode && freed.mods == combo.mods) {
                _ = Shortcuts.restoreDefaultOwner(of: freed)
            }
        }
        reload()
        if let previous {
            status.stringValue = L10n.f("sc.moved", "%1$@ 原来用于「%2$@」，那一项已清空", combo.display, previous.title)
        }
    }

    @objc private func resetAll() {
        Shortcuts.resetAll()
        reload()
    }
}
