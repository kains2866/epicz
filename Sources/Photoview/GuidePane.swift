import AppKit

final class GuidePane: NSViewController, SettingsPane, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let scroll = NSTextView.scrollableTextView()

    override func loadView() {
        let root = NSView()
        search.placeholderString = ContextHelp.guide + "   ·   RAW, LUT, …"
        search.setAccessibilityLabel(ContextHelp.guide)
        search.identifier = .init("guide.search")
        search.delegate = self
        let row = NSStackView(views: [search])
        #if !FLIPIC_PRO
            row.addArrangedSubview(pillButton(ShortcutAction.workbench.title, self, #selector(openDesk)))
        #endif
        row.addArrangedSubview(pillButton(L10n.t("set.tab.shortcuts", "快捷键"), self, #selector(openKeys)))
        let text = scroll.documentView as? NSTextView
        text?.isEditable = false
        text?.drawsBackground = false
        text?.textContainer?.replaceLayoutManager(HelpLayoutManager())
        text?.textContainerInset = NSSize(width: 15, height: 12)
        let panel = settingsPanel()
        panel.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        for child in [row, panel] as [NSView] {
            root.addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = false
            child.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24).isActive = true
            child.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24).isActive = true
        }
        NSLayoutConstraint.activate([
            root.heightAnchor.constraint(equalToConstant: 490),
            row.topAnchor.constraint(equalTo: root.topAnchor),
            panel.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 12),
            panel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: panel.topAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
        ])
        view = root
    }

    #if !FLIPIC_PRO
        @objc private func openDesk() { ProjectDesk.shared.present() }
    #endif
    @objc private func openKeys() { SettingsWindowController.shared.show(.shortcuts) }
    func controlTextDidChange(_ obj: Notification) { render() }
    func reload() {
        search.stringValue = ""
        render()
    }

    private func render() {
        guard let text = scroll.documentView as? NSTextView else { return }
        let result = NSMutableAttributedString()
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let ratings = ContextHelp.ratings
        func section(_ heading: String, _ steps: [String], _ actions: [ShortcutAction] = []) {
            let keys = ContextHelp.keys(actions)
            let body = (steps + keys).joined(separator: "\n")
            guard query.isEmpty || (heading + " " + body).localizedStandardContains(query) else { return }
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = result.length == 0 ? 0 : 16
            style.paragraphSpacing = 10
            result.append(
                NSAttributedString(
                    string: heading + "\n",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
                    ]))
            for step in steps where !step.isEmpty {
                result.append(HelpLayoutManager.line(step, shortcut: step == ratings, indent: 14))
            }
            for key in keys { result.append(HelpLayoutManager.line(key, shortcut: true, indent: 14)) }
        }
        let t = L10n.t
        let folder = t("guide.folder", "文件夹") + " · "
        let photo = t("menu.photo", "照片") + " → "
        let file = t("menu.file", "文件") + " → "
        let delivery = file + t("pro.f.sendTo", "常用文件夹") + " → "
        let tools = t("menu.tools", "工具") + " → "
        let find = photo + t("photoSearch.field", "搜索照片") + " → " + EpiczPhotoSearchBar.submitHint
        if FeedbackWindowController.configuredEndpoint != nil {
            section(t("feedback.title", "反馈建议"), [t("guide.feedbackDraft", "修正提示的错误后再发送。发送失败会保留草稿。")])
        }
        section(
            folder + file + t("menu.open", "打开…"),
            [
                t("guide.folderStart", "拖入文件夹，用方向键浏览。按住 ⌘ 点选多张缩略图。"),
                t("guide.finishFolderEdit", "在文件夹中切换照片或模式前，请先完成或取消裁剪、加边框操作。"),
                t("guide.cancelCrop", "在文件夹中调整裁剪或拉直后，按 Esc 或点「取消」会先询问。放弃本次修改会保留之前的旋转。"),
                t("guide.pauseLUT", "进入画廊、对比或清理模式时暂停 LUT 预览，回到单张静态照片后恢复。"),
                t("guide.histogramSpace", "贴合预览或空间不足时，直方图会暂时隐藏。"),
                t("guide.pauseKeys", "放映中按空格键或回车键暂停或继续。"),
                t("guide.peekSize", "贴合预览按照片比例缩放。屏幕空间允许时，照片长边至少为 360 点。"),
                t("guide.closeLUT", "关闭照片会清除滤镜、眼睛放大记录和检视结果。"),
                t("mm.sheetTitle", "修复错误的图片后缀") + " · " + t("guide.repair", "修复完成后才能关闭窗口或切换文件夹。"),
                t("guide.repairSearch", "修复后保留搜索和选区，改名后仍匹配的照片会继续选中。"),
                t("guide.commandWindow", "先切回看图窗口再操作照片。从图库拷贝文件后，请在 30 分钟内粘贴。"),
                t("guide.recordShortcut", "录制快捷键时暂停全局快捷键，按 Esc 取消录制。"),
                t("guide.toolFrames", "工具窗口会记住位置，废纸篓和清理窗口还会记住大小。"),
                tools + t("menu.cleanup", "清理模式") + " → " + t("cleanup.closedEyes", "闭眼") + " / " + t("cleanup.blurry", "模糊 / 虚焦"),
                find,
                t("guide.searchStop", "停止文件夹搜索会保留已显示的结果。清除筛选或退出搜索可恢复原选区。"),
                file + SinglePhotoExportPanel.copyTitle + " · " + t("wb.view.single", "单张"),
                file + t("menu.exportFolder", "导出到文件夹…") + "  " + ViewerViewController.folderExportScope,
                t("exp.f.copy", "复制（原文件留在这里）") + " / " + t("exp.f.move", "移动（从这里移走）"),
            ])
        section(
            file + t("library.open", "打开系统照片图库"),
            [
                t("guide.libraryStart", "允许访问照片后，打开相簿，点选照片。"),
                t("photoLibrary.viewDefaults", "图库跟随名称、拍摄和修改时间排序，直到在本窗口另选顺序。HDR 需要兼容的照片和屏幕。"),
                t("menu.view", "显示") + " → " + t("lut.panel.title", "LUT 滤镜") + " → " + t("photoLibrary.edit.apply", "应用到当前照片"),
                "✎ " + t("menu.edit", "编辑") + " → " + ShortcutAction.straighten.title,
                SystemPhotoLibraryEditView.saveTitle + " · " + t("photoLibrary.edit.updateTip", "更新当前照片，可恢复原片"),
                SystemPhotoLibraryEditView.createTitle + " · " + t("photoLibrary.edit.createTip", "在图库新增一张，保留当前版本"),
                t("guide.libraryEditingPanels", "Esc 先关闭 LUT 面板。退出编辑或从 RAW/JPEG 返回后，信息面板会恢复。"),
                ([t("exif.shutter", "快门")] + [0.8, 0.5, 1 / 125.0].compactMap { ExifReader.shutterText($0) }).joined(separator: " · "),
                file + SystemPhotoLibraryEditView.exportTitle,
                SystemPhotoLibraryEditView.revertTitle + " · " + t("photoLibrary.edit.revertWarning", "恢复图库原片会移除所有已保存的编辑。"),
                tools + ShortcutAction.cleanup.title,
                find, t("guide.librarySearchBatch", "下一批首次命中或确认无结果前，保留当前搜索结果。"),
                file + LibraryOriginalPanel.title + " · " + t("photoLibrary.originals.companions", "包括备用照片（RAW/JPEG）和实况照片视频"),
                [t("membership.add", "添加到相簿…"), t("membership.remove", "从相簿移除…"), t("membership.reverse", "撤销上次相簿变更…")].joined(separator: " · "),
            ])
        #if !FLIPIC_PRO
            section(
                t("menu.window", "窗口") + " → " + ShortcutAction.workbench.title,
                [
                    ContextHelp.projectSteps,
                    [t("wb.status.todo", "待挑"), t("wb.status.culling", "挑片中"), t("wb.status.delivered", "已交付")].joined(
                        separator: " → "),
                    [
                        t("wb.view.grid", "宫格"), t("wb.view.gridPreview", "宫格 + 大图"), t("wb.view.filmstrip", "胶片条"),
                        t("wb.view.single", "单张"), t("wb.view.compare", "对比") + " 2–9",
                    ].joined(separator: " · "),
                ], [.workbench])
        #endif
        section(
            ShortcutAction.Group.browse.title, [t("sc.fixed", "⌘O"), t("set.trackpadNote", "双指左右滑翻页"),
                t("guide.infoWindow", "在设置中选择默认值。切换信息层级、翻译或隐藏照片说明的译文只影响当前窗口。"),
                t("info.map.session", "显示地图仅限当前文件夹和窗口，在系统照片图库中仅限当前照片。以后自动显示适用于所有窗口。"),
                t("guide.mapRetry", "地图加载失败时，可仅为当前照片重试，不会更改自动加载设置。")],
            [.filmstrip, .info, .zoomEye, .histogram, .clipping, .focusPeaking, .afPoint])
        section(t("menu.view", "显示") + " → " + ShortcutAction.thumbnailGallery.title,
                ContextHelp.gallerySteps, [.thumbnailGallery])
        section(
            ShortcutAction.Group.pick.title,
            [
                t("guide.pick", "在缩略图栏按住 ⌘ 点选多张，按住 ⇧ 连选。用星形按钮筛选。标记和颜色标签仅用于文件夹。"),
                t("guide.stripKeys", "按 Tab 聚焦胶片条。按 ← 或 → 移动一项，按住 Shift 扩选。"),
                ratings ?? "", t("lib.rating.requiresSupport", "需要 macOS 27+ 的照片评分支持"),
                folder + photo + t("menu.nameMatch", "按文件名清单挑图…") + "  " + t("nameSelect.hint", "输入文件名或完整尾号。")
                    + "  IMG_0021.JPG, 0042  ⌘↩  ·  " + t("nameSelect.videos", "视频，暂不支持"),
            ], [.mark, .markedOnly, .rate0, .tagRed, .tagYellow, .tagGreen, .tagBlue])
        section(
            t("wb.view.compare", "对比") + " 2–9",
            [
                ShortcutAction.filmstrip.title + " → ⌘ / ⇧ → " + photo + t("wb.view.compare", "对比") + " 2–9",
                ContextHelp.grids, "Esc   " + t("ba.exit", "退出对比"),
                t("guide.infoFocus", "在信息面板文字中用方向键移动光标，按 Esc 回到当前照片。"),
            ], [.compare, .compare4, .comparePane, .compareSync])
        section(
            ShortcutAction.photoSearch.title,
            [
                folder + t("guide.searchFocus", "点击缩略图时，搜索框会保留光标和选中的文字。"),
                folder + t("guide.freezeResults", "画廊、对比和清理使用进入时的搜索结果。返回后结束搜索，保留其他筛选条件。"),
                t("photoSearch.mode", "搜索范围") + " → " + t("photoSearch.mode.content", "内容") + " / "
                    + t("photoSearch.mode.text", "文字"), t("set.searchIndex.note", "识别结果保存在本机。"),
            ], [.photoSearch, .copyText])
        section(
            ShortcutAction.cleanup.title,
            [
                [
                    t("cleanup.duplicate", "完全重复"), cleanupText("visual"), t("cleanup.similar", "相似连拍"), t("cleanup.closedEyes", "闭眼"),
                    t("cleanup.blurry", "模糊 / 虚焦"),
                ].joined(separator: " · "), ContextHelp.cleanupKeys,
            ] + ContextHelp.reviewKeys + [
                "⌘Z   " + cleanupText("undo"),
                "= / −   " + t("menu.zoomIn", "放大") + " / " + t("menu.zoomOut", "缩小"),
                cleanupText("gridPreviewGuide"),
                t("cleanup.compare.detailRetry", "仅预览，高清载入失败 · 重试"),
                cleanupText("deleteAll") + " · " + cleanupText("deleteAllHint") + "   Esc → " + t("alert.cancel", "取消"),
                L10n.f("cleanup.ui.blockedGroupGuide", "「%@」不可用时，将指针停在按钮上可查看各项原因及对应的照片数量。", cleanupText("deleteAll")),
                cleanupText("stage") + " → " + cleanupText("pending") + " → " + cleanupText("confirm"),
                cleanupText("pendingGuide"),
                cleanupText("remove") + " / " + cleanupText("delete") + " · " + cleanupText("warning"),
                t("set.cleanupIndex.retention", "清理索引保留") + " · " + t("set.cleanupIndex.note", ""),
                "Finder · " + t("menu.tools", "工具") + " → "
                    + [
                        t("menu.trashUnmarked", "没标记的移到废纸篓…"), t("menu.trashUnrated", "没评星的移到废纸篓…"),
                        t("folderCleanup.outside", "将多选以外的照片移到废纸篓…"),
                    ].joined(separator: " / "), t("folderCleanup.scope", "请核对文件的标记和星级。"),
                "⌘Z   " + t("trashhelp.undo", "撤销最近一次删除"),
                t("guide.restoreFolder", "放回文件后，请重新扫描目标文件夹，再继续清理。"),
                t("trashbrowse.title", "废纸篓里的照片") + " · " + t("trashbrowse.rescan", "重新扫描") + " / " + t("trashbrowse.details", "查看详情…"),
            ], [.cleanup])
        section(
            "RAW + JPEG · " + ShortcutAction.edit.title,
            [photo + ShortcutAction.mergePairs.title, t("set.editorNote", "有唯一配对时优先打开 RAW。")],
            [.switchPair, .edit, .straighten, .saveRotation])
        section(
            "LUT · " + t("exp.preset.menu", "导出预设"),
            [
                ShortcutAction.lutPanel.title + " → " + t("lut.panel.import", "导入 .cube…") + " → "
                    + t("lut.panel.intensity", "强度") + " → " + t("lut.panel.save", "保存预设"),
                t("lut.guide.reuse", "重复导入内容相同的 .cube 文件会选中已有滤镜。"),
                t("lut.panel.manage", "管理 LUT") + " → " + t("lut.panel.remove", "移除已导入的 LUT") + " / " + t("lut.panel.restore", "恢复 LUT"),
                t("lut.panel.removeInfo", "原始文件和图库编辑会保留。可在“管理 LUT”中恢复此滤镜。"),
                t("lut.guide.zero", "强度设为 0% 时保留所选滤镜，新导出不继承滤镜。"),
                t("lut.guide.escape", "Esc 取消名称编辑，再按一次关闭 LUT 面板。"),
                file + ShortcutAction.exportPresets.title + " → " + t("exp.preset.save", "保存当前设置…"), ContextHelp.presets,
                t("exp.longEdge", "长边不超过") + " · " + t("exp.invalidEdge", "请输入至少 64 像素的整数，或取消长边限制。"),
                t("wm.preview", "预览") + " · " + t("exp.preview.color", "不支持这张照片的色彩空间，请使用 RGB 图像。"),
                t("guide.exportLook", "批量转换和边框副本沿用查看器的 LUT，只对照片应用滤镜。"),
                t("br.title", "批量重命名") + " · " + t("br.invalidStart", "起始编号须为 0 到 2147483647 之间的整数。"),
                t("wm.guide.preview", "「编辑水印」会预览导出的裁剪和滤镜效果。无法读取照片时显示示意图。"),
                t("wm.guide.draft", "按 ⌘Z 撤销修改。「应用」保存样式，「取消」放弃草稿。已有导出预设仍使用原来的副本。"),
                t("exp.guide.windows", "编辑水印或选择文件夹时，其他窗口仍可使用。关闭批量导出所在的窗口会停止后续导出，已完成的副本会保留在目标文件夹中。"),
            ], [.lutPanel, .exportAs, .exportPresets])
        section(
            folder + t("pro.f.sendTo", "常用文件夹"),
            [
                delivery + t("delivery.add", "添加常用文件夹…"), t("delivery.note", "一并复制配对和附属文件。"),
                t("delivery.accessHint", "只读目录仍可用于对比。无法访问的目录也能从常用文件夹中移除。"),
                photo + ShortcutAction.splitByRating.title,
                t("delivery.stopHint", "取消时会完成当前组，并保留已复制的文件。") + " · " + t("menu.reveal", "在 Finder 中显示"),
            ], [.splitByRating])
        section(
            ShortcutAction.beforeAfter.title,
            [
                delivery + ShortcutAction.beforeAfter.title, "IMG_0021.jpg ↔ IMG_0021-edited.jpg",
                t("beforeAfter.guide.partner", "仅支持静态照片。无法自动配对时，请为当前照片选择另一张。"),
                t("beforeAfter.guide.navigate", "← → 切换自动配对，↑ ↓ 缩放，Esc 返回当前组的文件夹照片。"),
                t("beforeAfter.split", "对比分割线") + " ↔   ·   " + t("beforeAfter.opacity", "修图后透明度"),
            ], [.beforeAfter])
        section(
            t("live.edit", "编辑实况照片…"),
            [
                t("menu.view", "显示") + " → " + t("live.edit", "编辑实况照片…") + " → −2 … +2 EV",
                t("guide.livePreview", "以 0.1 EV 步长预览。最新预览就绪后才能保存。"),
                t("photoLibrary.edit.leave", "要保存对这张照片的修改吗？") + " → " + [SystemPhotoLibraryEditView.saveTitle, t("photoLibrary.edit.discard", "放弃修改"), t("photoLibrary.edit.stay", "继续编辑")].joined(separator: " · "),
                file + t("live.share", "分享完整实况照片…"), t("live.disclosure", "照片和视频可能包含位置和声音。"),
            ], [.playLive])
        section(
            ShortcutAction.playVideo.title,
            [ContextHelp.transport, t("set.tab.viewing", "看图") + " → " + t("set.videosCheck", "在文件夹里显示视频")])
        if AppUpdate.enabled {
            section(AppInfo.name + " → " + t("menu.checkUpdates", "检查更新…"), [
                t("update.now", "立即更新") + " → " + t("update.restart", "退出并更新"),
                t("update.verifying", "正在验证更新…") + "  " + t("update.afterVerification", "验证后取消")
                    + " / " + t("update.quitAfterVerification", "取消更新并退出"),
                "Return → " + t("update.restart", "退出并更新") + "    Esc → " + t("update.cancel", "取消"),
                t("update.scheduled", "更新已安排，将在退出时安装。"),
                t("photoLibrary.edit.unsaved", "未保存的修改") + " → " + t("update.resolve", "前往处理")
                    + " → " + t("update.recheck", "重新检查") + " → " + t("update.restart", "退出并更新"),
            ])
        }
        if result.length == 0 {
            result.append(
                NSAttributedString(string: "0   ·   “\(query)”", attributes: [.foregroundColor: NSColor.secondaryLabelColor])
            )
        }
        text.textStorage?.setAttributedString(result)
        text.scrollToBeginningOfDocument(nil)
    }
}
