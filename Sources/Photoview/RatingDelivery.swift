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

        func copy() throws -> Int {
            guard root.available, expected.allSatisfy({ $0.value.stillMatches($0.key) }),
                  ViewerViewController.deliverySnapshot(urls) == expected else {
                throw RawFileSafety.safetyError(RawFileSafety.unverifiedMessage)
            }
            if existing == nil { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
            let destination = try existing ?? DeliveryFolder(target)
            let result = ViewerViewController.transfer(urls, to: target, move: false, expected: expected, favorite: destination)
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
                    alert.beginSheetModal(for: window) { [weak self] response in
                        guard response == .alertFirstButtonReturn, let self else { return }
                        guard self.folderGeneration == generation, files == self.visibleRatingFiles, !self.isProcessing else {
                            self.flash(RawFileSafety.unverifiedMessage); return
                        }
                        self.copyRatingBatches(batches)
                    }
                } catch { self.flash(error.localizedDescription) }
            }
        }
    }

    private func copyRatingBatches(_ batches: [RatingDelivery.Batch]) {
        isProcessing = true
        flash(L10n.t("pro.splitting", "正在分文件夹…"))
        Self.folderWrites.enter()
        ratingQueue.async { [weak self] in
            defer { ViewerViewController.folderWrites.leave() }
            let messages = batches.map { batch -> String in
                do {
                    let failed = try batch.copy()
                    return batch.target.lastPathComponent + " · " + (failed == 0
                        ? L10n.f("pro.splitDoneCopy", "已把 %d 张照片按星级复制到子文件夹", Trash.photoCount(in: Set(batch.urls)))
                        : L10n.f("msg.batchFailed", "%d 个文件没能处理", failed))
                } catch { return batch.target.lastPathComponent + " · " + error.localizedDescription }
            }
            DispatchQueue.main.async { self?.isProcessing = false; self?.flash(messages.joined(separator: "\n"), seconds: 6) }
        }
    }
}
