import AppKit

enum RatingDelivery {
    static func groups(_ ratings: [URL: Int]) -> [Int: [URL]] {
        var result: [Int: [URL]] = [:]
        for files in Dictionary(grouping: ratings.keys, by: RawFileSafety.stem).values {
            let pair = RawFileSafety.uniquePair(in: files)
            for file in files {
                var value = ratings[file] ?? 0
                if let pair, file == pair.jpeg || file == pair.raw {
                    value = max(ratings[pair.jpeg] ?? 0, ratings[pair.raw] ?? 0)
                }
                if value > 0 { result[value, default: []].append(file) }
            }
        }
        return result
    }

    struct Summary {
        let total: Int
        var completed = 0, failed = 0
        var remaining: Int { total - completed - failed }
        var destinations = [DeliveryFolder]()
        var failure: String?

        // Check again at the time the user asks to reveal the folders.
        var revealable: [URL] { destinations.filter(\.availableForReading).map(\.url) }

        var counts: String {
            L10n.f("delivery.counts", "已复制 %1$d 组 · 失败 %2$d 组 · 未处理 %3$d 组", completed, failed, remaining)
        }
    }

    typealias CopyFile = (URL, URL) throws -> Void

    // Confined to the rating queue. Progress is published only after a whole group has settled.
    final class Job {
        let cancelled: () -> Bool
        private let copyFile: CopyFile
        private let progress: (Summary) -> Void
        private(set) var summary: Summary

        init(total: Int, cancelled: @escaping () -> Bool = { false }, copyFile: @escaping CopyFile = FileManager.default.copyItem,
             progress: @escaping (Summary) -> Void = { _ in }) {
            summary = Summary(total: total)
            self.cancelled = cancelled
            self.copyFile = copyFile
            self.progress = progress
        }

        func finishGroup(in folder: DeliveryFolder?, reason: String?) {
            if let folder {
                summary.completed += 1
                if summary.destinations.last != folder { summary.destinations.append(folder) }
            } else {
                fail(1, reason: reason)
                return
            }
            progress(summary)
        }

        func fail(_ count: Int, reason: String?) {
            guard count > 0 else { return }
            summary.failed += count
            summary.failure = summary.failure ?? reason
            progress(summary)
        }

        // Keep intermediate files private until every companion has been copied. The existing
        // exclusive group rename rolls back collisions during publication without touching originals.
        func copyGroup(_ files: [URL], to destinations: [URL], in folder: DeliveryFolder,
                       originals: Set<URL>, expected: [URL: RawFileSafety.FileIdentity]) throws {
            let fm = FileManager.default
            let staging = folder.url.appendingPathComponent(".epicz-rating-\(UUID().uuidString)", isDirectory: true)
            guard folder.available else { throw CocoaError(.fileWriteNoPermission) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            guard let directory = RawFileSafety.FileIdentity(at: staging, directory: true) else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            func current() -> Bool {
                folder.matches(folder.url) && RawFileSafety.FileIdentity(at: staging, directory: true).map(directory.isSameFile(as:)) == true
            }
            var moves = [RawFileSafety.FileMove](), marked = [URL]()
            defer {
                if current() {
                    for move in moves where RawFileSafety.FileIdentity(at: move.source).map(move.identity.isSameFile(as:)) == true {
                        try? fm.removeItem(at: move.source)
                    }
                    _ = rmdir(staging.path)
                }
            }
            for (source, output) in zip(files, destinations) {
                guard current(), expected[source]?.stillMatches(source) == true else {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                if originals.contains(source), try CardMarks.transferMark(for: source) != nil { marked.append(output) }
                let temporary = staging.appendingPathComponent(output.lastPathComponent)
                do { try copyFile(source, temporary) }
                catch {
                    // A failed copy can leave a truncated file in this private staging directory.
                    if current(), RawFileSafety.FileIdentity(at: temporary) != nil { _ = unlink(temporary.path) }
                    throw error
                }
                guard let stamp = RawFileSafety.FileIdentity(at: temporary) else {
                    throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
                }
                moves.append(.init(source: temporary, destination: output, identity: stamp))
            }
            guard current(), files.allSatisfy({ expected[$0]?.stillMatches($0) == true }) else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            try RawFileSafety.moveTogether(moves) { _ in
                guard current() else { throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage) }
            }
            for url in marked where !Marks.set(true, for: url) {
                throw RawFileSafety.safetyError(L10n.f("msg.markFailed", "标记没能写入：%@", url.lastPathComponent))
            }
        }
    }

    static func run(_ batches: [Batch], cancelled: @escaping () -> Bool = { false },
                    copyFile: @escaping CopyFile = FileManager.default.copyItem,
                    progress: @escaping (Summary) -> Void = { _ in }) -> Summary {
        let job = Job(total: batches.reduce(0) { $0 + $1.count }, cancelled: cancelled, copyFile: copyFile, progress: progress)
        for batch in batches {
            if cancelled() { break }
            let before = job.summary.remaining
            do { _ = try batch.copy(job: job) }
            catch {
                // A preflight rejection can cover a whole batch before transfer reaches its group loop.
                let processed = before - job.summary.remaining
                job.fail(batch.count - processed, reason: error.localizedDescription)
            }
        }
        return job.summary
    }

    struct Batch {
        let root: DeliveryFolder, target: URL, urls: [URL], stars: Int
        let existing: DeliveryFolder?
        let expected: [URL: RawFileSafety.FileIdentity]

        init(root: DeliveryFolder, stars: Int, urls: [URL]) throws {
            self.root = root
            self.stars = stars
            self.urls = urls
            target = root.url.appendingPathComponent(L10n.f("pro.splitFolder", "%d 星", stars), isDirectory: true)
            existing = RawFileSafety.pathExists(target) ? try DeliveryFolder(target) : nil
            guard existing?.matches(target) != false, let snapshot = ViewerViewController.deliverySnapshot(urls) else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            expected = snapshot
        }

        var count: Int { Set(urls.map { $0.deletingPathExtension() }).count }

        func copy(job: Job? = nil) throws -> Int {
            guard root.available, expected.allSatisfy({ $0.value.stillMatches($0.key) }),
                  ViewerViewController.deliverySnapshot(urls) == expected else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            let job = job ?? Job(total: count)
            guard !job.cancelled() else { return 0 }
            if existing == nil { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
            let destination = try existing ?? DeliveryFolder(target)
            let result = ViewerViewController.transfer(urls, to: target, move: false, expected: expected, favorite: destination, rating: job)
            if job.cancelled() { return result.failed }
            if let reason = result.blockedReason { throw RawFileSafety.safetyError(reason) }
            return result.failed
        }
    }

    static func prepare(_ urls: [URL], in directory: URL) throws -> [Batch] {
        let root = try DeliveryFolder(directory)
        guard let inventory = RawFileSafety.Directory(at: directory), root.available else { throw CocoaError(.fileReadNoPermission) }
        var ratings: [URL: Int] = [:]
        for url in urls where !Video.isVideo(url) {
            let members = inventory.members(of: url)
            let photos = members.filter { ImageLoader.isSupportedExtension($0.lastPathComponent) }
            guard photos.count == 1 || (photos.count == 2 && RawFileSafety.uniquePair(in: photos) != nil) else {
                throw RawFileSafety.safetyError(RawFileSafety.linkedMessage)
            }
            let side = inventory.sidecar(for: url)
            ratings[url] = Rating.readBoth(url, hasSidecar: side != nil, sidecar: side).rating
        }
        return try groups(ratings).sorted { $0.key > $1.key }.map { try Batch(root: root, stars: $0.key, urls: $0.value) }
    }

    @MainActor final class ProgressPanel: NSObject {
        let cancelled = AtomicFlag()
        private let alert = NSAlert()
        private let bar = NSProgressIndicator()
        private let counts = NSTextField(wrappingLabelWithString: "")
        private weak var host: NSWindow?
        private var finished = false

        init(in window: NSWindow, total: Int) {
            super.init()
            host = window
            alert.messageText = L10n.t("pro.splitting", "正在分文件夹…")
            alert.informativeText = L10n.t("delivery.stopHint", "取消时会完成当前组，并保留已复制的文件。")
            bar.isIndeterminate = false
            bar.maxValue = Double(total)
            let stack = NSStackView(views: [bar, counts])
            stack.orientation = .vertical
            stack.alignment = .leading
            bar.widthAnchor.constraint(equalToConstant: 340).isActive = true
            counts.preferredMaxLayoutWidth = 340
            update(Summary(total: total))
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
            alert.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1b}"
            alert.window.animationBehavior = .none
            NotificationCenter.default.addObserver(self, selector: #selector(closing(_:)), name: NSWindow.willCloseNotification, object: window)
            alert.beginSheetModal(for: window) { [weak self] _ in
                guard let self, !self.finished else { return }
                self.cancelled.set()
            }
        }

        @objc private func closing(_ note: Notification) {
            cancelled.set()
            finish()
        }

        func update(_ summary: Summary) {
            guard !finished, !cancelled.isSet else { return }
            bar.doubleValue = Double(summary.completed + summary.failed)
            counts.stringValue = summary.counts
        }

        func finish() {
            guard !finished else { return }
            finished = true
            NotificationCenter.default.removeObserver(self)
            if let host, host.attachedSheet === alert.window { host.endSheet(alert.window, returnCode: .stop) }
        }
    }
}

extension ViewerViewController {
    private var visibleRatingFiles: [URL] {
        var seen = Set<URL>()
        return folder.items.flatMap { item in [item.url, folder.ratingPartner(of: item.url)].compactMap { $0 } }
            .filter { seen.insert($0).inserted }
    }

    @objc func copyByRating(_ sender: Any?) {
        guard canCopyToFavorite, let window = view.window, let directory = folder.folderURL else { return }
        let generation = folderGeneration, files = visibleRatingFiles
        isProcessing = true
        ratingQueue.async { [weak self, weak window] in
            let result = Result { try RatingDelivery.prepare(files, in: directory) }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self else { return }
                self.isProcessing = false
                guard let window, self.view.window === window, self.canCopyToFavorite,
                      generation == self.folderGeneration, files == self.visibleRatingFiles else { return }
                do {
                    let batches = try result.get()
                    guard !batches.isEmpty else { self.flash(L10n.t("pro.splitNone", "这个文件夹里还没有评过星的照片")); return }
                    let alert = NSAlert()
                    alert.messageText = L10n.t("pro.splitTitle", "按星级分到子文件夹")
                    let lines = batches.map { L10n.f("pro.splitLine", "%1$@  %2$d 张 → 「%3$@」", Rating.stars($0.stars), Trash.photoCount(in: Set($0.urls)), $0.target.lastPathComponent) }
                    alert.informativeText = L10n.f("pro.splitInfo", "子文件夹建在「%@」里。", directory.path) + "\n\nRAW + JPG → max(★)\n" + lines.joined(separator: "\n")
                    alert.addButton(withTitle: L10n.t("exp.f.copy", "复制（原件留在这里）"))
                    alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
                    alert.beginSheetModal(for: window) { [weak self, weak window] response in
                        guard response == .alertFirstButtonReturn, let self, let window, self.view.window === window else { return }
                        guard self.folderGeneration == generation, files == self.visibleRatingFiles, !self.isProcessing else {
                            self.flash(RawFileSafety.unverifiedMessage); return
                        }
                        self.copyRatingBatches(batches, in: window)
                    }
                } catch { self.flash(error.localizedDescription) }
            }
        }
    }

    private func copyRatingBatches(_ batches: [RatingDelivery.Batch], in window: NSWindow) {
        isProcessing = true
        let panel = RatingDelivery.ProgressPanel(in: window, total: batches.reduce(0) { $0 + $1.count })
        let cancelled = panel.cancelled
        Self.folderWrites.enter()
        ratingQueue.async { [weak self, weak window] in
            let summary = RatingDelivery.run(batches, cancelled: { cancelled.isSet }, progress: { state in
                DispatchQueue.main.async { panel.update(state) }
            })
            DispatchQueue.main.async {
                defer { ViewerViewController.folderWrites.leave() }
                panel.finish()
                guard let self else { return }
                self.isProcessing = false
                guard let window, self.view.window === window, window.isVisible else { return }
                var message = summary.counts
                if summary.remaining > 0 { message += "\n" + L10n.t("delivery.stopped", "已取消，已复制的文件已保留。") }
                if let failure = summary.failure { message += "\n" + failure }
                let reveal = summary.destinations.isEmpty ? nil : L10n.t("menu.reveal", "在 Finder 中显示")
                self.flash(message, seconds: 10, actionTitle: reveal) { [weak self] in
                    self?.ratingQueue.async { [weak self] in
                        let folders = summary.revealable
                        DispatchQueue.main.async {
                            guard let self, self.view.window?.isVisible == true else { return }
                            if folders.isEmpty { self.flash(L10n.t("delivery.unavailable", "无法访问常用文件夹。请检查磁盘连接或重新添加文件夹。")) }
                            else { NSWorkspace.shared.activateFileViewerSelecting(folders) }
                        }
                    }
                }
            }
        }
    }
}
