import AppKit

enum LibraryBatchAction {
    case names, share, export(SinglePhotoExportPanel.Mode)
}

extension LibrarySelectionBatch {
    func confirm(_ action: LibraryBatchAction, scope: LibraryBatchScope, directory: URL?, window: NSWindow,
                 completion: @escaping (Operation?) -> Void) {
        func ownsHost() -> Bool {
            window.isVisible && scope.viewer?.isViewLoaded == true && scope.viewer?.view.window === window && !self.flag.isSet
        }
        guard ownsHost(), sheet == nil, window.attachedSheet == nil else { completion(nil); return }
        let count = scope.members.count, entireAlbum = count == scope.assets.count
        let description = entireAlbum
            ? L10n.f("photoLibrary.batch.all", "「%1$@」中的全部 %2$d 张照片", scope.title, count)
            : L10n.f("wb.pickedCount", "已选 %d 张", count)
        let alert: NSAlert
        var accessory: BatchAccessory?
        switch action {
        case .export(let mode):
            let (panel, options) = BatchExportUI.buildAlert(source: nil, count: count, picked: true,
                                                            mode: mode == .resize ? .resize : .export, directory: directory,
                                                            preselectWatermark: mode == .watermark)
            panel.buttons.first?.isEnabled = options.userChose
            options.options.watermarkRow.presentation.host = window
            if mode == .border { options.options.enableBorder() }
            if mode == .presets {
                DispatchQueue.main.async { [weak window, weak panel] in
                    if let panel, window?.attachedSheet === panel.window { options.focusPresetMenu() }
                }
            }
            alert = panel
            accessory = options
        case .names where !entireAlbum:
            completion(.names); return
        case .names, .share:
            alert = NSAlert()
            let title: String
            if case .names = action { title = L10n.t("menu.copyNames", "拷贝文件名") }
            else { title = L10n.t("menu.share", "分享…") }
            alert.messageText = title
            alert.addButton(withTitle: title)
            alert.addButton(withTitle: L10n.t("alert.cancel", "取消"))
        }
        alert.informativeText = description
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        sheet = alert.window
        alert.beginSheetModal(for: window) { [self] response in
            defer { accessory?.options.watermarkRow.presentation.invalidate() }
            accessory?.preview.cancel()
            guard sheet === alert.window else { completion(nil); return }
            sheet = nil
            guard response == .alertFirstButtonReturn, ownsHost() else { completion(nil); return }
            do {
                switch action {
                case .share: completion(.share(try LibraryBatchShareFiles()))
                case .names: completion(.names)
                case .export:
                    guard let accessory, accessory.userChose else { completion(nil); return }
                    let settings = try accessory.confirmedSettings()
                    guard !ViewerWindowController.isPhotosPackage(settings.outDir) else { throw CocoaError(.fileWriteNoPermission) }
                    let folder = try BatchConvert.OutputDirectory(settings.outDir)
                    ExportOptions.saved = settings.options
                    accessory.options.watermarkRow.rememberChoice()
                    UserDefaults.standard.set(accessory.formatIndex, forKey: "export.format")
                    UserDefaults.standard.set(settings.quality, forKey: "export.quality")
                    completion(.export(settings, folder))
                }
            } catch {
                completion(nil)
                if ownsHost(), window.attachedSheet == nil { NSAlert(error: error).beginSheetModal(for: window) }
            }
        }
    }
}
