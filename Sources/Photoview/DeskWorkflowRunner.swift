#if !FLIPIC_PRO
import AppKit
import EpiczWorkflowCore
import Foundation
import Photos

enum DeskWorkflowStore {
    static let shared: WorkflowPresetStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let file = base.appendingPathComponent(AppInfo.dataFolderName, isDirectory: true)
            .appendingPathComponent("workflow-presets.json")
        return WorkflowPresetStore(fileURL: file)
    }()
}

struct DeskWorkflowRunProgress: Sendable {
    let completed: Int
    let total: Int
    let currentName: String
}

struct DeskWorkflowRunResult: Sendable {
    let matchedCount: Int
    let exportedCount: Int
    let xmpSyncedCount: Int
    let failedCount: Int
    let outputFolder: URL
    let cancelled: Bool
}

enum DeskWorkflowRunner {
    static func resolveOutputFolder(for preset: WorkflowPreset, project: DeskProject) -> URL {
        switch preset.destination {
        case .customFolder(let path) where !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        case .projectSubfolder(let rawName):
            let sub = WorkflowPreset.sanitizedSubfolderName(rawName)
            if project.isPhotosAlbum {
                let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                    ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
                let albumDir = WorkflowPreset.sanitizedSubfolderName(project.displayName)
                return pics
                    .appendingPathComponent("epicz Exports", isDirectory: true)
                    .appendingPathComponent(albumDir, isDirectory: true)
                    .appendingPathComponent(sub, isDirectory: true)
            }
            return project.folder.appendingPathComponent(sub, isDirectory: true)
        default:
            let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
            return pics.appendingPathComponent("epicz Exports", isDirectory: true)
        }
    }

    static func run(
        preset: WorkflowPreset,
        project: DeskProject,
        photos: [DeskPhoto],
        selectedURLs: Set<URL>,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: @escaping @Sendable (DeskWorkflowRunProgress) -> Void = { _ in }
    ) -> DeskWorkflowRunResult {
        let candidates = photos.map {
            WorkflowPhotoCandidate(
                id: $0.url.absoluteString,
                marked: $0.marked,
                favorite: $0.favorite,
                stars: $0.stars,
                isSelected: selectedURLs.contains($0.url)
            )
        }
        let matchedIDs = Set(WorkflowFilter.matching(candidates, scope: preset.scope).map(\.id))
        let matchedPhotos = photos.filter { matchedIDs.contains($0.url.absoluteString) }
        let outputFolder = resolveOutputFolder(for: preset, project: project)

        guard !matchedPhotos.isEmpty else {
            return DeskWorkflowRunResult(
                matchedCount: 0, exportedCount: 0, xmpSyncedCount: 0,
                failedCount: 0, outputFolder: outputFolder, cancelled: false
            )
        }

        do {
            try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        } catch {
            return DeskWorkflowRunResult(
                matchedCount: matchedPhotos.count, exportedCount: 0, xmpSyncedCount: 0,
                failedCount: matchedPhotos.count, outputFolder: outputFolder, cancelled: false
            )
        }

        let resolvedPreset: EpiczExportPreset?
        if case .exportPreset(let name) = preset.exportMode {
            resolvedPreset = try? EpiczExportPresetStore.shared.preset(named: name)
        } else {
            resolvedPreset = nil
        }
        let lutStore = try? EpiczLUTStore.applicationSupport()

        var exported = 0
        var xmpSynced = 0
        var failed = 0

        for (idx, photo) in matchedPhotos.enumerated() {
            if isCancelled() {
                return DeskWorkflowRunResult(
                    matchedCount: matchedPhotos.count,
                    exportedCount: exported,
                    xmpSyncedCount: xmpSynced,
                    failedCount: failed,
                    outputFolder: outputFolder,
                    cancelled: true
                )
            }
            onProgress(DeskWorkflowRunProgress(completed: idx, total: matchedPhotos.count, currentName: photo.displayName))

            if preset.syncXMP && !photo.isPhotosAsset {
                if XMPSidecarSync.exportPhoto(photo.url, marked: photo.marked, rating: photo.stars, label: photo.favorite ? .red : nil) {
                    xmpSynced += 1
                }
            }

            let ok: Bool
            switch preset.exportMode {
            case .copyOriginals:
                ok = copyOriginal(photo: photo, to: outputFolder)
            case .exportJPEG(let maxLongEdge, let quality):
                let q = min(max(quality <= 1.0 ? quality * 100.0 : quality, 40.0), 100.0)
                let opts = ExportOptions(keepMetadata: true, maxLongEdge: maxLongEdge, toSRGB: true)
                ok = exportImage(photo: photo, to: outputFolder, uti: "public.jpeg", ext: "jpg", quality: q, options: opts, lutStore: lutStore, cancelled: isCancelled)
            case .exportPreset:
                if let ep = resolvedPreset {
                    let opts = ep.resolvedOptions { EpiczExportLUTToken.encode($0) }
                    ok = exportImage(
                        photo: photo,
                        to: outputFolder,
                        uti: ep.format.rawValue,
                        ext: ep.format.filenameExtension,
                        quality: ep.quality,
                        options: opts,
                        lutStore: lutStore,
                        cancelled: isCancelled
                    )
                } else {
                    let opts = ExportOptions(keepMetadata: true, maxLongEdge: 2048, toSRGB: true)
                    ok = exportImage(photo: photo, to: outputFolder, uti: "public.jpeg", ext: "jpg", quality: 90.0, options: opts, lutStore: lutStore, cancelled: isCancelled)
                }
            }

            if ok { exported += 1 } else { failed += 1 }
        }

        onProgress(DeskWorkflowRunProgress(completed: matchedPhotos.count, total: matchedPhotos.count, currentName: ""))
        return DeskWorkflowRunResult(
            matchedCount: matchedPhotos.count,
            exportedCount: exported,
            xmpSyncedCount: xmpSynced,
            failedCount: failed,
            outputFolder: outputFolder,
            cancelled: false
        )
    }

    private static func copyOriginal(photo: DeskPhoto, to folder: URL) -> Bool {
        let fm = FileManager.default
        if let assetID = photo.assetIdentifier {
            return exportPhotosAssetOriginal(assetIdentifier: assetID, fallbackName: photo.displayName, to: folder)
        }
        let target = uniqueURL(in: folder, baseName: photo.url.deletingPathExtension().lastPathComponent, ext: photo.url.pathExtension)
        let tmp = folder.appendingPathComponent(".epicz-wf-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.copyItem(at: photo.url, to: tmp)
            try fm.moveItem(at: tmp, to: target)
            // Also copy matching .xmp sidecar if present and distinct from target
            let side = XMPSidecarSync.sidecarURL(for: photo.url)
            let targetSide = target.deletingPathExtension().appendingPathExtension("xmp")
            if fm.fileExists(atPath: side.path),
               side.standardizedFileURL != targetSide.standardizedFileURL,
               !fm.fileExists(atPath: targetSide.path) {
                let sideTmp = folder.appendingPathComponent(".epicz-wf-xmp-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: sideTmp) }
                try? fm.copyItem(at: side, to: sideTmp)
                try? fm.moveItem(at: sideTmp, to: targetSide)
            }
            return true
        } catch {
            return false
        }
    }

    private static func exportPhotosAssetOriginal(assetIdentifier: String, fallbackName: String, to folder: URL) -> Bool {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject else { return false }
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo || $0.type == .fullSizePhoto })
            ?? PHAssetResource.assetResources(for: asset).first else { return false }
        let nameURL = URL(fileURLWithPath: resource.originalFilename.isEmpty ? fallbackName : resource.originalFilename)
        let target = uniqueURL(in: folder, baseName: nameURL.deletingPathExtension().lastPathComponent, ext: nameURL.pathExtension.isEmpty ? "jpg" : nameURL.pathExtension)
        let tmp = folder.appendingPathComponent(".epicz-wf-ph-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sem = DispatchSemaphore(value: 0)
        var succeeded = false
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = false
        PHAssetResourceManager.default().writeData(for: resource, toFile: tmp, options: opts) { error in
            if error == nil {
                succeeded = (try? FileManager.default.moveItem(at: tmp, to: target)) != nil
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 30)
        return succeeded
    }

    private static func exportImage(
        photo: DeskPhoto,
        to folder: URL,
        uti: String,
        ext: String,
        quality: Double,
        options: ExportOptions,
        lutStore: EpiczLUTStore?,
        cancelled: () -> Bool
    ) -> Bool {
        let image: CGImage?
        if let assetID = photo.assetIdentifier {
            image = decodePhotoKitCGImage(assetIdentifier: assetID)
        } else {
            image = ImageLoader.decodedFull(url: photo.url)
        }
        guard let image else { return false }
        let stem = URL(fileURLWithPath: photo.displayName).deletingPathExtension().lastPathComponent
        let dest = uniqueURL(in: folder, baseName: stem.isEmpty ? "photo" : stem, ext: ext)
        return ImageExporter.export(
            image,
            source: photo.isPhotosAsset ? nil : photo.url,
            to: dest,
            uti: uti,
            quality: quality,
            options: options,
            lutStore: lutStore,
            cancelled: cancelled
        ) != nil
    }

    private static func decodePhotoKitCGImage(assetIdentifier: String) -> CGImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil).firstObject else { return nil }
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = false
        var result: CGImage?
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: PHImageManagerMaximumSize,
            contentMode: .default,
            options: opts
        ) { img, _ in
            result = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return result
    }

    private static func uniqueURL(in folder: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let first = ext.isEmpty ? folder.appendingPathComponent(baseName) : folder.appendingPathComponent("\(baseName).\(ext)")
        if !fm.fileExists(atPath: first.path) { return first }
        var idx = 2
        while true {
            let name = ext.isEmpty ? "\(baseName)_\(idx)" : "\(baseName)_\(idx).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            idx += 1
        }
    }
}

@MainActor
enum DeskWorkflowEditor {
    static func presentNewOrEdit(existing: WorkflowPreset? = nil) -> WorkflowPreset? {
        let alert = NSAlert()
        alert.messageText = existing == nil
            ? L10n.t("wf.editor.newTitle", "新建工作流预设")
            : L10n.t("wf.editor.editTitle", "编辑工作流预设")

        let nameField = NSTextField(string: existing?.name ?? L10n.t("wf.editor.defaultName", "我的交付工作流"))
        nameField.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let scopePopup = NSPopUpButton()
        scopePopup.addItems(withTitles: [
            L10n.t("wf.scope.marked", "已标记照片 (✓)"),
            L10n.t("wf.scope.favorites", "收藏照片 (♥)"),
            L10n.t("wf.scope.stars3", "三星及以上 (≥3★)"),
            L10n.t("wf.scope.stars4", "四星及以上 (≥4★)"),
            L10n.t("wf.scope.selected", "当前选中照片"),
            L10n.t("wf.scope.all", "项目全部照片"),
        ])
        switch existing?.scope ?? .marked {
        case .marked: scopePopup.selectItem(at: 0)
        case .favorites: scopePopup.selectItem(at: 1)
        case .minStars(let s) where s >= 4: scopePopup.selectItem(at: 3)
        case .minStars: scopePopup.selectItem(at: 2)
        case .selected: scopePopup.selectItem(at: 4)
        case .all: scopePopup.selectItem(at: 5)
        }

        let savedExportPresets = (try? EpiczExportPresetStore.shared.list()) ?? []
        let exportPopup = NSPopUpButton()
        exportPopup.addItems(withTitles: [
            L10n.t("wf.export.jpeg2048", "导出 JPEG（长边 2048px）"),
            L10n.t("wf.export.jpegFull", "导出原尺寸 JPEG"),
            L10n.t("wf.export.originals", "直接复制原件（含 .xmp）"),
        ] + savedExportPresets.map { L10n.f("wf.export.presetItem", "导出预设：%@", $0.name) })

        if let mode = existing?.exportMode {
            switch mode {
            case .exportJPEG(let edge, _):
                exportPopup.selectItem(at: edge == nil ? 1 : 0)
            case .copyOriginals:
                exportPopup.selectItem(at: 2)
            case .exportPreset(let pName):
                if let idx = savedExportPresets.firstIndex(where: { $0.name == pName }) {
                    exportPopup.selectItem(at: 3 + idx)
                }
            }
        }

        let subfolderField = NSTextField(string: {
            if case .projectSubfolder(let s) = existing?.destination { return s }
            if case .customFolder(let p) = existing?.destination { return p }
            return "Exports"
        }())
        subfolderField.placeholderString = "Exports"

        let xmpCheck = NSButton(checkboxWithTitle: L10n.t("wf.syncXMP", "同步挑片与星级到 .xmp 旁车"), target: nil, action: nil)
        xmpCheck.state = (existing?.syncXMP ?? true) ? .on : .off

        let deliveredCheck = NSButton(checkboxWithTitle: L10n.t("wf.markDelivered", "完成后将项目状态标为「已交付」"), target: nil, action: nil)
        deliveredCheck.state = (existing?.markDelivered ?? false) ? .on : .off

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: L10n.t("wf.editor.name", "名称")), nameField],
            [NSTextField(labelWithString: L10n.t("wf.editor.scope", "筛选范围")), scopePopup],
            [NSTextField(labelWithString: L10n.t("wf.editor.action", "输出动作")), exportPopup],
            [NSTextField(labelWithString: L10n.t("wf.editor.dest", "子目录 / 路径")), subfolderField],
            [NSGridCell.emptyContentView, xmpCheck],
            [NSGridCell.emptyContentView, deliveredCheck],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        alert.accessoryView = grid
        alert.addButton(withTitle: L10n.t("alert.save", "保存"))
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let scope: WorkflowScope
        switch scopePopup.indexOfSelectedItem {
        case 1: scope = .favorites
        case 2: scope = .minStars(3)
        case 3: scope = .minStars(4)
        case 4: scope = .selected
        case 5: scope = .all
        default: scope = .marked
        }

        let exportMode: WorkflowExportMode
        let eIdx = exportPopup.indexOfSelectedItem
        if eIdx == 1 {
            exportMode = .exportJPEG(maxLongEdge: nil, quality: 0.92)
        } else if eIdx == 2 {
            exportMode = .copyOriginals
        } else if eIdx >= 3, savedExportPresets.indices.contains(eIdx - 3) {
            exportMode = .exportPreset(name: savedExportPresets[eIdx - 3].name)
        } else {
            exportMode = .exportJPEG(maxLongEdge: 2048, quality: 0.9)
        }

        let destRaw = subfolderField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dest: WorkflowDestination = destRaw.hasPrefix("/") || destRaw.hasPrefix("~")
            ? .customFolder(destRaw)
            : .projectSubfolder(destRaw.isEmpty ? "Exports" : destRaw)

        return WorkflowPreset(
            id: existing?.id ?? UUID(),
            name: name,
            scope: scope,
            syncXMP: xmpCheck.state == .on,
            exportMode: exportMode,
            lutIdentifier: existing?.lutIdentifier,
            destination: dest,
            markDelivered: deliveredCheck.state == .on
        )
    }
}
#endif
