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
        Theme.styleWindow(window)
        window.minSize = NSSize(width: 420, height: 360)
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 680))
        let headerBar = NSView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(labelWithString: window.title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .labelColor
        heading.translatesAutoresizingMaskIntoConstraints = false
        let headerLine = ThemeHairline()
        headerBar.addSubview(heading)
        headerBar.addSubview(headerLine)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 580, height: 636))
        textView.isEditable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 26, height: 22)
        textView.autoresizingMask = [.width]
        textView.textStorage?.setAttributedString(aboutContent())
        scroll.documentView = textView

        if FeedbackWindowController.configuredEndpoint != nil {
            let feedback = NSButton(title: L10n.t("menu.feedback", "反馈建议…"), target: NSApp.delegate,
                                    action: #selector(AppDelegate.showFeedback(_:)))
            feedback.bezelStyle = .rounded
            feedback.controlSize = .small
            feedback.translatesAutoresizingMaskIntoConstraints = false
            headerBar.addSubview(feedback)
            NSLayoutConstraint.activate([
                heading.trailingAnchor.constraint(lessThanOrEqualTo: feedback.leadingAnchor, constant: -12),
                feedback.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -16),
                feedback.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            ])
        }

        root.addSubview(headerBar)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 40),
            heading.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 72),
            heading.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            headerLine.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            headerLine.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window.contentView = root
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
