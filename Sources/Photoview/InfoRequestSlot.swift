import Foundation

/// One in-flight metadata request for an information panel.
///
/// Both viewers show details for the current photo in a shared panel. The folder viewer reads
/// ImageIO on a GCD queue, the Photos viewer cancels a PhotoKit task. What they share is the rule
/// that only the request for the current identity may fill the panel, and that hiding the panel,
/// changing the photo or a refresh ends the request. The slot holds that rule without any UI.
@MainActor
final class InfoRequestSlot<Key: Equatable> {
    struct Ticket {
        fileprivate let serial: Int
        let key: Key
    }

    private(set) var current: Ticket?

    /// Starts the request for `key`. Any earlier request is no longer accepted.
    func begin(_ key: Key) -> Ticket {
        let ticket = Ticket(serial: (current?.serial ?? 0) + 1, key: key)
        current = ticket
        return ticket
    }

    /// Ends the current request without starting another one.
    func invalidate() { current = nil }

    /// True when `ticket` is still the current request for `key`.
    func accepts(_ ticket: Ticket, for key: Key) -> Bool {
        current?.serial == ticket.serial && current?.key == key && key == ticket.key
    }

    /// Ends the current request once it has delivered. Late or duplicate completions are refused.
    @discardableResult
    func finish(_ ticket: Ticket) -> Bool {
        guard accepts(ticket, for: ticket.key) else { return false }
        current = nil
        return true
    }
}
