import Darwin
import Foundation
import ImageIO
import Vision
import VisionKit

@MainActor
public final class EpiczPhotoSearch {
    public enum Mode: Equatable, Sendable {
        case all, content, text

        var includesContent: Bool { self != .text }
        var includesText: Bool { self != .content }
    }

    public struct Analysis: Sendable {
        public let categories: [String]?
        public let text: String?
        let isTextLimited: Bool

        public init(categories: [String]? = nil, text: String? = nil) {
            self.init(categories: categories, text: text, isTextLimited: false)
        }

        init(categories: [String]?, text: String?, isTextLimited: Bool) {
            self.categories = categories
            self.text = text
            self.isTextLimited = isTextLimited
        }
    }

    public enum Event: Sendable {
        case progress(url: URL, isMatch: Bool, processed: Int, total: Int)
        case finished
    }

    public typealias Analyzer = @Sendable (URL, Mode) async throws -> Analysis
    public typealias Update = @MainActor (UUID, Event) -> Void

    private let cache: PhotoSearchCache
    private let analyzer: Analyzer?
    private let workerCount: Int
    private let permits: PhotoSearchPermits
    private var active: Task<Void, Never>?

    public init(
        labelsURL: URL? = Bundle.main.url(forResource: "ContentLabels", withExtension: "json"),
        maxConcurrentImages: Int = 2,
        analyzer: Analyzer? = nil
    ) {
        cache = PhotoSearchCache(labelsURL: labelsURL)
        workerCount = max(1, maxConcurrentImages)
        permits = PhotoSearchPermits(limit: max(1, maxConcurrentImages))
        self.analyzer = analyzer
    }

    deinit { active?.cancel() }

    @discardableResult
    public func search(
        query: String, mode: Mode, urls: [URL], requestID: UUID = UUID(), onUpdate: @escaping Update
    ) -> UUID {
        search(query: query, mode: mode, urls: urls, indexSource: nil, requestID: requestID, onUpdate: onUpdate)
    }

    @discardableResult
    func search(
        query: String, mode: Mode, urls: [URL], indexSource: PhotoSearchIndex.OpenSource?,
        requestID: UUID = UUID(), onUpdate: @escaping Update
    ) -> UUID {
        active?.cancel()
        let scan = indexSource?.beginScan()
        let indexFolder = indexSource?.source
        active = Task(priority: .utility) { [cache, analyzer, workerCount, permits] in
            guard !Task.isCancelled else { return }

            let query = await PhotoSearchQuery(raw: query, mode: mode, cache: cache)
            guard !Task.isCancelled else { return }
            if !query.isEmpty {
                let scope = Set(urls.filter(\.isFileURL).map { $0.deletingLastPathComponent().standardizedFileURL })
                await cache.prepare(scope: scope)
                guard !Task.isCancelled else { return }
                let indexedScan: PhotoSearchIndex.Scan?
                if let scan, scope.count == 1, let folder = scope.first,
                   PhotoSearchIndex.Source.folder(folder) == indexFolder {
                    indexedScan = await scan.prepared()
                } else {
                    indexedScan = nil
                }
                await withTaskGroup(of: PhotoSearchMatch?.self) { group in
                    func submit(_ url: URL) {
                        _ = group.addTaskUnlessCancelled {
                            await PhotoSearchWorker.match(
                                url, query: query, scope: scope, cache: cache, index: indexedScan,
                                permits: permits, analyzer: analyzer
                            )
                        }
                    }

                    for url in urls.prefix(workerCount) { submit(url) }
                    var remaining = urls.dropFirst(workerCount).makeIterator()
                    var processed = 0
                    while let result = await group.next() {
                        guard !Task.isCancelled else { break }
                        if let result {
                            processed += 1
                            onUpdate(requestID, .progress(
                                url: result.url, isMatch: result.isMatch, processed: processed, total: urls.count
                            ))
                        }
                        if let next = remaining.next() { submit(next) }
                    }
                }
            }

            if !Task.isCancelled { onUpdate(requestID, .finished) }
        }
        return requestID
    }

    public func cancel() { active?.cancel() }
}

struct PhotoSearchAliases: Decodable, Sendable {
    let en: [String]?
    let hans: [String]?
    let hant: [String]?
}

enum PhotoSearchLabels {
    static func load(_ url: URL?) -> [String: PhotoSearchAliases] {
        guard let url, url.isFileURL, let data = try? Data(contentsOf: url) else { return [:] }
        let decoded = try? JSONDecoder().decode(LabelsFile.self, from: data)
        // Normalize each traditional alias once, rather than transforming every recognized category per photo.
        return decoded?.labels.mapValues { aliases in
            PhotoSearchAliases(en: aliases.en, hans: aliases.hans, hant: aliases.hant?.map(PhotoSearchQuery.normalizedText))
        } ?? [:]
    }

    private struct LabelsFile: Decodable { let labels: [String: PhotoSearchAliases] }
}

struct PhotoSearchQuery: Sendable {
    let mode: EpiczPhotoSearch.Mode
    let isEmpty: Bool
    private let contentQuery: String
    private let textQuery: String
    private let hasHanCharacters: Bool
    private let labels: [String: PhotoSearchAliases]

    fileprivate init(raw: String, mode: EpiczPhotoSearch.Mode, cache: PhotoSearchCache) async {
        self.init(raw: raw, mode: mode, labels: await cache.labels())
    }

    init(raw: String, mode: EpiczPhotoSearch.Mode, labels: [String: PhotoSearchAliases]) {
        self.mode = mode
        isEmpty = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let normalized = Self.normalizedText(raw)
        contentQuery = mode.includesContent ? Self.contentTerm(normalized) : ""
        textQuery = mode.includesText ? normalized : ""
        hasHanCharacters = contentQuery.unicodeScalars.contains { $0.properties.isIdeographic }
        self.labels = labels
    }

    func matches(_ analysis: EpiczPhotoSearch.Analysis) -> Bool {
        if !contentQuery.isEmpty, analysis.categories?.contains(where: matchesCategory) == true { return true }
        return !textQuery.isEmpty && analysis.text?.contains(textQuery) == true
    }

    private func matchesCategory(_ identifier: String) -> Bool {
        let aliases = labels[identifier]
        let terms = [identifier] + (aliases?.en ?? []) + (aliases?.hans ?? []) + (aliases?.hant ?? [])
        return terms.contains { term in
            let normalized = Self.contentTerm(term)
            if hasHanCharacters { return normalized.contains(contentQuery) }
            return " \(normalized) ".contains(" \(contentQuery) ")
        }
    }

    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let toSimplified = StringTransform("Traditional-Simplified")

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive], locale: locale)
    }

    static func contentTerm(_ value: String) -> String {
        fold(value).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func normalizedText(_ value: String) -> String {
        let simplified = value.applyingTransform(toSimplified, reverse: false) ?? value
        let parts = fold(simplified).split(whereSeparator: \.isWhitespace)
        return parts.reduce(into: "") { result, part in
            if let last = result.unicodeScalars.last, let first = part.unicodeScalars.first,
               !(last.properties.isIdeographic && first.properties.isIdeographic) {
                result.append(" ")
            }
            result.append(contentsOf: part)
        }
    }
}

actor PhotoSearchPermits {
    private let limit: Int
    private var active = 0
    private var waiters: [(UUID, CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            if active < limit {
                active += 1
                return true
            }
            return await withCheckedContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(returning: false)
    }

    func release() {
        if waiters.isEmpty {
            active -= 1
        } else {
            waiters.removeFirst().1.resume(returning: true)
        }
    }
}

private struct PhotoSearchFileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let birthSeconds: Int
    let birthNanoseconds: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }

    func indexVersion(for url: URL, folderDevice: dev_t?) -> String {
        // The source key normally identifies the volume. A symlink can point to another one.
        let volume: String
        if device == folderDevice {
            volume = ""
        } else {
            volume = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
                ?? String(device)
        }
        return "\(volume):\(inode):\(size):\(birthSeconds):\(birthNanoseconds):\(modifiedSeconds):\(modifiedNanoseconds):\(changedSeconds):\(changedNanoseconds)"
    }
}

private actor PhotoSearchCache {
    private struct Entry {
        let stamp: PhotoSearchFileStamp
        let analysis: EpiczPhotoSearch.Analysis
        let cost: Int
    }

    private let labelsURL: URL?
    private var loadedLabels: [String: PhotoSearchAliases]?
    private var scope: Set<URL> = []
    private var files: [URL: Entry] = [:]
    private var totalCost = 0
    private let countLimit = 2048
    private let costLimit = 16 * 1024 * 1024

    init(labelsURL: URL?) {
        self.labelsURL = labelsURL
    }

    func prepare(scope: Set<URL>) {
        guard self.scope != scope else { return }
        self.scope = scope
        files.removeAll()
        totalCost = 0
    }

    func labels() -> [String: PhotoSearchAliases] {
        if let loadedLabels { return loadedLabels }
        let labels = PhotoSearchLabels.load(labelsURL)
        loadedLabels = labels
        return labels
    }

    func analysis(for url: URL, stamp: PhotoSearchFileStamp, scope: Set<URL>) -> EpiczPhotoSearch.Analysis? {
        guard self.scope == scope, let entry = files[url] else { return nil }
        guard entry.stamp == stamp else {
            files.removeValue(forKey: url)
            totalCost -= entry.cost
            return nil
        }
        return entry.analysis
    }

    func remember(
        _ analysis: EpiczPhotoSearch.Analysis, for url: URL, stamp: PhotoSearchFileStamp, scope: Set<URL>
    ) {
        guard self.scope == scope else { return }
        let old = files[url]
        let categoryCost = analysis.categories?.reduce(0) { $0 + 2 * $1.utf8.count + 32 } ?? 0
        let cost = categoryCost + 2 * (analysis.text?.utf8.count ?? 0) + 2 * url.absoluteString.utf8.count + 256
        let previousCost = old?.cost ?? 0
        guard (old != nil || files.count < countLimit), cost <= costLimit - (totalCost - previousCost) else {
            return
        }
        files[url] = Entry(stamp: stamp, analysis: analysis, cost: cost)
        totalCost = totalCost - previousCost + cost
    }
}

private struct PhotoSearchMatch: Sendable {
    let url: URL
    let isMatch: Bool
}

private enum PhotoSearchWorker {
    static func match(
        _ url: URL, query: PhotoSearchQuery, scope: Set<URL>, cache: PhotoSearchCache,
        index: PhotoSearchIndex.Scan?, permits: PhotoSearchPermits, analyzer: EpiczPhotoSearch.Analyzer?
    ) async -> PhotoSearchMatch? {
        guard !Task.isCancelled else { return nil }
        guard url.isFileURL else { return PhotoSearchMatch(url: url, isMatch: false) }

        let input = FileImageSource(url)
        let stamp = input.map { PhotoSearchFileStamp($0.identity) }
        let version = index.flatMap { scan in stamp?.indexVersion(for: url, folderDevice: scan.folderDevice) }
        let asset = url.lastPathComponent
        var analysis = EpiczPhotoSearch.Analysis()
        if let stamp, let cached = await cache.analysis(for: url, stamp: stamp, scope: scope) { analysis = cached }
        var loadedIndex = false
        if (query.mode.includesContent && analysis.categories == nil) || (query.mode.includesText && analysis.text == nil),
           let index, let version, let stored = await index.analysis(asset: asset, version: version) {
            analysis = .init(categories: analysis.categories ?? stored.categories, text: analysis.text ?? stored.text)
            loadedIndex = true
        }
        guard !Task.isCancelled else { return nil }

        let needsContent = query.mode.includesContent && analysis.categories == nil
        let needsText = query.mode.includesText && analysis.text == nil
        var fresh: EpiczPhotoSearch.Analysis?
        if needsContent || needsText {
            let mode: EpiczPhotoSearch.Mode = needsContent && needsText ? .all : (needsContent ? .content : .text)
            guard await permits.acquire() else { return nil }
            let recognized: EpiczPhotoSearch.Analysis?
            if Task.isCancelled {
                recognized = nil
            } else if let analyzer {
                recognized = try? await analyzer(url, mode)
            } else if let input {
                recognized = try? await PhotoSearchVision.analyze(input, mode: mode)
            } else {
                recognized = nil
            }
            await permits.release()
            if let recognized {
                let result = EpiczPhotoSearch.Analysis(categories: recognized.categories,
                                                      text: recognized.text.map(PhotoSearchQuery.normalizedText),
                                                      isTextLimited: recognized.isTextLimited)
                fresh = result
                analysis = .init(categories: result.categories ?? analysis.categories, text: result.text ?? analysis.text)
            }
        }

        guard !Task.isCancelled else { return nil }
        if let input, let stamp {
            // Validate the pinned file's bytes and the current path before publishing a match.
            guard input.currentIdentity().map(PhotoSearchFileStamp.init) == stamp,
                  FileImageSource(url).map({ PhotoSearchFileStamp($0.identity) }) == stamp else {
                return PhotoSearchMatch(url: url, isMatch: false)
            }
            if loadedIndex || fresh?.categories != nil || fresh?.text != nil {
                await cache.remember(analysis, for: url, stamp: stamp, scope: scope)
            }
            if let index, let version, let fresh {
                await index.remember(.init(categories: fresh.categories, text: fresh.text, isTextLimited: fresh.isTextLimited),
                                     asset: asset, version: version)
            }
        }
        return PhotoSearchMatch(url: url, isMatch: query.matches(analysis))
    }
}

enum PhotoSearchOCRLanguages {
    static func resolve(preferred: [String], supported: [String]) -> [String] {
        let candidates = supported.map { (tag: $0, language: Locale.Language(identifier: $0)) }
        let matches = preferred.compactMap { tag -> String? in
            if supported.contains(tag) { return tag }
            let preference = Locale.Language(identifier: tag)
            guard let code = preference.languageCode else { return nil }
            let sameLanguage = candidates.filter { $0.language.languageCode == code }
            let sameScript = sameLanguage.filter { $0.language.script == preference.script }
            return sameScript.first { $0.language.region == preference.region }?.tag
                ?? sameScript.first?.tag
                ?? sameLanguage.first?.tag
        }
        let defaults = ["en-US", "zh-Hans", "zh-Hant"].filter(supported.contains)
        return (matches + defaults).reduce(into: [String]()) { languages, language in
            if !languages.contains(language) { languages.append(language) }
        }
    }
}

final class PhotoSearchVision: @unchecked Sendable {
    private static let workQueue = DispatchQueue(
        label: "epicz.photo-search.vision", qos: .utility, attributes: .concurrent, autoreleaseFrequency: .workItem
    )
    private static let maxThumbnailPixels = 2048
    private static let minimumCategoryConfidence: VNConfidence = 0.10
    private static let runsUnderRosetta: Bool = {
        #if arch(x86_64)
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        return sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        #else
        return false
        #endif
    }()
    // Accurate Vision OCR can fail in translated processes, even with CPU compute.
    private static let usesVisionKitOCR = runsUnderRosetta && ImageAnalyzer.isSupported
    static let usesLimitedOCR = runsUnderRosetta && !usesVisionKitOCR
    private static let recognitionLevel: VNRequestTextRecognitionLevel = usesLimitedOCR ? .fast : .accurate
    private static let textLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = recognitionLevel
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        return PhotoSearchOCRLanguages.resolve(preferred: Locale.preferredLanguages, supported: supported)
    }()

    private let classification: VNClassifyImageRequest?
    private let recognition: VNRecognizeTextRequest?
    private let cancellationLock = NSLock()
    private var isCancelled = false

    private init(mode: EpiczPhotoSearch.Mode) {
        if mode.includesContent {
            let request = VNClassifyImageRequest()
            if #available(macOS 14, *) {
                request.revision = VNClassifyImageRequestRevision2
            } else {
                request.revision = VNClassifyImageRequestRevision1
            }
            classification = request
        } else {
            classification = nil
        }

        if mode.includesText && !Self.usesVisionKitOCR {
            let request = VNRecognizeTextRequest()
            request.revision = VNRecognizeTextRequestRevision3
            request.recognitionLevel = Self.recognitionLevel
            request.automaticallyDetectsLanguage = true
            if !Self.textLanguages.isEmpty { request.recognitionLanguages = Self.textLanguages }
            if #available(macOS 14, *), let stages = try? request.supportedComputeStageDevices {
                for (stage, devices) in stages {
                    if let cpu = devices.first(where: { device in
                        if case .cpu = device { return true }
                        return false
                    }) {
                        request.setComputeDevice(cpu, for: stage)
                    }
                }
            } else {
                request.usesCPUOnly = true
            }
            recognition = request
        } else {
            recognition = nil
        }
    }

    static func analyze(_ input: FileImageSource, mode: EpiczPhotoSearch.Mode) async throws -> EpiczPhotoSearch.Analysis {
        try Task.checkCancellation()
        guard let image = thumbnail(from: input) else { return .init() }
        return try await analyze(image, mode: mode)
    }

    static func analyze(_ image: CGImage, mode: EpiczPhotoSearch.Mode) async throws -> EpiczPhotoSearch.Analysis {
        try Task.checkCancellation()
        let requests = PhotoSearchVision(mode: mode)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                workQueue.async {
                    continuation.resume(with: Result { try requests.perform(on: image) })
                }
            }
        } onCancel: {
            requests.cancel()
        }
        guard mode.includesText, Self.usesVisionKitOCR else { return result }
        try Task.checkCancellation()
        let analysis = try? await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
        try Task.checkCancellation()
        return .init(categories: result.categories, text: analysis?.transcript)
    }

    private func cancel() {
        cancellationLock.withLock { isCancelled = true }
        Self.workQueue.async { [self] in
            classification?.cancel()
            recognition?.cancel()
        }
    }

    private func checkCancellation() throws {
        if cancellationLock.withLock({ isCancelled }) { throw CancellationError() }
    }

    private func perform(on image: CGImage) throws -> EpiczPhotoSearch.Analysis {
        try checkCancellation()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)

        try checkCancellation()
        let categories: [String]? = classification.flatMap { request in
            guard (try? handler.perform([request])) != nil else { return nil }
            return (request.results ?? []).filter { $0.confidence >= Self.minimumCategoryConfidence }.map(\.identifier)
        }

        try checkCancellation()
        let text: String? = recognition.flatMap { request in
            guard (try? handler.perform([request])) != nil else { return nil }
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }

        try checkCancellation()
        return .init(categories: categories, text: text, isTextLimited: Self.usesLimitedOCR)
    }

    static func thumbnail(from input: FileImageSource) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = input.imageSource(options: sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbnailPixels
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }
}
