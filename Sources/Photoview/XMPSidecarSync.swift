import AppKit
import EpiczXMPCore
import Foundation

/// 双向同步照片的挑片状态（标记/星级/颜色标签/方向/裁剪）与标准 `.xmp` 旁车文件，
/// 兼容 Lightroom Classic、Camera Raw、Bridge、Capture One 与 Photo Mechanic。
enum XMPSidecarSync {
    private static let writeLock = NSLock()

    static func sidecarURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("xmp")
    }

    static func readState(for url: URL) -> XMPSidecarState? {
        let side = sidecarURL(for: url)
        guard let data = try? Data(contentsOf: side),
              let doc = XMPSidecarDocument(data: data) else { return nil }
        return doc.readState()
    }

    @discardableResult
    static func writeState(_ state: XMPSidecarState, for url: URL, createIfMissing: Bool = true) -> Bool {
        let side = sidecarURL(for: url)
        var edits: [(XMPSidecarDocument.Namespace, String, String?)] = []
        if let rating = state.rating {
            edits.append((.xmp, "Rating", String(min(max(rating, -1), 5))))
        }
        if let label = state.label {
            edits.append((.xmp, "Label", label.isEmpty ? nil : label))
        }
        if let picked = state.picked {
            edits.append((.xmpDM, "good", picked ? "true" : nil))
        }
        if let orientation = state.orientation, (1...8).contains(orientation) {
            edits.append((.tiff, "Orientation", String(orientation)))
        }
        if let crop = state.crop, crop.isValid {
            edits.append((.crs, "HasCrop", "True"))
            edits.append((.crs, "CropTop", String(format: "%.6f", crop.top)))
            edits.append((.crs, "CropLeft", String(format: "%.6f", crop.left)))
            edits.append((.crs, "CropBottom", String(format: "%.6f", crop.bottom)))
            edits.append((.crs, "CropRight", String(format: "%.6f", crop.right)))
            edits.append((.crs, "CropAngle", String(format: "%.6f", crop.angle)))
        }
        guard !edits.isEmpty else { return true }

        writeLock.lock()
        defer { writeLock.unlock() }

        let existingData = try? Data(contentsOf: side)
        if existingData == nil && !createIfMissing { return true }

        let hasAnyNonEmptyValue = (state.rating ?? 0) != 0
            || !(state.label ?? "").isEmpty
            || state.picked == true
            || state.orientation != nil
            || state.crop != nil
        if existingData == nil && !hasAnyNonEmptyValue { return true }

        guard let updatedData = XMPSidecarDocument.applying(edits, to: existingData) else { return false }
        if existingData == updatedData { return true }

        let identity = RawFileSafety.FileIdentity(at: side)
        let tmp = side.deletingLastPathComponent().appendingPathComponent(".epicz-xmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try updatedData.write(to: tmp, options: .withoutOverwriting)
            if let identity {
                guard identity.stillMatches(side) else { return false }
                _ = try FileManager.default.replaceItemAt(side, withItemAt: tmp)
            } else {
                try RawFileSafety.renameExclusively(tmp, to: side)
            }
            return true
        } catch {
            return false
        }
    }

    /// 将一张照片当前的 epicz 挑片状态导出到 `.xmp` 旁车（仅在已有旁车或存在非空标记时写入）。
    @discardableResult
    static func exportPhoto(_ url: URL, marked: Bool, rating: Int, label: TagColor?) -> Bool {
        let state = XMPSidecarState(
            rating: rating,
            label: label?.xmpLabel ?? "",
            picked: marked
        )
        return writeState(state, for: url, createIfMissing: true)
    }

    /// 从 `.xmp` 旁车读取挑片、星级、颜色标签并同步回 epicz（Finder 标签 / Rating）。
    @discardableResult
    static func importPhoto(_ url: URL) -> Bool {
        guard let state = readState(for: url) else { return false }
        var changed = false
        if let picked = state.picked {
            if Marks.isMarked(url) != picked {
                if Marks.set(picked, for: url) { changed = true }
            }
        }
        if let rating = state.rating, rating >= 0 {
            if Rating.read(url) != rating {
                if Rating.write(rating, to: url) { changed = true }
            }
        }
        if let rawLabel = state.label, let color = TagColor.fromXMP(rawLabel) {
            let existing = FinderTags.colors(of: url)
            if !existing.contains(color) {
                if FinderTags.set(color, on: true, for: url) { changed = true }
            }
        }
        return changed
    }
}

extension ViewerViewController {
    private var xmpTargetURLs: [URL] {
        let selected = targetedSelectionURLs()
        if !selected.isEmpty { return selected }
        if let current = folder.current?.url { return [current] }
        return []
    }

    private func targetedSelectionURLs() -> [URL] {
        let indices = filmstrip.collectionView.selectionIndexPaths.map(\.item).sorted()
        let urls = indices.compactMap { folder.items.indices.contains($0) ? folder.items[$0].url : nil }
        return urls
    }

    @objc func exportSelectionToXMP(_ sender: Any?) {
        let targets = xmpTargetURLs
        guard !targets.isEmpty else { return }
        var exported = 0
        var failed = 0
        for url in targets {
            let item = folder.items.first(where: { $0.url == url })
            let marked = item?.marked ?? Marks.isMarked(url)
            let rating = item?.rating ?? Rating.read(url)
            let label = item?.tagColors.colors.first ?? FinderTags.colors(of: url).colors.first
            if XMPSidecarSync.exportPhoto(url, marked: marked, rating: rating, label: label) {
                exported += 1
            } else {
                failed += 1
            }
        }
        if failed == 0 {
            flash(L10n.f("xmp.exportDone", "已同步 %d 张照片的挑片与标签到 XMP 旁车", exported), seconds: 2.0)
        } else {
            flash(L10n.f("xmp.exportPartial", "已同步 %1$d 张到 XMP，%2$d 张失败", exported, failed), seconds: 2.5)
        }
    }

    @objc func importXMPForSelection(_ sender: Any?) {
        let targets = xmpTargetURLs
        guard !targets.isEmpty else { return }
        var updated = 0
        for url in targets {
            if XMPSidecarSync.importPhoto(url) {
                updated += 1
            }
        }
        if updated > 0 {
            reloadFolderMetadataAfterXMPSync(for: targets)
            flash(L10n.f("xmp.importDone", "已从 XMP 旁车导入 %d 张照片的挑片与标签", updated), seconds: 2.0)
        } else {
            flash(L10n.t("xmp.importNone", "所选照片的 XMP 旁车没有可导入的新变更"), seconds: 1.8)
        }
    }

    private func reloadFolderMetadataAfterXMPSync(for urls: [URL]) {
        for url in urls {
            folder.setMarked(Marks.isMarked(url), url: url)
            let meta = Rating.readBoth(url)
            folder.setRating(meta.rating, url: url)
            var tags = FinderTags.colors(of: url)
            if let label = meta.label { tags.insert(label) }
            folder.setTagColors(tags, url: url)
        }
        filmstrip.collectionView.reloadData()
        updateRatingLabel()
    }
}
