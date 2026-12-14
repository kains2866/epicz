#if DEBUG
import AppKit

/// `Flipic --hwheeltest <工作文件夹>`：鼠标横向滚轮 / 侧键翻页自测。最后一行 HWHEEL summary
extension ViewerViewController {
    func runHWheelTest(outDir: String) {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ what: String) {
            checks += 1
            if !ok { failures += 1 }
            print("HWHEEL \(ok ? "ok  " : "FAIL") \(what)")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: outDir).appendingPathComponent("hwheel")
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        func writeJPEG(_ url: URL, _ color: NSColor) {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 1200, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            color.setFill(); NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .jpeg, properties: [:])?.write(to: url)
        }
        let urls = ["a", "b", "c"].map { root.appendingPathComponent("\($0).jpg") }
        for (u, c) in zip(urls, [NSColor.systemRed, .systemGreen, .systemBlue]) { writeJPEG(u, c) }

        let ud = UserDefaults.standard
        let savedKeys = ["hWheelNavigates", "wheelNavigates", "mouseWheelZooms", "wheelNavInverted", "wheelZoomInverted", "wrapAround"]
        let saved = savedKeys.map { ud.object(forKey: $0) }
        func finish() {
            for (k, v) in zip(savedKeys, saved) { if let v = v { ud.set(v, forKey: k) } else { ud.removeObject(forKey: k) } }
            print("HWHEEL summary checks=\(checks) failures=\(failures)")
            exit(failures == 0 ? 0 : 1)
        }

        func hwheel(_ dx: Int32) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: dx, wheel3: 0),
                  let e = NSEvent(cgEvent: cg) else { check(false, "合成横向滚轮事件失败"); return }
            imageView.scrollWheel(with: e)
        }
        func vwheel(_ dy: Int32, command: Bool = false, precise: Bool = false, phase: Int64 = 0,
                    momentum: Int64 = 0, testingAnchor: Bool = false) {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                                      wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else {
                check(false, "could not create a vertical scroll event")
                return
            }
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
            event.flags = command ? .maskCommand : []
            if testingAnchor {
                let bounds = imageView.bounds
                let position = imageView.convert(NSPoint(x: bounds.width * 0.4, y: bounds.height * 0.6), to: nil)
                event.location = CGPoint(x: position.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - position.y)
            }
            guard let scroll = NSEvent(cgEvent: event), scroll.hasPreciseScrollingDeltas == precise else {
                check(false, "vertical scroll event has the wrong precision")
                return
            }
            let anchor = imageView.convert(scroll.locationInWindow, from: nil)
            let pointBefore = imageView.debugImagePoint(anchor)
            imageView.scrollWheel(with: scroll)
            if testingAnchor {
                let pointAfter = imageView.debugImagePoint(anchor)
                check(imageView.bounds.contains(anchor) && abs(anchor.x - imageView.bounds.midX) > 10,
                      "synthetic zoom event uses an off-center anchor inside the image view")
                check(hypot(pointAfter.x - pointBefore.x, pointAfter.y - pointBefore.y) < 0.1,
                      "Command + wheel keeps the image point beneath the cursor fixed")
            }
        }
        func side(_ n: Int) {
            guard let button = CGMouseButton(rawValue: UInt32(n)),
                  let cg = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: button),
                  let e = NSEvent(cgEvent: cg) else { check(false, "合成侧键事件失败"); return }
            check(e.buttonNumber == n, "合成的侧键 buttonNumber=\(e.buttonNumber) 期望 \(n)")
            imageView.otherMouseDown(with: e)
        }
        func name() -> String { folder.current?.url.lastPathComponent ?? "-" }

        var steps: [(delay: Double, action: () -> Void)] = []
        func at(_ delay: Double, _ action: @escaping () -> Void) { steps.append((delay, action)) }
        func runStep(_ index: Int) {
            guard index < steps.count else { return }
            let step = steps[index]
            DispatchQueue.main.asyncAfter(deadline: .now() + step.delay) {
                step.action()
                runStep(index + 1)
            }
        }

        ud.set(false, forKey: "wheelNavigates")
        ud.set(false, forKey: "wheelNavInverted")
        ud.set(false, forKey: "wheelZoomInverted")
        ud.removeObject(forKey: "hWheelNavigates")
        ud.removeObject(forKey: "mouseWheelZooms")
        open(url: urls[0])
        at(1.5) { check(name() == "a.jpg", "打开后显示 a.jpg（实际 \(name())）") ; check(ZoomableImageView.hWheelNavigates, "横向滚动默认切换照片") }
        at(0.3) { hwheel(-1) }
        at(0.5) { check(name() == "b.jpg", "横向滚轮向左一格 -> 下一张（实际 \(name())）") }
        at(0.3) { hwheel(-1) }
        at(0.5) { check(name() == "c.jpg", "再向左一格 -> c.jpg（实际 \(name())）") }
        at(0.3) { hwheel(1) }
        at(0.5) { check(name() == "b.jpg", "横向滚轮向右一格 -> 上一张（实际 \(name())）") }
        at(0.3) { ZoomableImageView.wheelNavInverted = true; hwheel(-1) }
        at(0.5) { check(name() == "a.jpg", "反转翻页方向后，向左一格 -> 上一张（实际 \(name())）"); ZoomableImageView.wheelNavInverted = false }
        // 设成「左右移动图片」：适应窗口时不动
        at(0.3) { ZoomableImageView.hWheelNavigates = false; self.imageView.fit() }
        at(0.3) { hwheel(-1) }
        at(0.5) { check(name() == "a.jpg", "设成移动图片、适应窗口时横向滚轮不翻页（实际 \(name())）"); ZoomableImageView.hWheelNavigates = true }
        // 侧键
        at(0.3) { side(4) }
        at(0.5) { check(name() == "b.jpg", "侧键 4（前进）-> 下一张（实际 \(name())）") }
        at(0.3) { side(3) }
        at(0.5) { check(name() == "a.jpg", "侧键 3（后退）-> 上一张（实际 \(name())）") }
        var before: CGFloat = 0
        at(0.3) { self.imageView.fit(); vwheel(-1); vwheel(-1) }
        at(0.5) { check(name() == "b.jpg", "vertical mouse wheel down advances one photo with rate limiting") }
        at(0.3) { vwheel(1) }
        at(0.5) { check(name() == "a.jpg", "vertical mouse wheel up returns to the previous photo") }
        at(0.3) { vwheel(-1) }
        at(0.5) {
            check(name() == "b.jpg", "Command + wheel starts on the middle photo")
            self.imageView.fit()
            before = self.imageView.displayedScale
            vwheel(-4, command: true, testingAnchor: true)
        }
        at(0.5) {
            check(self.imageView.displayedScale > before, "Command + vertical mouse wheel zooms in")
            check(name() == "b.jpg", "Command + vertical mouse wheel keeps the current photo")
            before = self.imageView.displayedScale
            vwheel(1, command: true)
        }
        at(0.5) {
            check(self.imageView.displayedScale < before && !self.imageView.isFit && name() == "b.jpg",
                  "Command + wheel in the opposite direction zooms out without paging")
            before = self.imageView.displayedScale
            ZoomableImageView.wheelZoomInverted = true
            vwheel(-1, command: true)
        }
        at(0.5) {
            check(self.imageView.displayedScale < before && !self.imageView.isFit && name() == "b.jpg",
                  "Command + wheel honors reverse zoom")
            ZoomableImageView.wheelZoomInverted = false
            vwheel(-1)
        }
        at(0.5) { check(name() == "c.jpg", "vertical mouse wheel still pages when zoomed") }
        at(0.3) { ZoomableImageView.wheelNavInverted = true; vwheel(-1) }
        at(0.5) {
            check(name() == "b.jpg", "vertical mouse wheel honors reverse navigation")
            ZoomableImageView.wheelNavInverted = false
        }
        at(0.3) { self.imageView.fit(); before = self.imageView.displayedScale; vwheel(-60, precise: true, phase: 1) }
        at(0.5) {
            check(self.imageView.displayedScale > before && name() == "b.jpg", "trackpad zoom preference still zooms without paging")
            self.imageView.fit()
            ZoomableImageView.wheelNavigates = true
            vwheel(-3, precise: true, phase: 1)
            vwheel(0, precise: true, phase: 4)
            vwheel(-60, precise: true, momentum: 2)
        }
        at(0.3) {
            check(name() == "b.jpg", "trackpad momentum does not page after a short swipe")
            vwheel(-3, precise: true, phase: 1)
            for _ in 0..<6 { vwheel(-50, precise: true, phase: 2) }
            vwheel(0, precise: true, phase: 4)
        }
        at(0.5) {
            check(name() == "c.jpg", "trackpad paging preference advances once per gesture")
            vwheel(3, precise: true, phase: 1)
            for _ in 0..<6 { vwheel(50, precise: true, phase: 2) }
            vwheel(0, precise: true, phase: 4)
        }
        at(0.5) { check(name() == "b.jpg", "a new trackpad gesture can page again") }
        at(0.3) { vwheel(-2, precise: true) }
        at(0.3) {
            check(name() == "c.jpg", "phase-less precise wheel advances after a completed trackpad gesture")
            ZoomableImageView.wheelNavigates = false
            vwheel(2, precise: true)
        }
        at(0.3) {
            check(name() == "b.jpg", "phase-less precise wheel goes back with trackpad set to zoom")
            self.imageView.fit()
            before = self.imageView.displayedScale
            vwheel(-60, command: true, precise: true)
        }
        at(0.3) {
            check(self.imageView.displayedScale > before && name() == "b.jpg", "Command and precise wheel zoom without paging")
        }
        for precise in [false, true] {
            at(0.3) {
                ud.set(true, forKey: "mouseWheelZooms")
                self.imageView.fit()
                before = self.imageView.displayedScale
                vwheel(precise ? -240 : -4, precise: precise, testingAnchor: true)
            }
            at(0.4) {
                check(self.imageView.displayedScale > before && name() == "b.jpg", "swapped wheel zooms without paging")
                vwheel(-2, command: true, precise: precise)
            }
            at(0.4) {
                check(name() == "c.jpg", "swapped Command-wheel pages while zoomed")
                vwheel(2, command: true, precise: precise)
            }
            at(0.4) { check(name() == "b.jpg", "swapped Command-wheel returns to the previous photo") }
        }
        at(0.3) { ud.set(false, forKey: "mouseWheelZooms") }
        func bouncing() -> Bool {
            self.imageView.layer?.sublayers?.contains { $0.animation(forKey: "endBounce") != nil } == true
        }
        at(0.3) { Self.wrapAround = false; self.goFirst(nil) }
        for precise in [false, true] {
            at(0.12) { vwheel(1, precise: precise); check(name() == "a.jpg" && !bouncing(), "wheel stays still at first photo") }
        }
        at(0.12) { vwheel(-1); check(name() == "b.jpg", "wheel reverses away from first photo") }
        at(0.12) { vwheel(-1) }
        for precise in [true, false] {
            at(0.12) { vwheel(-1, precise: precise); check(name() == "c.jpg" && !bouncing(), "wheel stays still at last photo") }
        }
        at(0.12) { vwheel(1); check(name() == "b.jpg", "wheel reverses away from last photo") }
        at(0.3) { self.goFirst(nil); self.navigateBackward(nil); check(bouncing(), "keyboard boundary feedback is preserved") }
        at(0.4) { Self.wrapAround = true; vwheel(1); check(name() == "c.jpg", "wheel wraps backward when enabled") }
        at(0.12) { vwheel(-1); check(name() == "a.jpg", "wheel wraps forward when enabled") }
        at(0.3) {
            Self.wrapAround = false
            self.open(urls: [urls[0], urls[1]])
        }
        at(0.3) { vwheel(-1); check(name() == "b.jpg", "wheel navigates within the selection") }
        at(0.12) {
            hwheel(-1)
            check(name() == "b.jpg" && !bouncing(), "horizontal wheel stays still at the selection boundary")
        }
        at(0.3) { finish() }
        runStep(0)
    }
}
#endif
