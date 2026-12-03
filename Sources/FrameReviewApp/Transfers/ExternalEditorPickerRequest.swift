import Foundation

@MainActor
struct ExternalEditorPickerRequest: Identifiable {
    enum Owner: Equatable {
        case settings
        case review(ReviewWindow)
    }

    let id = UUID()
    let owner: Owner
    let prompt: String
    let directory: URL
    let onChoice: (@MainActor (URL) -> Void)?
    var isPresented = true
}
