import SwiftUI

/// Return belongs to Apply only while this decision is on screen.
struct MetadataDeparturePrompt: ViewModifier {
    let workspace: Workspace
    let role: ReviewWindow
    @State private var response: (SelectionMetadataDeparture, SelectionMetadataDeparture.Decision)?

    func body(content: Content) -> some View {
        let request = workspace.selectionMetadataState.departure
        let showing = request?.window == role && response == nil
        // SwiftUI adds Cancel to an alert with a destructive action. A sheet lets
        // Discard keep that role without making Escape a destructive shortcut.
        return content.sheet(isPresented: .constant(showing), onDismiss: finish) {
            if let request, request.window == role {
                decision(for: request)
                    .presentationSizing(.fitted)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)
            .receive(on: DispatchQueue.main)) { _ in finish() }
    }

    // The requested action may itself close the window or present another sheet.
    private func finish() {
        // SwiftUI can call onDismiss before AppKit detaches the sheet.
        guard let (request, decision) = response,
              workspace.windowRouter.window(for: role)?.attachedSheet == nil else { return }
        response = nil
        workspace.resolveSelectionMetadataDeparture(request, decision: decision)
    }

    private func decision(for request: SelectionMetadataDeparture) -> some View {
        let apply = workspace.departureApplyAction(request)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Apply metadata changes?").font(.headline)
            if !apply.isEnabled {
                Text(verbatim: apply.disabledReason ?? "The changes can’t be applied yet.")
                Text("Press Escape to return to the edit.").foregroundStyle(.secondary)
            } else if case .paste(let paste) = request.edit {
                Text("Only checked fields will be written to \(paste.capture.filename).")
            } else {
                Text("Only checked fields will be written to the selected photos.")
            }
            HStack {
                Button("Discard", role: .destructive) {
                    response = (request, .discard)
                }
                Spacer()
                Button(request.applyTitle) {
                    response = (request, .save)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!apply.isEnabled)
            }
            .padding(.top, 8)
        }
        .frame(width: 320, alignment: .leading)
        .padding(20)
        .interactiveDismissDisabled()
        .onExitCommand {
            if !apply.isEnabled { response = (request, .cancel) }
        }
    }
}
