import AppKit

@MainActor
final class LibraryMembershipCommands {
    typealias Presenter = (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> (() -> Void)

    let provider: SystemPhotoLibraryMembership?
    private var pending: Operation?
    private var sheetID: UUID?
    private var dismissSheet: (() -> Void)?
    private(set) var reversal: LibraryMembershipReversal?
    var isBusy: Bool { pending != nil }
    var didCommit: ((LibraryMembershipPlan, NSWindow) -> Void)?
    var canPresent: (NSWindow) -> Bool = { _ in false }
    var present: Presenter = { alert, window, finish in
        let sheet = alert.window
        alert.beginSheetModal(for: window, completionHandler: finish)
        return { [weak window, weak sheet] in
            if let sheet, let window, window.attachedSheet === sheet {
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
        }
    }

    init(provider: SystemPhotoLibraryMembership?) { self.provider = provider }

    func invalidate() { pending?.cancel() }

    func stop() {
        invalidate()
        pending = nil
        reversal = nil
        sheetID = nil
        dismissSheet?()
        dismissSheet = nil
    }

    func chooseTarget(from albums: [LibraryAlbum], sourceAlbumID: String?, selection: [LibraryImageItem], in window: NSWindow) {
        guard let provider, !isBusy, !albums.isEmpty, !selection.isEmpty else { return }
        let command = BlockOperation()
        pending = command
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        popup.setAccessibilityLabel(L10n.t("membership.choose", "选择相簿"))
        for (index, album) in albums.enumerated() {
            let item = NSMenuItem(title: album.displayTitle, action: nil, keyEquivalent: "")
            item.tag = index
            popup.menu?.addItem(item)
        }
        popup.selectItem(at: 0)
        let alert = NSAlert()
        alert.messageText = L10n.t("membership.choose", "选择相簿")
        alert.accessoryView = popup
        alert.addButton(withTitle: L10n.t("membership.next", "继续"))
        addCancel(to: alert)
        show(alert, command: command, in: window) { [weak self, weak window] response in
            guard let self, let window else { return }
            guard response == .alertFirstButtonReturn, let index = popup.selectedItem?.tag else { self.pending = nil; return }
            guard !command.isCancelled else { self.reject(.stale, command: command, in: window); return }
            let intent = LibraryMembershipIntent(action: .add, target: albums[index], sourceAlbumID: sourceAlbumID,
                                                 selection: selection)
            self.prepare(intent, reversing: nil, provider: provider, command: command, in: window)
        }
    }

    func start(_ intent: LibraryMembershipIntent, reversing: LibraryMembershipReversal? = nil, in window: NSWindow) {
        guard let provider, !isBusy else { return }
        let command = BlockOperation()
        pending = command
        prepare(intent, reversing: reversing, provider: provider, command: command, in: window)
    }

    private func prepare(_ intent: LibraryMembershipIntent, reversing: LibraryMembershipReversal?,
                         provider: SystemPhotoLibraryMembership, command: Operation, in window: NSWindow) {
        provider.prepare(intent, reversing: reversing) { [weak self, weak window] result in
            guard let self, let window, self.pending === command else { return }
            guard !command.isCancelled else { self.pending = nil; return }
            switch result {
            case .success(let plan): self.confirm(plan, provider: provider, command: command, in: window)
            case .failure(let error): self.handle(error, reversing: reversing != nil, command: command, in: window)
            }
        }
    }

    private func confirm(_ plan: LibraryMembershipPlan, provider: SystemPhotoLibraryMembership, command: Operation, in window: NSWindow) {
        let intent = plan.intent
        let alert = NSAlert()
        alert.messageText = LibraryMembershipText.title(for: intent.action)
        let scope = plan.reversing != nil
            ? L10n.t("membership.previous", "上一次相簿成员变更")
            : L10n.f("membership.selection", "已选照片（%d 张）", intent.selection.count)
        let title = intent.target.displayTitle
        let change = intent.action == .add
            ? L10n.f("membership.confirmAdd", "将 %1$d 张照片添加到“%2$@”。", plan.delta.count, title)
            : L10n.f("membership.confirmRemove", "从“%2$@”移除 %1$d 张照片。照片仍会保留在图库中。", plan.delta.count, title)
        alert.informativeText = [scope, change].joined(separator: "\n\n")
        alert.addButton(withTitle: intent.action == .add ? L10n.t("membership.applyAdd", "添加") : L10n.t("membership.applyRemove", "移除"))
        alert.buttons.first?.keyEquivalent = ""
        addCancel(to: alert)
        show(alert, command: command, in: window) { [weak self, weak window] response in
            guard let self, let window else { return }
            guard response == .alertFirstButtonReturn else { self.pending = nil; return }
            guard !command.isCancelled else { self.reject(.stale, command: command, in: window); return }
            provider.commit(plan, whileCurrent: { !command.isCancelled }) { [weak self, weak window] result in
                guard let self, self.pending === command else { return }
                switch result {
                case .success(let reversal):
                    self.reversal = reversal
                    self.pending = nil
                    if !command.isCancelled, let window { self.didCommit?(plan, window) }
                case .failure(let error):
                    if !command.isCancelled, let window {
                        self.handle(error, reversing: plan.reversing != nil, command: command, in: window)
                    } else {
                        self.pending = nil
                    }
                }
            }
        }
    }

    private func show(_ alert: NSAlert, command: Operation, in window: NSWindow,
                      completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard pending === command else { return }
        guard canPresent(window) else {
            pending = nil; return
        }
        let id = UUID()
        sheetID = id
        let dismiss = present(alert, window) { [weak self] response in
            guard let self, self.pending === command, self.sheetID == id else { return }
            self.sheetID = nil
            self.dismissSheet = nil
            completion(response)
        }
        if sheetID == id { dismissSheet = dismiss }
    }

    private func addCancel(to alert: NSAlert) {
        alert.addButton(withTitle: L10n.t("alert.cancel", "取消")).keyEquivalent = "\u{1b}"
    }

    private func handle(_ error: Error, reversing: Bool, command: Operation, in window: NSWindow) {
        let failure = error as? LibraryMembershipError ?? .transaction
        if reversing && failure == .stale { reversal = nil }
        reject(failure, command: command, in: window)
    }

    private func reject(_ error: LibraryMembershipError, command: Operation, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = LibraryMembershipText.message(for: error)
        alert.addButton(withTitle: L10n.t("bc.ok", "确定"))
        show(alert, command: command, in: window) { [weak self] _ in self?.pending = nil }
    }
}

enum LibraryMembershipText {
    static func receipt(for plan: LibraryMembershipPlan) -> String {
        let title = plan.intent.target.displayTitle
        return plan.intent.action == .add
            ? L10n.f("membership.added", "已将 %1$d 张照片添加到“%2$@”", plan.delta.count, title)
            : L10n.f("membership.removed", "已从“%2$@”移除 %1$d 张照片，图库仍保留原片", plan.delta.count, title)
    }

    static func title(for action: LibraryMembershipAction) -> String {
        switch action {
        case .add: return L10n.t("membership.add", "添加到相簿…")
        case .remove: return L10n.t("membership.remove", "从相簿移除…")
        }
    }

    static var reverse: String { L10n.t("membership.reverse", "撤销上一次相簿变更…") }

    static func message(for error: LibraryMembershipError) -> String {
        switch error {
        case .permission: return L10n.t("membership.permission", "更改相簿需要完整的照片图库访问权限。")
        case .unavailable: return L10n.t("membership.unavailable", "此相簿已不可用，或不允许此操作。")
        case .stale: return L10n.t("membership.stale", "照片选区或相簿已更改，请重试。")
        case .unchanged: return L10n.t("membership.unchanged", "所选照片无需更改其相簿归属。")
        case .transaction: return L10n.t("membership.error", "无法更改相簿成员。")
        }
    }
}
