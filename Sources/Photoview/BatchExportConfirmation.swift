import AppKit

/// Keep the original controls (including the chosen folder) across validation retries.
final class BatchExportConfirmation: NSObject {
    private let host: NSWindow
    private let alert: NSAlert
    private let accessory: BatchAccessory
    private var completion: ((BatchConvert.Settings?) -> Void)?
    private weak var sheet: NSWindow?
    private weak var focus: NSResponder?

    init(_ host: NSWindow, alert: NSAlert, accessory: BatchAccessory, completion: @escaping (BatchConvert.Settings?) -> Void) {
        self.host = host
        self.alert = alert
        self.accessory = accessory
        self.completion = completion
        focus = host.firstResponder
        super.init()
        accessory.options.watermarkRow.presentation.host = host
        NotificationCenter.default.addObserver(self, selector: #selector(hostClosed), name: NSWindow.willCloseNotification, object: host)
    }

    @objc private func hostClosed() {
        accessory.options.watermarkRow.presentation.invalidate()
        if let sheet, host.sheets.contains(sheet) { host.endSheet(sheet, returnCode: .cancel) }
        finish(nil, restoreFocus: false)
    }

    private func finish(_ settings: BatchConvert.Settings?, restoreFocus: Bool = true) {
        guard let completion else { return }
        self.completion = nil
        NotificationCenter.default.removeObserver(self)
        accessory.preview.cancel()
        accessory.options.watermarkRow.presentation.invalidate()
        if restoreFocus, host.sheets.isEmpty, let focus { host.makeFirstResponder(focus) }
        completion(settings)
    }

    func show(focusPresets: Bool) {
        guard completion != nil else { return }
        guard host.isVisible, host.sheets.isEmpty else { finish(nil); return }
        sheet = alert.window
        alert.beginSheetModal(for: host) { [self] response in
            DispatchQueue.main.async { self.respond(response) }
        }
        if focusPresets {
            DispatchQueue.main.async { [weak self] in self?.accessory.focusPresetMenu() }
        }
    }

    private func respond(_ response: NSApplication.ModalResponse) {
        guard completion != nil else { return }
        guard response == .alertFirstButtonReturn, host.isVisible, host.sheets.isEmpty,
              !accessory.options.watermarkRow.presentation.busy else { finish(nil); return }
        do {
            let settings = try accessory.confirmedSettings()
            ExportOptions.saved = settings.options
            accessory.options.watermarkRow.rememberChoice()
            let prefix = accessory.mode == .convert ? "batch" : "export"
            UserDefaults.standard.set(accessory.formatIndex, forKey: "\(prefix).format")
            UserDefaults.standard.set(settings.quality, forKey: "\(prefix).quality")
            finish(settings)
        } catch {
            accessory.preview.cancel()
            let warning = NSAlert(error: error)
            sheet = warning.window
            warning.beginSheetModal(for: host) { [self] _ in
                DispatchQueue.main.async {
                    guard self.completion != nil else { return }
                    self.accessory.preview.resume()
                    self.show(focusPresets: false)
                }
            }
        }
    }
}
