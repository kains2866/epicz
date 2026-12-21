#if DEBUG
import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VisionKit

enum EpiczPhotoSearchSelfTest {
    @MainActor
    static func run(
        labelsURL: URL? = Bundle.main.url(forResource: "ContentLabels", withExtension: "json"),
        includeVision: Bool = false
    ) async -> Int32 {
        var checks = 0
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1 }
            print("PHOTOSEARCH \(condition ? "ok" : "FAIL") \(message)")
        }

        if ProcessInfo.processInfo.environment["EPICZ_SEARCH_SCALE"] == "1" {
            let model = FolderModel()
            let urls = (0..<50_000).map { URL(fileURLWithPath: "/synthetic/\($0).jpg", isDirectory: false) }
            model.seedSearchBenchmark(urls)
            let id = UUID()
            var hits = [URL](), times = [Double]()
            for batch in (0..<40).reversed() {
                let added = (0..<1000).map { urls[$0 * 50 + batch] }
                let prior = hits.count
                hits += added
                let start = ProcessInfo.processInfo.systemUptime
                model.applySearchPublication(hits, delta: (id, prior, added), keeping: urls[39])
                times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                check(model.current?.url == urls[39] && model.count == hits.count, "ordered search batch \(batch)")
            }
            let expected = urls.enumerated().filter { $0.offset % 50 < 40 }.map(\.element)
            check(model.items.map(\.url) == expected, "50k out-of-order projection")
            print("S3 model batches=40 firstMS=\(times[0]) p95MS=\(times.sorted()[37])")
        }
        let supportedLanguages = ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "fr-FR"]
        let chinesePreferences = [
            ("zh-Hant-TW", "zh-Hant"), ("zh-Hant-HK", "zh-Hant"), ("zh-TW", "zh-Hant"),
            ("zh-HK", "zh-Hant"), ("zh-MO", "zh-Hant"), ("zh-Hans-CN", "zh-Hans"),
            ("zh-CN", "zh-Hans"), ("zh-SG", "zh-Hans"), ("zh-Hans-HK", "zh-Hans"),
            ("zh-Hant-CN", "zh-Hant")
        ]
        for (preferred, expected) in chinesePreferences {
            let languages = PhotoSearchOCRLanguages.resolve(preferred: [preferred], supported: supportedLanguages)
            check(languages.first == expected, "OCR preference \(preferred) prioritizes \(expected)")
        }
        let orderedLanguages = PhotoSearchOCRLanguages.resolve(
            preferred: ["fr-CA", "zh-TW", "ja", "zh-Hant-HK", "zz-ZZ"], supported: supportedLanguages
        )
        check(orderedLanguages == ["fr-FR", "zh-Hant", "ja-JP", "en-US", "zh-Hans"],
              "OCR preserves preferred order and appends each supported fallback once")
        let limitedLanguages = PhotoSearchOCRLanguages.resolve(
            preferred: ["zh-Hant-TW", "ja-JP"], supported: ["en-US", "ja-JP"]
        )
        check(limitedLanguages == ["ja-JP", "en-US"], "OCR excludes languages unsupported by Vision")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            try await PhotoSearchIndexIntegrationSelfTest.run(in: folder, check: check)
            try await exerciseStoppedSearch(in: folder, check: check)
            let photo = folder.appendingPathComponent("photo.jpg")
            try Data([1]).write(to: photo)

            let analyzer = AnalyzerProbe()
            let engine = EpiczPhotoSearch(labelsURL: labelsURL, maxConcurrentImages: 2) { _, mode in
                await analyzer.record(mode)
                if mode == .content { return .init(categories: ["airplane", "adult_cat", "cattle"]) }
                if mode == .text { return .init(text: "圖書館會員卡\nBOARDING Pass") }
                return .init(categories: ["airplane", "adult_cat", "cattle"], text: "圖書館會員卡\nBOARDING Pass")
            }

            let labelsFound = labelsURL.map { FileManager.default.isReadableFile(atPath: $0.path) } ?? false
            check(labelsFound, "production alias file is readable")
            for query in ["JET", "客机", "班機", "Airplane", " adult cat ", "客 機", "班机", "成 年 猫", "ＡＩＲＬＩＮＥＲ"] {
                let results = await collect(engine, query: query, mode: .content, urls: [photo])
                check(results == [photo], "content matches \(query)")
            }
            let unrelated = await collect(engine, query: "att", mode: .content, urls: [photo])
            check(unrelated.isEmpty, "content matches whole English words")
            let aliasCalls = await analyzer.calls
            check(aliasCalls == [.content], "later content searches reuse recognition")

            for query in ["图书馆会员卡", "圖書館會員卡", "boarding PASS", "会员卡 boarding"] {
                let results = await collect(engine, query: query, mode: .text, urls: [photo])
                check(results == [photo], "text matches \(query)")
            }
            let allByContent = await collect(engine, query: "班機", mode: .all, urls: [photo])
            let allByText = await collect(engine, query: "图书馆", mode: .all, urls: [photo])
            let textOnly = await collect(engine, query: "airplane", mode: .text, urls: [photo])
            let contentOnly = await collect(engine, query: "boarding", mode: .content, urls: [photo])
            let mixedCalls = await analyzer.calls
            check(allByContent == [photo] && allByText == [photo], "all matches either recognition result")
            check(textOnly.isEmpty && contentOnly.isEmpty, "specific modes isolate matching")
            check(mixedCalls == [.content, .text], "all uses both cached recognition results")

            try Data([1, 2]).write(to: photo)
            _ = await collect(engine, query: "jet", mode: .all, urls: [photo])
            let refreshedCalls = await analyzer.calls
            check(refreshedCalls == [.content, .text, .all], "changes to a file refresh both recognition results")

            let simplifiedEngine = EpiczPhotoSearch(labelsURL: nil) { _, _ in
                .init(text: "图书馆")
            }
            let traditionalQuery = await collect(simplifiedEngine, query: "圖書館", mode: .text, urls: [photo])
            check(traditionalQuery == [photo], "traditional query matches simplified OCR")

            let splitEngine = EpiczPhotoSearch(labelsURL: nil) { _, _ in
                .init(text: "圖 書\n館會員 卡\nBOARDING PASS")
            }
            let joinedHan = await collect(splitEngine, query: "图书馆会员卡", mode: .text, urls: [photo])
            let splitHan = await collect(splitEngine, query: "圖書\n館 會員卡", mode: .text, urls: [photo])
            let latinSpaces = await collect(splitEngine, query: "BOARDINGPASS", mode: .text, urls: [photo])
            check(joinedHan == [photo] && splitHan == [photo], "OCR joins whitespace only between adjacent Han characters")
            check(latinSpaces.isEmpty, "OCR preserves spaces between Latin words")

            let emptyQuery = await collect(engine, query: " \n ", mode: .all, urls: [photo])
            let emptyFolder = await collect(engine, query: "jet", mode: .all, urls: [])
            check(emptyQuery.isEmpty && emptyFolder.isEmpty, "empty searches finish without matches")

            let cancellation = await exerciseCancellation(in: folder)
            check(cancellation.oldEvents == 0, "cancelled request suppresses late progress and completion")
            check(cancellation.oldStarts == 2, "cancellation stops scheduling the old request")
            check(cancellation.peak == 2, "concurrency stays bounded across request replacement")
            check(cancellation.newEvents == 3 && cancellation.identitiesMatch, "replacement emits tagged incremental progress and completion")

            let responsiveness = await exerciseReplacement(in: folder)
            check(responsiveness.emptyImmediate, "empty replacement completes while old analyzers remain blocked")
            check(responsiveness.replacementStarted, "replacement uses the first freed slot before all old work finishes")
            check(responsiveness.peak <= 2 && responsiveness.oldEvents == 0, "overlapping requests respect global bound without stale events")

            let cache = try await exerciseCache(in: folder)
            check(cache.secondPass >= 952 && cache.secondPass <= 1100, "large folder retains entries (second-pass analyses=\(cache.secondPass))")
            check(cache.largeSecondPass >= 40 && cache.largeSecondPass < 200, "large entries respect byte budget (second-pass analyses=\(cache.largeSecondPass))")
            check(cache.revisitedFolderCalls == 1, "folder switch drops previous folder entries")

            if includeVision {
                check(!ImageAnalyzer.isSupported || !PhotoSearchVision.usesLimitedOCR,
                      "search retains multilingual OCR when the system Image Analyzer is available")
                let sign = folder.appendingPathComponent("sign.png")
                if makeOCRFixture(at: sign) {
                    let vision = EpiczPhotoSearch(labelsURL: labelsURL)
                    let english = await collect(vision, query: "boarding pass 7319", mode: .all, urls: [photo, sign])
                    check(english == [sign], "Vision searches a generated raster and skips a corrupt image")
                    if let input = FileImageSource(sign) {
                        let result = try await PhotoSearchVision.analyze(input, mode: .text)
                        check(result.text?.contains("BOARDING PASS 7319") == true
                              && result.isTextLimited == PhotoSearchVision.usesLimitedOCR,
                              "Vision returns English text and identifies limited OCR for the index")
                    } else { check(false, "could not open OCR fixture") }
                    if !PhotoSearchVision.usesLimitedOCR {
                        let chinese = await collect(vision, query: "请出示图书馆会员卡", mode: .text, urls: [sign])
                        check(chinese == [sign], "Vision reads traditional Chinese and matches a simplified query")
                    }
                } else {
                    check(false, "could not create OCR fixture")
                }

                let automaticLanguageFixtures = [
                    ("traditional", "歡迎使用圖書館會員卡", "zh-Hant"),
                    ("japanese", "しろいねこがいます", "ja")
                ]
                let vision = EpiczPhotoSearch(labelsURL: labelsURL)
                for (name, text, language) in automaticLanguageFixtures where !PhotoSearchVision.usesLimitedOCR {
                    let fixture = folder.appendingPathComponent("\(name).png")
                    guard makeOCRFixture(at: fixture, lines: [(text, language, 550)]) else {
                        check(false, "could not create \(name) OCR fixture")
                        continue
                    }
                    let matches = await collect(vision, query: text, mode: .text, urls: [fixture])
                    check(matches == [fixture], "Vision automatically recognizes \(name) text")
                }
            }
        } catch {
            check(false, "fixtures failed: \(error)")
        }

        print("PHOTOSEARCH summary checks=\(checks) failures=\(failures)")
        return failures == 0 ? 0 : 1
    }

    @MainActor
    private static func exerciseCache(in folder: URL) async throws -> (
        secondPass: Int, largeSecondPass: Int, revisitedFolderCalls: Int
    ) {
        let smallFolder = folder.appendingPathComponent("small", isDirectory: true)
        let largeFolder = folder.appendingPathComponent("large", isDirectory: true)
        try FileManager.default.createDirectory(at: smallFolder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: largeFolder, withIntermediateDirectories: false)
        let source = folder.appendingPathComponent("photo.jpg")
        let smallURLs = (0..<3000).map { smallFolder.appendingPathComponent("\($0).jpg") }
        let largeURLs = (0..<200).map { largeFolder.appendingPathComponent("\($0).jpg") }
        for url in smallURLs + largeURLs {
            try FileManager.default.linkItem(at: source, to: url)
        }
        let counter = CountProbe()
        let longLabel = String(repeating: "z", count: 128 * 1024)
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 4) { url, _ in
            await counter.record()
            return .init(categories: url.deletingLastPathComponent() == largeFolder ? ["dog", longLabel] : ["dog"])
        }
        _ = await collect(engine, query: "dog", mode: .content, urls: smallURLs)
        let afterFirst = await counter.count
        _ = await collect(engine, query: "dog", mode: .content, urls: smallURLs)
        let afterSecond = await counter.count
        _ = await collect(engine, query: "dog", mode: .content, urls: largeURLs)
        let afterLargeFirst = await counter.count
        _ = await collect(engine, query: "dog", mode: .content, urls: largeURLs)
        let afterLargeSecond = await counter.count
        _ = await collect(engine, query: "dog", mode: .content, urls: [smallURLs[0]])
        let afterReturn = await counter.count
        return (afterSecond - afterFirst, afterLargeSecond - afterLargeFirst, afterReturn - afterLargeSecond)
    }

    @MainActor
    private static func exerciseReplacement(in folder: URL) async -> (
        emptyImmediate: Bool, replacementStarted: Bool, peak: Int, oldEvents: Int
    ) {
        let gate = ReplacementProbe()
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
            await gate.analyze(url)
        }
        let old = (0..<2).map { folder.appendingPathComponent("held-\($0).jpg") }
        let replacement = folder.appendingPathComponent("replacement.jpg")
        var oldEvents = 0
        var emptyFinished = false
        var replacementFinished = false
        engine.search(query: "dog", mode: .content, urls: old) { _, _ in oldEvents += 1 }
        await gate.waitForOldWorkers()
        engine.search(query: "", mode: .all, urls: []) { _, event in
            if case .finished = event { emptyFinished = true }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let emptyImmediate = emptyFinished
        engine.search(query: "dog", mode: .content, urls: [replacement]) { _, event in
            if case .finished = event { replacementFinished = true }
        }
        await gate.releaseOne()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let replacementStarted = replacementFinished
        await gate.releaseAll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        return await (emptyImmediate, replacementStarted, gate.peak, oldEvents)
    }

    private static func makeOCRFixture(
        at url: URL, lines: [(text: String, language: String, baseline: Double)] = [
            ("BOARDING PASS 7319", "en", 720),
            ("請出示圖書館會員卡", "zh-Hant", 450)
        ]
    ) -> Bool {
        let width = 2400
        let height = 1200
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        for (text, language, baseline) in lines {
            guard let font = CTFontCreateUIFontForLanguage(.system, 128, language as CFString) else { return false }
            let attributed = NSAttributedString(
                string: text,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: 280, y: baseline)
            CTLineDraw(line, context)
        }

        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    @MainActor
    private static func exerciseStoppedSearch(in folder: URL, check: (Bool, String) -> Void) async throws {
        let urls = (1...4).map { folder.appendingPathComponent("stop-\($0).jpg") }
        for url in urls { try Data([1]).write(to: url) }
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 1) { url, _ in
            if url.lastPathComponent == "stop-4.jpg" { try await Task.sleep(for: .seconds(2)) }
            return .init(text: "boarding")
        }
        var published: [[URL]] = []
        var clears = 0
        let controller = EpiczPhotoSearchController(engine: engine, onResults: { published.append($0) },
                                                   onClear: { clears += 1 }, onNoResults: {}, onError: { _ in })
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        controller.mount(focus: false) { host.addSubview($0) }
        controller.setCandidates(urls, folderID: folder, generation: 1)
        let bar = controller.bar
        bar.restoreQuery("boarding", mode: .text)
        controller.submit(query: "boarding", mode: .text)
        controller.cancel()
        check(controller.status == .cancelled && published.isEmpty, "stopping before publication leaves the folder intact")
        func descendants(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + descendants($0) } }
        if let control = descendants(bar).compactMap({ $0 as? NSSegmentedControl }).first {
            for status in [EpiczPhotoSearchBar.Status.cancelled, .stopped(matches: 3), .failed()] {
                bar.updateStatus(status)
                control.selectedSegment = (control.selectedSegment + 1) % 3
                control.sendAction(control.action, to: control.target)
                check(controller.status == status, "mode changes do not restart \(status)")
            }
        } else { check(false, "search mode control available") }
        bar.restoreQuery("boarding", mode: .text)
        controller.submit(query: "boarding", mode: .text)
        for _ in 0..<150 where published.last?.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
        controller.cancel()
        try await Task.sleep(for: .milliseconds(50))
        check(controller.status == .stopped(matches: 3) && published.last == Array(urls.prefix(3)),
              "stopping keeps exactly the published folder projection")
        let stoppedClears = clears, stoppedResults = published
        controller.setCandidates(urls, folderID: folder, generation: 2, preservingQuery: true)
        check(controller.status == .stopped(matches: 3), "a directory refresh does not restart a stopped search")
        let repaired = Array(urls.prefix(3)) + [folder.appendingPathComponent("repaired.jpg")]
        controller.setCandidates(repaired, folderID: folder, generation: 3, preservingQuery: true)
        try await Task.sleep(for: .milliseconds(50))
        check(controller.status == .stopped(matches: 3) && clears == stoppedClears && published == stoppedResults,
              "reconciling repaired URLs preserves the stopped projection without clearing or republishing it")
        _ = bar.fitLibraryToolbar(width: 360, floating: true, matchCapacity: 4)
        let before = clears
        if let button = descendants(bar).compactMap({ $0 as? NSButton }).first(where: { $0.identifier?.rawValue == "photoSearch.clear" }) {
            check(!button.isHidden && button.accessibilityLabel()?.isEmpty == false, "narrow toolbar exposes Clear")
            button.performClick(nil)
        }
        check(clears == before + 1 && controller.status == .idle, "Clear restores the entry selection once")
        controller.setCandidates([urls[0]], folderID: folder, generation: 4)
        controller.submit(query: "absent", mode: .text)
        for _ in 0..<100 where controller.status != .finished(matches: 0) { try await Task.sleep(for: .milliseconds(10)) }
        controller.cancel()
        check(controller.status == .finished(matches: 0) && published.last == [], "completed empty results remain distinct")
        controller.close()
    }

    @MainActor
    static func collect(
        _ engine: EpiczPhotoSearch, query: String, mode: EpiczPhotoSearch.Mode, urls: [URL],
        indexSource: PhotoSearchIndex.OpenSource? = nil
    ) async -> Set<URL> {
        await withCheckedContinuation { continuation in
            var matches: Set<URL> = []
            engine.search(query: query, mode: mode, urls: urls, indexSource: indexSource) { _, event in
                switch event {
                case let .progress(url, isMatch, _, _):
                    if isMatch { matches.insert(url) }
                case .finished:
                    continuation.resume(returning: matches)
                }
            }
        }
    }

    @MainActor
    private static func exerciseCancellation(in folder: URL) async -> (
        oldEvents: Int, oldStarts: Int, peak: Int, newEvents: Int, identitiesMatch: Bool
    ) {
        let gate = CancellationProbe()
        let engine = EpiczPhotoSearch(labelsURL: nil, maxConcurrentImages: 2) { url, _ in
            await gate.analyze(url)
        }
        let oldURLs = (1...8).map { folder.appendingPathComponent("old-\($0).jpg") }
        let newURLs = (1...2).map { folder.appendingPathComponent("new-\($0).jpg") }
        var oldEvents = 0
        engine.search(query: "dog", mode: .content, urls: oldURLs) { _, _ in oldEvents += 1 }
        await gate.waitForOldWorkers()
        engine.cancel()

        let newID = UUID()
        var newEvents = 0
        var identitiesMatch = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engine.search(query: "dog", mode: .content, urls: newURLs, requestID: newID) { id, event in
                newEvents += 1
                identitiesMatch = identitiesMatch && id == newID
                switch event {
                case let .progress(url, isMatch, processed, total):
                    identitiesMatch = identitiesMatch && newURLs.contains(url) && isMatch
                        && processed == newEvents && total == newURLs.count
                case .finished:
                    continuation.resume()
                }
            }
            Task { await gate.releaseOldWorkers() }
        }
        return await (oldEvents, gate.oldStarts, gate.peak, newEvents, identitiesMatch)
    }

    private actor AnalyzerProbe {
        private(set) var calls: [EpiczPhotoSearch.Mode] = []

        func record(_ mode: EpiczPhotoSearch.Mode) {
            calls.append(mode)
        }
    }

    private actor CountProbe {
        private(set) var count = 0
        func record() { count += 1 }
    }

    private actor ReplacementProbe {
        private(set) var peak = 0
        private var active = 0
        private var oldWorkers: [CheckedContinuation<Void, Never>] = []
        private var startWaiter: CheckedContinuation<Void, Never>?

        func analyze(_ url: URL) async -> EpiczPhotoSearch.Analysis {
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            if url.lastPathComponent.hasPrefix("held-") {
                await withCheckedContinuation { continuation in
                    oldWorkers.append(continuation)
                    if oldWorkers.count == 2 { startWaiter?.resume() }
                }
            }
            return .init(categories: ["dog"])
        }

        func waitForOldWorkers() async {
            if oldWorkers.count == 2 { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func releaseOne() {
            if !oldWorkers.isEmpty { oldWorkers.removeFirst().resume() }
        }

        func releaseAll() {
            for worker in oldWorkers { worker.resume() }
            oldWorkers.removeAll()
        }
    }

    private actor CancellationProbe {
        private(set) var oldStarts = 0
        private(set) var peak = 0
        private var active = 0
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var oldWorkers: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func analyze(_ url: URL) async -> EpiczPhotoSearch.Analysis {
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }

            if url.lastPathComponent.hasPrefix("old-") {
                oldStarts += 1
                if oldStarts == 2 { startWaiter?.resume() }
                if !released {
                    await withCheckedContinuation { oldWorkers.append($0) }
                }
            }
            return .init(categories: ["dog"])
        }

        func waitForOldWorkers() async {
            if oldStarts >= 2 { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func releaseOldWorkers() {
            released = true
            for worker in oldWorkers { worker.resume() }
            oldWorkers.removeAll()
        }
    }
}
#endif
