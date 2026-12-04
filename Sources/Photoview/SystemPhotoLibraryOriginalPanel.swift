import AppKit

@MainActor
final class LibraryOriginalPanel {
    nonisolated static var title: String { L10n.t("photoLibrary.originals.export", "导出原始资源…") }
    var access: LibraryOriginalAccess = SystemDetailsAccess()
    private var sheet: NSWindow?
    private var task: Task<Void, Never>?
    private var pendingSheet: Task<Void, Error>?
    private var confirmed: (() -> Void)?
    private(set) var item: LibraryImageItem?
    var isBusy: Bool { item != nil }

    func choose(item: LibraryImageItem, in window: NSWindow, current: @escaping () -> Bool?) {
        guard !isBusy, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = Self.title
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = L10n.t("photoLibrary.originals.folder", "选择保存位置。此照片的原始资源会存入一个新文件夹。")
        let companions = NSButton(checkboxWithTitle: L10n.t("photoLibrary.originals.companions", "包括备用照片（RAW/JPEG）和实况照片视频"), target: nil, action: nil)
        companions.state = .on
        companions.sizeToFit()
        panel.accessoryView = companions
        panel.isAccessoryViewDisclosed = true
        self.item = item
        sheet = panel
        panel.beginSheetModal(for: window) { [weak self, weak window] response in
            guard let self, self.sheet === panel else { return }
            panel.orderOut(nil)
            self.sheet = nil
            guard response == .OK, let directory = panel.url, let window else { self.cancel(); return }
            do {
                let destination = try LibraryOriginalDestination(directory)
                let includeCompanions = companions.state == .on
                self.confirmed = { [weak self] in
                    self?.start(item, destination: destination, companions: includeCompanions, window: window)
                }
                // A scope refresh temporarily has no selection. Keep the confirmed grant until the fresh snapshot arrives.
                if let valid = current() {
                    if valid { self.resumeConfirmedExport() } else { self.cancel() }
                }
            } catch {
                self.cancel()
                NSAlert(error: error).beginSheetModal(for: window)
            }
        }
    }

    func resumeConfirmedExport() {
        let start = confirmed
        confirmed = nil
        start?()
    }

    private func start(_ item: LibraryImageItem, destination: LibraryOriginalDestination, companions: Bool, window: NSWindow) {
        let progress = NSAlert()
        progress.messageText = L10n.t("photoLibrary.originals.progress", "正在导出原始资源…")
        progress.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1b}"
        // Fast local copies finish without a progress sheet. Its delayed presentation belongs to this transfer.
        pendingSheet = Task { [self] in
            try await Task.sleep(nanoseconds: 250_000_000)
            sheet = progress.window
            progress.beginSheetModal(for: window) { [weak self] _ in
                guard self?.sheet === progress.window else { return }
                self?.cancel()
            }
        }
        task = Task {
            let failure: Error?
            do {
                _ = try await LibraryOriginals.export(item: item, to: destination, companions: companions, access: access)
                failure = nil
            } catch { failure = error }
            guard !Task.isCancelled else { return }
            self.cancel()
            if let failure { NSAlert(error: failure).beginSheetModal(for: window, completionHandler: nil) }
        }
    }

    func cancel() {
        confirmed = nil
        pendingSheet?.cancel()
        pendingSheet = nil
        item = nil
        let previous = sheet
        sheet = nil
        task?.cancel()
        task = nil
        if let previous, let parent = previous.sheetParent { parent.endSheet(previous, returnCode: .cancel) }
    }
}
