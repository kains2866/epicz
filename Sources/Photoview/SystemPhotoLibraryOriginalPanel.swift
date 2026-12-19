import AppKit

@MainActor
final class LibraryOriginalPanel {
    nonisolated static var title: String { L10n.t("photoLibrary.originals.export", "导出原始资源…") }
    var access: LibraryOriginalAccess = SystemDetailsAccess()
    private var sheet: NSWindow?
    private var task: Task<Void, Never>?
    private var pendingSheet: Task<Void, Error>?
    private var confirmed: (() -> Void)?
    private var transferID: UUID?
    private var afterProgress: (() -> Void)?
    var onError: ((String) -> Void)?
    var waitForProgress: () async throws -> Void = { try await Task.sleep(nanoseconds: 250_000_000) }
    private(set) var item: LibraryImageItem?
    var isBusy: Bool { item != nil }

    func choose(item: LibraryImageItem, in window: NSWindow, current: @escaping () -> Bool?) {
        guard !isBusy, window.isVisible, window.attachedSheet == nil else { return }
        let owner = window.contentViewController
        let isCurrent = { [weak window, weak owner] () -> Bool in
            guard let window, window.isVisible, window.contentViewController === owner else { return false }
            return current() == true
        }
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
                self.confirmed = { [weak self, weak window] in
                    guard let self, let window, isCurrent() else { self?.cancel(); return }
                    self.start(item, destination: destination, companions: includeCompanions, window: window, isCurrent: isCurrent)
                }
                // A scope refresh temporarily has no selection. Keep the confirmed grant until the fresh snapshot arrives.
                if let valid = current() {
                    if valid { self.resumeConfirmedExport() } else { self.cancel() }
                }
            } catch {
                let id = UUID()
                self.transferID = id
                self.report(error, id: id, window: window, isCurrent: isCurrent)
            }
        }
    }

    func resumeConfirmedExport() {
        let start = confirmed
        confirmed = nil
        start?()
    }

    func start(_ item: LibraryImageItem, destination: LibraryOriginalDestination, companions: Bool,
               window: NSWindow, isCurrent: @escaping () -> Bool) {
        guard transferID == nil, sheet == nil, self.item == nil || self.item == item, isCurrent() else { return }
        self.item = item
        let id = UUID()
        transferID = id
        let progress = NSAlert()
        progress.messageText = L10n.t("photoLibrary.originals.progress", "正在导出原始资源…")
        progress.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1b}"
        // Fast local copies finish without a progress sheet. Its delayed presentation belongs to this transfer.
        pendingSheet = Task { [weak self, weak window, waitForProgress] in
            try await waitForProgress()
            guard !Task.isCancelled, let self, transferID == id, self.item == item,
                  let window, isCurrent(), window.attachedSheet == nil, window.sheets.isEmpty else { return }
            sheet = progress.window
            progress.beginSheetModal(for: window) { [weak self] _ in
                guard let self, transferID == id, sheet === progress.window else { return }
                sheet = nil
                if let finish = afterProgress {
                    afterProgress = nil
                    finish()
                } else { cancel() }
            }
        }
        SystemPhotoLibraryEditing.writes.enter()
        task = Task { [weak self, weak window, access] in
            defer { SystemPhotoLibraryEditing.writes.leave() }
            let failure: Error?
            do {
                _ = try await LibraryOriginals.export(item: item, to: destination, companions: companions, access: access)
                failure = nil
            } catch { failure = error }
            guard !Task.isCancelled, let self, transferID == id, self.item == item else { return }
            guard let failure, !(failure is CancellationError), let window else { cancel(); return }
            pendingSheet?.cancel()
            if let sheet, sheet.sheetParent === window {
                afterProgress = { [weak self, weak window] in
                    guard let window else { self?.cancel(); return }
                    self?.report(failure, id: id, window: window, isCurrent: isCurrent)
                }
                window.endSheet(sheet, returnCode: .cancel)
            } else {
                report(failure, id: id, window: window, isCurrent: isCurrent)
            }
        }
    }

    private func report(_ error: Error, id: UUID, window: NSWindow, isCurrent: @escaping () -> Bool) {
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, transferID == id else { return }
            cancel()
            guard let window, isCurrent() else { return }
            if window.attachedSheet == nil, window.sheets.isEmpty {
                NSAlert(error: error).beginSheetModal(for: window)
            } else { onError?(error.localizedDescription) }
        }
    }

    func cancel() {
        transferID = nil
        afterProgress = nil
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
