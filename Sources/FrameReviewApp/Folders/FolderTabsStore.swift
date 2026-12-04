import Foundation
import Observation

/// Cached folder review contexts. Sidebar locations and browser history have separate owners.
@MainActor @Observable
final class FolderTabsStore {
    private(set) var tabs: [ReviewTab] = []
    private(set) var activeID: UUID?
    @ObservationIgnored var activeChanged: ((UUID?) -> Void)?

    func append(_ tab: ReviewTab) {
        guard !tabs.contains(where: { $0.id == tab.id }) else { return }
        tabs.append(tab)
    }

    func activate(_ id: UUID?) {
        guard id != activeID else { return }
        let previous = activeID
        activeID = id
        activeChanged?(previous)
    }

    @discardableResult func remove(at index: Int) -> ReviewTab { tabs.remove(at: index) }

    func move(_ ids: [UUID], before target: UUID?) {
        _ = tabs.moveSidebarItems(ids, before: target, by: \.id)
    }
}
