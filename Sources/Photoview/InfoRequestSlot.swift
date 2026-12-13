/// Each read has its own identity, even when reopening Info on the same photo.
@MainActor
final class InfoRequestSlot {
    final class Ticket {}
    private(set) var current: Ticket?

    func begin() -> Ticket {
        let ticket = Ticket()
        current = ticket
        return ticket
    }

    func invalidate() { current = nil }

    func finish(_ ticket: Ticket) -> Bool {
        guard current === ticket else { return false }
        current = nil
        return true
    }
}
