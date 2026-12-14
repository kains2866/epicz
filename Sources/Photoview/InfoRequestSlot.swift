/// Metadata reads have distinct identities, even when returning to the same photo.
@MainActor
final class InfoRequestSlot {
    final class Ticket {}
    private var current: Ticket?
    private var cancel: (() -> Void)?
    var isPending: Bool { current != nil }

    func begin() -> Ticket {
        invalidate()
        let ticket = Ticket()
        current = ticket
        return ticket
    }

    /// A provider can reply synchronously before returning its cancellation closure.
    func onCancel(_ action: @escaping () -> Void, for ticket: Ticket) {
        if current === ticket { cancel = action }
    }

    func invalidate() {
        let pending = cancel
        current = nil
        cancel = nil
        pending?()
    }

    func finish(_ ticket: Ticket) -> Bool {
        guard current === ticket else { return false }
        current = nil
        cancel = nil
        return true
    }
}
