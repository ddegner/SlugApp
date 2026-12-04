import Foundation

/// Sidebar streams beyond this budget poll instead of retaining another directory descriptor.
@MainActor
final class FolderObservationBudget {
    let maximum: Int
    private var tickets: Set<UUID> = []

    init(maximum: Int = 32) { self.maximum = max(0, maximum) }

    var activeCount: Int { tickets.count }

    func acquire() -> UUID? {
        guard tickets.count < maximum else { return nil }
        let ticket = UUID()
        tickets.insert(ticket)
        return ticket
    }

    func release(_ ticket: UUID) { tickets.remove(ticket) }
}
