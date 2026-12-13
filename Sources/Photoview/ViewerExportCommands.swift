import AppKit

/// Presentation and availability for the viewers' saved-copy commands. Each source resolves
/// its own targets before creating this state.
@MainActor
struct ViewerExportCommands {
    typealias Mode = SinglePhotoExportPanel.Mode

    enum Selection {
        case folder(Int)
        case photos(Int)
        case draft
    }

    let selection: Selection
    let isReady: Bool

    static func menuMode(for action: Selector?) -> Mode? {
        switch action {
        case #selector(ViewerViewController.exportAs(_:)): return .export
        case #selector(ViewerViewController.resizeAs(_:)): return .resize
        case #selector(ViewerViewController.exportWithWatermark(_:)): return .watermark
        case #selector(ViewerViewController.showExportPresets(_:)): return .presets
        default: return nil
        }
    }

    func isEnabled(_ mode: Mode) -> Bool {
        guard isReady else { return false }
        switch selection {
        case .folder(let count), .photos(let count): return count > 0
        case .draft: return mode == .export
        }
    }

    func title(for mode: Mode) -> String {
        if case .folder(let count) = selection, count > 1 {
            switch mode {
            case .export: return L10n.f("menu.exportAsCount", "批量导出 %d 张…", count)
            case .resize: return L10n.f("menu.resizeCount", "批量调整尺寸（%d 张）…", count)
            case .watermark: return L10n.f("menu.exportWatermarkedCount", "批量加水印导出（%d 张）…", count)
            default: break
            }
        }
        switch mode {
        case .export:
            switch selection {
            case .photos(let count) where count > 1: return L10n.t("menu.exportAs", "导出为…")
            case .draft: return SystemPhotoLibraryEditView.exportTitle
            default: return SinglePhotoExportPanel.copyTitle
            }
        case .resize: return L10n.t("menu.resize", "调整尺寸…")
        case .watermark: return L10n.t("menu.exportWatermarked", "加水印导出…")
        case .presets: return ShortcutAction.exportPresets.title + "…"
        case .border: return L10n.t("menu.border", "加边框…")
        case .draft: return SystemPhotoLibraryEditView.exportTitle
        }
    }

    func validate(_ item: NSMenuItem, mode: Mode) -> Bool {
        item.title = title(for: mode)
        return isEnabled(mode)
    }
}
