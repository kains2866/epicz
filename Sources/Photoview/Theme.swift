import AppKit

/// 设置 › 通用 › 外观：深色（默认）、浅色、跟随系统。
/// 换的是窗口外框：工作台的侧栏、宫格、检查器，设置、关于、反馈、更新窗口和弹出的对话框。
/// 照片底下（看图窗口、工作台的大图 / 单张 / 对比）一直是深色，看曝光和颜色不受影响
enum Theme {
    enum Mode: Int { case dark, light, system }

    static var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.integer(forKey: "appearanceMode")) ?? .dark }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "appearanceMode")
            apply()
        }
    }

    /// 启动时和改设置时调用；跟随系统时交给系统，系统切换深浅色时窗口自己跟着变
    static func apply() {
        switch mode {
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .system: NSApp.appearance = nil
        }
        startObserving()
        repaint()
    }

    /// 深浅两套取值的颜色，交给 NSColor 的地方（窗口底色、文字）会自己跟着外观变
    static func color(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }

    static func gray(dark: CGFloat, light: CGFloat) -> NSColor {
        color(dark: NSColor(calibratedWhite: dark, alpha: 1), light: NSColor(calibratedWhite: light, alpha: 1))
    }

    /// 深色时是白色叠一层、浅色时是黑色叠一层：悬停、选中、描边
    static func overlay(_ alpha: CGFloat) -> NSColor {
        color(dark: NSColor(white: 1, alpha: alpha), light: NSColor(white: 0, alpha: alpha * 0.8))
    }

    // MARK: - 统一窗口表面语义色

    /// 独立窗口与图库的统一中性底色（深色 #18191b 质感 / 浅色 #f5f5f7）
    static var windowSurface: NSColor { gray(dark: 0.095, light: 0.96) }
    /// 通顶侧栏底色（略深于主内容区，形成克制层次）
    static var sidebarSurface: NSColor { gray(dark: 0.075, light: 0.935) }
    /// 照片缩略图衬底色
    static var matteSurface: NSColor { gray(dark: 0.065, light: 0.91) }
    /// 卡片与输入区柔光底色
    static var cardSurface: NSColor { overlay(0.035) }
    /// 1pt 细分割线与卡片描边
    static var hairline: NSColor { overlay(0.085) }

    /// 统一配置透明标题栏、全高内容区与中性底色
    @MainActor static func styleWindow(_ window: NSWindow, hideTitle: Bool = true) {
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        if hideTitle { window.titleVisibility = .hidden }
        window.backgroundColor = windowSurface
    }

    // MARK: - 图层颜色

    /// layer 上的颜色是 CGColor，外观变了不会自己变：登记在这里，外观一变按各自视图的外观重新取一遍
    private struct Paint { var background: NSColor?; var border: NSColor? }
    private static let painted = NSMapTable<NSView, Box>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private final class Box { var paint: Paint; init(_ p: Paint) { paint = p } }

    static func paint(_ view: NSView, background: NSColor? = nil, border: NSColor? = nil) {
        view.wantsLayer = true
        let box = painted.object(forKey: view) ?? Box(Paint())
        if let background { box.paint.background = background }
        if let border { box.paint.border = border }
        painted.setObject(box, forKey: view)
        resolve(view, box.paint)
    }

    /// 视图挪进了外观不同的窗口（看图窗口一直是深色）时重新取一遍，在 viewDidChangeEffectiveAppearance 里调
    static func refresh(_ view: NSView) {
        if let b = painted.object(forKey: view) { resolve(view, b.paint) }
    }

    private static func resolve(_ view: NSView, _ p: Paint) {
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            if let c = p.background { view.layer?.backgroundColor = c.cgColor }
            if let c = p.border { view.layer?.borderColor = c.cgColor }
        }
    }

    static func repaint() {
        guard let e = painted.keyEnumerator().allObjects as? [NSView] else { return }
        for v in e { if let b = painted.object(forKey: v) { resolve(v, b.paint) } }
    }

    private static var observer: NSKeyValueObservation?
    private static func startObserving() {
        guard observer == nil else { return }
        // 跟随系统时系统切换深浅色，NSApp 的外观会变；手动改设置也走这里
        observer = NSApp.observe(\.effectiveAppearance) { _, _ in
            DispatchQueue.main.async { repaint() }
        }
    }
}

/// Appearance-aware neutral rounded card surface shared across utility windows.
final class ThemeCardView: NSView {
    init(background: NSColor = Theme.cardSurface, border: NSColor? = Theme.hairline, cornerRadius: CGFloat = 10) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = border == nil ? 0 : 1
        Theme.paint(self, background: background, border: border)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

/// Appearance-aware 1pt horizontal or vertical divider.
final class ThemeHairline: NSView {
    init(horizontal: Bool = true) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        Theme.paint(self, background: Theme.hairline)
        if horizontal { heightAnchor.constraint(equalToConstant: 1).isActive = true }
        else { widthAnchor.constraint(equalToConstant: 1).isActive = true }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        Theme.refresh(self)
    }
}

/// Restrained neutral selection highlight for sidebar and list tables (replaces loud system blue).
final class ThemeNeutralRowView: NSTableRowView {
    private let horizontalInset: CGFloat
    private let cornerRadius: CGFloat

    init(horizontalInset: CGFloat = 8, cornerRadius: CGFloat = 8) {
        self.horizontalInset = horizontalInset
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: horizontalInset, dy: 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
        Theme.color(dark: NSColor.white.withAlphaComponent(0.14), light: .white).setFill()
        path.fill()
        Theme.overlay(0.10).setStroke()
        NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: cornerRadius, yRadius: cornerRadius).stroke()
    }
}
