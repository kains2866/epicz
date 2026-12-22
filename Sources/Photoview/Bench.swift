#if DEBUG
import AppKit
import Darwin

/// --bench <文件夹>：自动翻页跑分，输出内存峰值、翻页出图延迟、主线程最长卡顿（仅诊断用）
enum BenchProbe {
    static var enabled = false
    static let traceNav = CommandLine.arguments.contains("--fadeseq")
    private static var navAt: CFAbsoluteTime?
    static var fullWidth = 0
    /// 每次翻页的序号、按下时刻；首个像素（草图或清晰图）与清晰图各自的到达延迟，按序号记
    private static var navSeq = 0
    private static var lastNavAt: CFAbsoluteTime = 0
    private static var sharpPending = false
    private static var firstPixel: [Int: Double] = [:]
    private static var sharpAt: [Int: Double] = [:]
    /// 屏幕上有过图之后，又出现「当前没图」的采样次数（内存压力测试用：当前照片不能变空白）
    private static var hadImage = false
    private static var blankSamples = 0

    private static let trace = ProcessInfo.processInfo.environment["BENCH_TRACE"] != nil
    private static let t0 = CFAbsoluteTimeGetCurrent()
    static func log(_ what: @autoclosure () -> String) {
        if trace { print(String(format: "BENCHTRACE %7.1f %@", (CFAbsoluteTimeGetCurrent() - t0) * 1000, what())) }
    }

    static func navigated() {
        guard enabled else { return }
        log("nav \(navSeq + 1)")
        navAt = CFAbsoluteTimeGetCurrent()
        lastNavAt = navAt!
        navSeq += 1
        sharpPending = true
    }

    /// 新图第一次上屏时调用（草图也算）
    static func adopted() {
        log("adopt")
        guard enabled, let t = navAt else { return }
        let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
        firstPixel[navSeq] = ms
        navAt = nil
    }

    /// 当前照片的清晰图（屏幕尺寸预览或原图）上屏时调用
    static func sharpShown() {
        log("sharp")
        guard enabled, sharpPending else { return }
        sharpAt[navSeq] = (CFAbsoluteTimeGetCurrent() - lastNavAt) * 1000
        sharpPending = false
    }

    private static func stats(_ v: [Double]) -> String {
        let s = v.sorted()
        guard !s.isEmpty else { return "n=0" }
        let p95 = s[Int(ceil(0.95 * Double(s.count))) - 1]
        return String(format: "n=%d p50=%.0fms p95=%.0fms max=%.0fms", s.count, s[s.count / 2], p95, s.last!)
    }

    static func footprintMB() -> Double {
        memoryMiB()?.footprint ?? -1
    }

    static func memoryMiB() -> (footprint: Double, rss: Double)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS, info.phys_footprint > 0, info.resident_size > 0 else { return nil }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.resident_size) / 1_048_576)
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    static func run(folder: String, open: (URL) -> Void, forward: @escaping () -> Void, backward: @escaping () -> Void,
                    zoomActual: @escaping () -> Void,
                    state: @escaping () -> String = { "" }, hasImage: @escaping () -> Bool = { true },
                    capture: @escaping (String) -> Void = { _ in }, shownLevel: @escaping () -> String = { "" }) {
        enabled = true
        let env = ProcessInfo.processInfo.environment
        // BENCH_PRESSURE_MS=500：每 500ms 直接触发一次内存压力处理（BENCH_PRESSURE=critical 时按严重级别），模拟忙碌的 16GB Mac
        var pressureTimer: Timer?
        if let ms = Double(env["BENCH_PRESSURE_MS"] ?? ""), ms > 0 {
            let critical = env["BENCH_PRESSURE"] == "critical"
            pressureTimer = Timer(timeInterval: ms / 1000, repeats: true) { _ in ImageLoader.shared.handleMemoryPressure(critical: critical) }
            RunLoop.main.add(pressureTimer!, forMode: .common)
        }
        var peak = 0.0
        var maxGap = 0.0
        var phase = "open"
        var phaseGap: [String: Double] = [:]
        var last = CFAbsoluteTimeGetCurrent()
        let sampler = Timer(timeInterval: 0.016, repeats: true) { _ in
            let now = CFAbsoluteTimeGetCurrent()
            let gap = (now - last) * 1000
            maxGap = max(maxGap, gap)
            phaseGap[phase] = max(phaseGap[phase] ?? 0, gap)
            last = now
            peak = max(peak, footprintMB())
            if hasImage() { hadImage = true } else if hadImage { blankSamples += 1 }
        }
        RunLoop.main.add(sampler, forMode: .common)
        let cpu0 = cpuSeconds()
        navigated()
        let openSeq = navSeq
        let fastSeq = (openSeq + 1)...(openSeq + 40)
        let slowSeq = (fastSeq.upperBound + 1)...(fastSeq.upperBound + 20)
        let leadSeq = (slowSeq.upperBound + 1)...(slowSeq.upperBound + 10)
        let reverseSeq = (leadSeq.upperBound + 1)...(leadSeq.upperBound + 5)
        open(URL(fileURLWithPath: folder))

        // 每一步按点准时触发：asyncAfter 默认允许约 10% 的误差，2 秒后的 30ms 连按会被合并成三五个一批同时到，
        // 不像真实的按键重复。BENCH_LOOSE=1 时按旧方式排（与旧版跑分对照用）
        let loose = env["BENCH_LOOSE"] != nil
        let start = DispatchTime.now()
        func at(_ t: Double, _ block: @escaping () -> Void) {
            if loose {
                DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: block)
                return
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            timer.schedule(deadline: start + t, leeway: .milliseconds(1))
            timer.setEventHandler { block(); timer.cancel() }
            timer.resume()
        }
        var t = 2.0
        let afterOpen = { () -> Double in footprintMB() }
        var openMB = 0.0
        at(t) { openMB = afterOpen() }
        // 快速连翻 40 次（默认 120ms 一张，模拟按住方向键；BENCH_FAST_MS 可改，系统最快的按键重复约 30ms）
        let fastStep = (Double(env["BENCH_FAST_MS"] ?? "") ?? 120) / 1000
        at(t) { phase = "fast" }
        // BENCH_SHOTS=<文件夹>：快翻到第 20、30 下时（下一下之前）和停下来 1 秒后各截一张本窗口，看草图摆得对不对
        let shots = env["BENCH_SHOTS"]
        for k in 0..<fastSeq.count {
            t += fastStep
            at(t) { navigated(); forward() }
            if let shots, k == 19 || k == 29 {
                at(t + fastStep * 0.8) {
                    print("BENCH shot mid-burst-\(k + 1) shown=\(shownLevel()) " + state())
                    capture(shots + "/mid-burst-\(k + 1).png")
                }
            }
        }
        if let shots {
            at(t + 1.0) {
                print("BENCH shot settled shown=\(shownLevel()) " + state())
                capture(shots + "/settled.png")
            }
        }
        t += 2.0
        var fastMB = 0.0
        at(t) { fastMB = footprintMB() }
        // 正常浏览 20 次（800ms 一张）
        at(t) { phase = "slow" }
        for _ in slowSeq {
            t += 0.8
            at(t) { navigated(); forward() }
        }
        t += 1.5
        var slowMB = 0.0
        at(t) { slowMB = footprintMB() }
        // BENCH_REVERSE=1：按快翻间隔连续前进 10 次后立即后退 5 次，单独统计。
        let reverse = env["BENCH_REVERSE"] == "1"
        if reverse {
            for _ in leadSeq {
                t += fastStep
                at(t) { phase = "lead"; navigated(); forward() }
            }
            for _ in reverseSeq {
                t += fastStep
                at(t) { phase = "reverse"; navigated(); backward() }
            }
            t += 2.0
        }
        at(t) {
            navAt = nil
            sharpPending = false
            phase = "zoom"
            zoomActual()
        }
        // 放大到 1:1 后翻到下一张：应回到适应窗口并居中
        var navState = ""
        t += 2.0
        at(t) { print("BENCH zoomed: " + state()); phase = "navFromZoom"; forward() }
        t += 1.0
        at(t) { navState = state(); print("BENCH afterNav: " + navState) }
        t += 1.0
        at(t) {
            sampler.invalidate()
            pressureTimer?.invalidate()
            let zoomMB = footprintMB()
            let slow = slowSeq.compactMap { firstPixel[$0] }
            let fast = fastSeq.compactMap { firstPixel[$0] }
            let line = String(format: "BENCH open=%.0fMB afterFast=%.0fMB afterSlow=%.0fMB afterZoom1:1=%.0fMB peak=%.0fMB | slowNav %@ | fastNav shown=%d/40 | firstOpen=%.0fms | mainMaxStall=%.0fms | cpu=%.1fs | zoomedBackingWidth=%d",
                              openMB, fastMB, slowMB, zoomMB, peak, stats(slow),
                              fast.count, firstPixel[openSeq] ?? -1, maxGap, cpuSeconds() - cpu0, fullWidth)
            print(line)
            let line2 = "BENCH fastFirstPixel " + stats(fast) + " skipped=\(fastSeq.count - fast.count)"
                + String(format: " | fastSharpAfterLastKey=%.0fms", sharpAt[fastSeq.upperBound] ?? -1)
                + " | fastSharpSteps=\(fastSeq.filter { sharpAt[$0] != nil }.count)/40"
                + " | slowFirstPixel " + stats(slow) + " skipped=\(slowSeq.count - slow.count)"
                + " | slowSharp " + stats(slowSeq.compactMap { sharpAt[$0] })
                + " | blankSamples=\(blankSamples)"
                + (pressureTimer != nil ? " | pressure=\(env["BENCH_PRESSURE"] ?? "warning")@\(env["BENCH_PRESSURE_MS"]!)ms" : "")
            print(line2)
            if reverse {
                let lead = leadSeq.compactMap { firstPixel[$0] }
                let back = reverseSeq.compactMap { firstPixel[$0] }
                print("BENCH leadFirstPixel \(stats(lead)) skipped=\(leadSeq.count - lead.count)"
                      + " | reverseFirstPixel \(stats(back)) skipped=\(reverseSeq.count - back.count)"
                      + String(format: " | reverseSharpAfterLastKey=%.0fms", sharpAt[reverseSeq.upperBound] ?? -1))
            }
            print("BENCH stallByPhase " + phaseGap.sorted { $0.key < $1.key }.map { "\($0.key)=\(Int($0.value))ms" }.joined(separator: " "))
            fflush(stdout)
            NSApp.terminate(nil)
        }
    }
}
#else
// Keep hot-path probes inert without evaluating log messages or tracking images.
enum BenchProbe {
    static let traceNav = false
    static var fullWidth: Int { get { 0 } set {} }
    static func log(_ what: @autoclosure () -> String) {}
    static func adopted() {}
    static func sharpShown() {}
}
#endif
