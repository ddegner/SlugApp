import SwiftUI
import UniformTypeIdentifiers

struct ExternalEditorFileImporter: ViewModifier {
    @Bindable var workspace: Workspace
    let owner: ExternalEditorPickerRequest.Owner

    func body(content: Content) -> some View {
        let request = workspace.externalEditorPicker.flatMap { $0.owner == owner ? $0 : nil }
        content
            .fileImporter(isPresented: Binding(
                get: { workspace.externalEditorPicker?.owner == owner && workspace.externalEditorPicker?.isPresented == true },
                set: { presented in
                    guard let request, workspace.externalEditorPicker?.id == request.id else { return }
                    workspace.externalEditorPicker?.isPresented = presented
                }
            ), allowedContentTypes: [.applicationBundle], allowsMultipleSelection: false) { result in
                if let request { workspace.finishExternalEditorPicker(request, result: result) }
            } onCancellation: {
                if let request { workspace.cancelExternalEditorPicker(request) }
            }
            .fileDialogDefaultDirectory(request?.directory)
            .fileDialogConfirmationLabel(request?.prompt ?? "Choose Editor")
            .fileDialogMessage("Choose an external editor")
            .onDisappear {
                if let request { workspace.cancelExternalEditorPicker(request) }
            }
    }
}
