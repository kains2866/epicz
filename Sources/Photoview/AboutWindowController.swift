import AppKit

@MainActor final class AboutWindowController: NSWindowController {
    static let shared = AboutWindowController(window: nil)

    func present() {
        // AppKit can report a loaded controller after init(window: nil).
        if window == nil { loadWindow() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    override func loadWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 680),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.t("menu.about", "关于 Flipic")
        window.isReleasedWhenClosed = false

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 580, height: 680))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 580, height: 680))
        textView.isEditable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 26, height: 26)
        textView.autoresizingMask = [.width]
        textView.textStorage?.setAttributedString(aboutContent())
        scroll.documentView = textView
        // 右上角「反馈建议…」，和标题同一行，跟着内容一起滚动
        if FeedbackWindowController.configuredEndpoint != nil {
            let feedback = NSButton(title: L10n.t("menu.feedback", "反馈建议…"), target: NSApp.delegate,
                                    action: #selector(AppDelegate.showFeedback(_:)))
            feedback.bezelStyle = .rounded
            feedback.sizeToFit()
            feedback.frame.origin = NSPoint(x: textView.frame.width - feedback.frame.width - 22, y: 24)
            feedback.autoresizingMask = [.minXMargin, .maxYMargin]
            textView.addSubview(feedback)
        }
        window.contentView = scroll
        window.center()

        self.window = window
    }

    private func aboutContent() -> NSAttributedString {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        var body = L10n.t("about.body", "")
        body += "\n\nFlipic Lens © 2026 xmasdong · MIT"
        let shortcuts = L10n.t("sc.body", "")
        let full = body + "\n\n■ " + L10n.t("about.shortcutsTitle", "快捷键") + "\n" + shortcuts

        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4
        para.paragraphSpacing = 6

        let out = NSMutableAttributedString()
        out.append(NSAttributedString(string: "\(AppInfo.name) \(version)\n\n", attributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .bold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para,
        ]))
        for line in full.components(separatedBy: "\n") {
            let isHeading = line.hasPrefix("■")
            out.append(NSAttributedString(string: line + "\n", attributes: [
                .font: isHeading ? NSFont.systemFont(ofSize: 14.5, weight: .semibold)
                                 : NSFont.systemFont(ofSize: 12.5),
                .foregroundColor: isHeading ? NSColor.labelColor : NSColor.secondaryLabelColor,
                .paragraphStyle: para,
            ]))
        }
        return out
    }

}
