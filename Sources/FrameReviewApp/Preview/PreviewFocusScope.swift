import SwiftUI

/// Focus and key routing stay in the same SwiftUI graph as the panes inside the file-drop host.
struct PreviewFocusScope<Content: View>: View {
    let workspace: Workspace
    let session: PreviewSession
    @ViewBuilder let content: (FocusState<PreviewFocus?>.Binding) -> Content
    @FocusState private var focus: PreviewFocus?

    var body: some View {
        content($focus)
            .background {
                ReviewWindowKeyMonitor(workspace: workspace)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .task(id: ObjectIdentifier(session)) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                // Opening the highlighted folder replaces the session while the outline owns focus.
                if let window = workspace.previewWindow,
                   workspace.windowRouter.previewFocus.actualTarget(in: window) == .folders { return }
                focus = session.focus
            }
            .onChange(of: session.focusRequest) { _, _ in focus = session.focus }
            .onChange(of: focus) { _, value in
                if let value {
                    session.focus = value
                    workspace.focusCoordinator(for: .preview).record(value == .canvas ? .canvas : .filmstrip)
                }
            }
    }
}
