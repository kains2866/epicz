import AppKit

/// Owns the mounted edit draft. Adoption and mounting are separate steps so the viewer can finish
/// its pre-mount work while the browse controls already read the current draft.
@MainActor
final class LibraryEditHost {
    private let browser: NSView
    private(set) var current: SystemPhotoLibraryEditView?
    var isEditing: Bool { current != nil }

    init(browser: NSView) {
        self.browser = browser
    }

    func adopt(_ draft: SystemPhotoLibraryEditView) {
        current = draft
    }

    func mount(in container: NSView, above bottomAnchor: NSLayoutYAxisAnchor) {
        guard let draft = current else { return }
        browser.isHidden = true
        draft.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(draft)
        NSLayoutConstraint.activate([
            draft.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            draft.bottomAnchor.constraint(equalTo: bottomAnchor),
            draft.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            draft.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }

    func dismiss() {
        guard let draft = current else { return }
        current = nil
        draft.stop()
        draft.removeFromSuperview()
        browser.isHidden = false
    }
}
