#if DEBUG
import AppKit

/// Measure AppKit geometry in window coordinates, including changes between checkpoints.
@MainActor final class CleanupComparisonLayoutSelfTest {
    private let root: NSView
    private let comparison: CleanupComparisonView
    private let images: [ZoomableImageView]
    private let targets: [(String, NSView)]
    private let scale: CGFloat
    private let check: (Bool, String) -> Void
    private let directory: URL
    private let start = ProcessInfo.processInfo.systemUptime
    private var baseline = [String: CGRect]()
    private var states = [ZoomableImageView.ViewState]()
    private var measurements = ""
    private var worst: CGFloat = 0
    private var miss: String?
    let bar: CleanupFeedbackBar
    let undo: NSButton

    init?(_ flow: CleanupWindowController, directory: URL, check: @escaping (Bool, String) -> Void) {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        guard let window = flow.window, let root = window.contentView else { return nil }
        let views = descendants(root)
        guard let comparison = views.compactMap({ $0 as? CleanupComparisonView }).first,
              let bar = views.compactMap({ $0 as? CleanupFeedbackBar }).first,
              let undo = views.first(where: { $0.identifier?.rawValue == "cleanup.undo" }) as? NSButton else { return nil }
        let panes = comparison.subviews.flatMap(\.subviews).compactMap { $0 as? ComparePane }
        guard panes.count == 2 else { return nil }
        self.root = root
        self.comparison = comparison
        self.bar = bar
        self.undo = undo
        self.check = check
        self.directory = directory
        scale = window.backingScaleFactor
        images = panes.map(\.imageView)
        var controls: [(String, NSView)] = []
        for button in views.compactMap({ $0 as? NSButton }) {
            guard let id = button.identifier?.rawValue, id.hasPrefix("cleanup.") else { continue }
            let key = String(id.dropFirst(8))
            if ["actions", "later", "retain", "deleteAll", "keep", "stage"].contains(key) || key.hasSuffix(".0") || key.hasSuffix(".1") {
                controls.append((key, button))
            }
        }
        for (side, pane) in panes.enumerated() {
            guard let panel = pane.superview, let id = comparison.photoID(side: side), let name = flow.run?.photos[id]?.name,
                  let label = panel.subviews.first(where: { !$0.isHidden && ($0.toolTip == name || ($0 as? NSButton)?.action == NSSelectorFromString("selectPhoto:")) }) else { return nil }
            controls.append(("name.\(side)", label))
        }
        targets = controls
    }

    private func mode(_ index: Int) -> ToolbarButton? {
        comparison.subviews.compactMap { $0 as? GalleryModeSwitch }.first?.subviews
            .flatMap(\.subviews).compactMap { $0 as? ToolbarButton }.first { $0.tag == index }
    }

    func exerciseModes(_ label: String) async {
        guard let shared = comparison.subviews.compactMap({ $0 as? EpiczBeforeAfterView }).first,
              let split = mode(1), let alternate = mode(2) else { check(false, "shared comparison controls"); return }
        for _ in 0..<200 where !split.isEnabled { try? await Task.sleep(for: .milliseconds(10)) }
        check(split.isEnabled, "verified pair supports split")
        split.performClick(nil)
        root.layoutSubtreeIfNeeded()
        check(!shared.isHiddenOrHasHiddenAncestor && shared.viewState.fit, "split starts fitted")
        for image in [shared.beforeView, shared.afterView] {
            check(image.currentImage != nil && !image.imageFrame.isEmpty && image.bounds.insetBy(dx: -1, dy: -1).contains(image.imageFrame), "entire frame visible")
        }
        for (name, view) in targets where name.hasPrefix("name.") {
            check(view.convert(view.bounds, to: comparison).minY >= shared.frame.maxY, "identity below photo")
        }
        shared.splitPosition = 0.3
        saveScreenshot("split-" + label)
        shared.beforeView.zoom(toFitMultiple: 2)
        check(!shared.viewState.fit && shared.beforeView.viewState == shared.afterView.viewState, "synchronized zoom")
        shared.beforeView.fit()
        let id = comparison.activeID
        alternate.performClick(nil)
        comparison.togglePreview()
        check(shared.visibleSide != nil && comparison.activeID != id && comparison.showsPair, "flash follows active photo")
        comparison.togglePreview()
        check(comparison.activeID == id && shared.splitPosition == 0.3, "flash restores photo and divider")
        shared.splitPosition = 0.5
        mode(0)?.performClick(nil)
    }

    private func settle() async {
        // These geometry probes specifically exercise the two independent panes.
        mode(0)?.performClick(nil)
        root.layoutSubtreeIfNeeded()
        for _ in 0..<200 {
            if images.allSatisfy({ $0.currentImage != nil }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        root.layoutSubtreeIfNeeded()
        check(images.allSatisfy { $0.currentImage != nil && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }, "both comparison images loaded")
    }

    func exerciseViewport(_ flow: CleanupWindowController, pressSpace: () -> Void) async {
        await settle()
        let image = images[1]
        image.zoom(toFitMultiple: 3)
        image.debugPan(dx: 23, dy: 32)
        let state = image.viewState
        check(!state.fit && state.zoom > 1 && state.center != CGPoint(x: 0.5, y: 0.5), "zoom and pan")
        let width = image.bounds.width
        pressSpace()
        root.layoutSubtreeIfNeeded()
        check(images[0].isHiddenOrHasHiddenAncestor && image.bounds.width > width, "Space expands the active pane")
        pressSpace()
        root.layoutSubtreeIfNeeded()
        check(!images[0].isHiddenOrHasHiddenAncestor && image.bounds.width == width, "Space restores the pair")
        let size = root.bounds.size
        root.window?.setContentSize(NSSize(width: size.width + 120, height: size.height + 60))
        root.layoutSubtreeIfNeeded()
        check(image.bounds.width > width && !image.viewState.fit, "resizing a zoomed pair changes the canvas")
        root.window?.setContentSize(size)
        await measure("zoomed") {
            flow.feedback("sample.jpg")
            flow.refresh()
            checkpoint("zoomed-refresh", capture: true)
            bar.dismiss()
        }
        image.fit()
        check(images.allSatisfy { $0.viewState.fit }, "Fit restores both panes")
        guard let row = bar.superview, let label = bar.arrangedSubviews.first as? NSTextField else {
            check(false, "feedback row and label"); return
        }
        let point = NSPoint(x: row.frame.midX, y: row.frame.midY)
        check(!row.acceptsFirstResponder && row.hitTest(point) == nil, "empty feedback row is inert")
        let height = row.bounds.height, font = label.font
        label.font = .systemFont(ofSize: 32)
        flow.feedback("sample.jpg")
        root.layoutSubtreeIfNeeded()
        check(row.bounds.height > height && row.bounds.contains(bar.frame), "support a larger feedback font")
        label.font = font
        bar.dismiss()
        root.layoutSubtreeIfNeeded()
        check(row.bounds.height == height, "restore the original feedback height")
    }

    func exerciseTimer(_ flow: CleanupWindowController, realTime: Bool) async {
        let message = String(repeating: "Long filename — ", count: 18) + "fixture.jpg"
        flow.feedback(message, undoable: true)
        checkpoint("replacement", capture: realTime)
        let rect = undo.convert(undo.bounds, to: nil)
        let point = NSPoint(x: rect.midX, y: rect.midY)
        let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        check(!undo.isHiddenOrHasHiddenAncestor && undo.isEnabled && root.bounds.contains(undo.convert(undo.bounds, to: root)) &&
              hit === undo, "Undo survives a long message at \(rect) in \(bar.frame)")
        check(bar.arrangedSubviews.contains { ($0 as? NSTextField)?.toolTip == message }, "full message tooltip")
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.enterExitEvent(with: type, location: type == .mouseEntered ? point : .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: root.window?.windowNumber ?? 0,
                context: nil, eventNumber: 1, trackingNumber: 1, userData: nil)
        }
        guard let enter = event(.mouseEntered), let exit = event(.mouseExited) else { check(false, "tracking events"); return }
        if realTime { try? await Task.sleep(for: .seconds(1)) }
        else { bar.show(for: .milliseconds(150)) }
        bar.mouseEntered(with: enter)
        checkpoint("enter")
        try? await Task.sleep(for: realTime ? .milliseconds(6250) : .milliseconds(200))
        check(!bar.isHidden, "hover pauses expiry")
        checkpoint("hover")
        bar.mouseExited(with: exit)
        checkpoint("exit")
        let exited = ProcessInfo.processInfo.systemUptime
        while !bar.isHidden && ProcessInfo.processInfo.systemUptime - exited < 7 { try? await Task.sleep(for: .milliseconds(15)) }
        let remaining = ProcessInfo.processInfo.systemUptime - exited
        check(bar.isHidden && (!realTime || (4...5.9).contains(remaining)), "timer resumes remaining duration: \(remaining)")
        checkpoint("expired", capture: realTime)
    }

    private func sample(_ event: String, hitTest: Bool, initial: Bool = false) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        var line = String(format: "%.4f %@ %gx", elapsed, event, Double(scale))
        line += " feedback=\(!bar.isHidden) undo=\(!undo.isHiddenOrHasHiddenAncestor)"
        func record(_ name: String, _ frame: CGRect, target: NSView? = nil) {
            let rect = frame.applying(CGAffineTransform(scaleX: scale, y: scale))
            line += String(format: " %@=[%.2f,%.2f,%.2f,%.2f]", name, rect.minX, rect.minY, rect.maxX, rect.maxY)
            if hitTest && (target != nil || name.hasPrefix("canvas")) {
                check(root.bounds.contains(root.convert(frame, from: nil)), "\(name) inside window at \(event)")
            }
            if initial { baseline[name] = rect }
            guard let old = baseline[name] else { return }
            worst = max(worst, abs(old.minX - rect.minX), abs(old.minY - rect.minY), abs(old.maxX - rect.maxX), abs(old.maxY - rect.maxY))
            if hitTest, let target {
                let point = NSPoint(x: old.midX / scale, y: old.midY / scale)
                let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
                if hit !== target && hit?.isDescendant(of: target) != true { miss = name }
            }
        }
        for (name, view) in targets where !view.isHiddenOrHasHiddenAncestor {
            let interactive = view is NSButton || view is CleanupComparisonBadges
            record(name, view.convert(view.bounds, to: nil), target: interactive ? view : nil)
        }
        for (side, image) in images.enumerated() {
            record("canvas.\(side)", image.convert(image.bounds, to: nil))
            record("image.\(side)", image.convert(image.imageFrame, to: nil))
            let state = image.viewState
            line += " scale=\(image.displayedScale) fit=\(state.fit) zoom=\(state.zoom) center=\(state.center)"
            if state != states[side] { miss = "viewport \(side)" }
        }
        measurements += line + " maxPx=\(worst) missed=\(miss ?? "none")\n"
    }

    func checkpoint(_ name: String, capture: Bool = false) {
        root.layoutSubtreeIfNeeded()
        sample(name, hitTest: true)
        if capture { saveScreenshot(name) }
    }

    private func saveScreenshot(_ name: String) {
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { check(false, "capturing \(name)"); return }
        root.cacheDisplay(in: root.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { check(false, "encoding \(name)"); return }
        do { try png.write(to: directory.appendingPathComponent("\(name).png")) }
        catch { check(false, "saving \(name)") }
    }

    func measure(_ name: String, changes: () async -> Void) async {
        await settle()
        baseline.removeAll()
        worst = 0
        miss = nil
        measurements = ""
        states = images.map(\.viewState)
        sample(name, hitTest: true, initial: true)
        let callbacks = images.map(\.onImageFrameChange)
        for (side, image) in images.enumerated() {
            image.onImageFrameChange = { [weak self] in callbacks[side]?(); self?.sample("layer.\(side)", hitTest: false) }
        }
        let observers = ([comparison] + images + targets.map(\.1)).map { view in
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.sample("layout", hitTest: false) }
            }
        }
        defer {
            observers.forEach(NotificationCenter.default.removeObserver)
            for (side, image) in images.enumerated() { image.onImageFrameChange = callbacks[side] }
        }
        await changes()
        checkpoint("end")
        do { try measurements.write(to: directory.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8) }
        catch { check(false, "saving measurements for \(name)") }
        check(worst <= 1 && miss == nil, "\(name) moved \(worst) px, missed \(miss ?? "none")")
    }
}
#endif
