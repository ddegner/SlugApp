import Foundation

struct EditorialDiscardRequest: Identifiable {
    let id = UUID()
    let tabID: UUID
    let window: ReviewWindow
}
