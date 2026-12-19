#if DEBUG
import AppKit

/// --crashreporttest 的后半段：走和正式启动同一段代码（CrashReporter.launchCheck）。
/// 平时用假的发送器；环境变量 CRASHTEST_SEND=1 时真的往线上发一条假报告，看服务器认不认
/// --crashprompttest <输出文件夹>：用假报告弹出询问窗口，截一张图后自动关掉（只给人看样子，不发送）
enum CrashPromptShot {
    static func run(outDir: String) {
        let T = CrashReportSelfTest.self
        let root = T.makeDir(URL(fileURLWithPath: outDir).appendingPathComponent("prompt-fixture"))
        let bid = "com.example.flipic.promptshot"
        T.write(T.makeIPS(bundleID: bid), as: T.nameFor(Date().addingTimeInterval(-60)), in: root)
        let c = CrashReporter.Context(reportsDir: root, store: MemoryCrashStore(), now: Date(), bundleID: bid, home: T.fakeHome)
        guard let p = CrashReporter.findPending(c) else { print("PROMPTSHOT FAIL no fixture"); exit(1) }
        NSApp.activate(ignoringOtherApps: true)
        weak var viewer: AnyObject?
        weak var limiter: AnyObject?
        var previews = 0
        var valid = true
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let inspect = Timer(timeInterval: 0.25, repeats: true) { timer in
            autoreleasepool {
                guard let window = NSApp.modalWindow, let content = window.contentView else { return }
                if let sheet = window.attachedSheet, let detail = sheet.contentView {
                    let text = descendants(detail).compactMap { $0 as? NSTextView }.first?.string
                    valid = valid && text == p.condensed.text && text?.contains(T.fakeHome) == false
                    guard let close = descendants(detail).compactMap({ $0 as? NSButton }).first, close.target != nil else { return }
                    close.performClick(nil)
                    previews += 1
                    if previews == 2 { timer.invalidate() }
                } else if let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == L10n.t("crash.view", "查看报告内容…") }) {
                    viewer = button.target
                    limiter = descendants(content).compactMap { $0 as? NSTextField }.first { $0.isEditable }?.delegate
                    valid = valid && viewer != nil && limiter != nil
                    if viewer != nil { button.performClick(nil) }
                }
            }
        }
        RunLoop.main.add(inspect, forMode: .modalPanel)
        let timer = Timer(timeInterval: 2.5, repeats: false) { _ in
            if let w = NSApp.modalWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.className.contains("Alert") }),
               let img = CGWindowListCreateImage(.null, [.optionIncludingWindow], CGWindowID(w.windowNumber), [.bestResolution, .boundsIgnoreFraming]),
               let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outDir + "/crash-prompt.png") as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
                print("PROMPTSHOT ok")
            } else {
                print("PROMPTSHOT FAIL no alert window")
            }
            NSApp.abortModal()
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        let answer = autoreleasepool { CrashPrompt.ask(p) }
        inspect.invalidate()
        let passed = valid && previews == 2 && !answer.send && viewer == nil && limiter == nil
        print("PROMPTSHOT \(passed ? "ok" : "FAIL") previews=\(previews) released=\(viewer == nil && limiter == nil) send=\(answer.send)")
        fflush(stdout)
        exit(passed ? 0 : 1)
    }
}

enum CrashReportLaunchTest {
    static func run(root: URL) {
        let T = CrashReportSelfTest.self
        let bid = "com.example.flipic.launchtest"
        let now = Date()
        func fixture(_ name: String) -> CrashReporter.Context {
            let dir = T.makeDir(root.appendingPathComponent(name))
            T.write(T.makeIPS(bundleID: bid), as: T.nameFor(now.addingTimeInterval(-120)), in: dir)
            return CrashReporter.Context(reportsDir: dir, store: MemoryCrashStore(), now: now, bundleID: bid, home: T.fakeHome)
        }
        let yes: (CrashReporter.Pending) -> CrashReporter.Answer = { _ in .init(send: true, note: "联调测试，请忽略", dontAskAgain: false) }

        let configured = [CrashReporter.urlEnvKey: "http://127.0.0.1:9/crash"]
        var captured: URLRequest?
        let c1 = fixture("launch-fake")
        let p1 = CrashReporter.launchCheck(env: configured, args: ["Flipic"], context: c1, ask: yes, sender: { req, done in captured = req; done(true) })
        T.check(p1 != nil && captured?.url?.absoluteString == configured[CrashReporter.urlEnvKey] && captured?.httpMethod == "POST"
                && captured?.value(forHTTPHeaderField: "Content-Type") == "application/json" && (captured?.httpBody?.count ?? 0) > 100,
                "launch path: finds the report and builds a POST to the configured endpoint")
        T.check(CrashReporter.findPending(c1) == nil, "launch path: report marked handled, no second prompt")
        var asked = false
        let c2 = fixture("launch-quiet")
        let quiet = configured.merging(["FLIPIC_QUIET_TEST": "1"]) { _, newest in newest }
        let p2 = CrashReporter.launchCheck(env: quiet, args: ["Flipic"], context: c2, ask: { _ in asked = true; return .init(send: false, note: "", dontAskAgain: false) }, sender: { _, done in done(false) })
        T.check(p2 == nil && !asked, "launch path: nothing happens under FLIPIC_QUIET_TEST")
        let skipped = CrashReporter.launchCheck(env: [:], args: ["Flipic"], context: fixture("launch-unconfigured"),
                                                ask: { _ in asked = true; return .init(send: false, note: "", dontAskAgain: false) },
                                                sender: { _, done in done(false) })
        T.check(skipped == nil && !asked, "launch path: no prompt without a configured endpoint")
        let late = fixture("launch-cutoff")
        let future = T.nameFor(now.addingTimeInterval(10))
        T.write(T.makeIPS(bundleID: bid), as: future, in: late.reportsDir)
        T.check(CrashReporter.findPending(late)?.file.lastPathComponent != future, "discovery excludes reports created after launch")
        let delayed = fixture("launch-delayed")
        let start = Date()
        var completed = false, prompts = 0, offMain = false
        CrashReporter.discover(delayed, worker: { snapshot in
            offMain = !Thread.isMainThread
            Thread.sleep(forTimeInterval: 0.2)
            return CrashReporter.findPending(snapshot)
        }) { pending in
            if pending != nil { prompts += 1 }
            completed = true
        }
        let elapsed = Date().timeIntervalSince(start)
        delayed.store.set(false, forKey: delayed.enabledKey)
        let deadline = Date().addingTimeInterval(3)
        while !completed && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        T.check(offMain && elapsed < 0.18 && completed && prompts == 0, "background discovery returns in \(elapsed)s, offMain=\(offMain), completed=\(completed), prompts=\(prompts)")
        T.check(CrashReporter.Context.live.bundleID == Bundle.main.bundleIdentifier, "launch context uses the app identity without reading diagnostics")

        // 二、真的发一次
        let env = ProcessInfo.processInfo.environment
        guard env["CRASHTEST_SEND"] == "1", CrashReporter.endpoint(env: env) != nil else { return }
        var result: Bool?
        CrashReporter.launchCheck(env: env, args: ["Flipic"], context: fixture("launch-live"), ask: yes, sender: CrashReporter.liveSender) { result = $0 }
        let until = Date().addingTimeInterval(25)
        while result == nil && Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
        T.check(result == true, "launch path: live send accepted by the server")
    }
}
#endif
