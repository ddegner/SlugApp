import SwiftUI

/// Focus and key routing stay in the same SwiftUI graph as the panes inside the file-drop host.
struct PreviewFocusScope<Content: View>: View {
    let workspace: Workspace
    let session: PreviewSession
    let commands: ReviewWindowCommandContext
    let foldersHaveFocus: Bool
    let position: FilmstripPosition
    @ViewBuilder let content: (FocusState<PreviewFocus?>.Binding) -> Content
    @FocusState private var focus: PreviewFocus?

    var body: some View {
        content($focus)
            .background {
                ReviewWindowKeyMonitor(workspace: workspace)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onKeyPress(phases: [.down, .repeat]) { key in
                guard !(session.panes.visible.contains(.folders) && foldersHaveFocus) else { return .ignored }
                return commands.handle(key, workspace: workspace, filmstrip: focus == .filmstrip)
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
            .onChange(of: session.panes.visible) { old, visible in
                guard let window = workspace.previewWindow else { return }
                let owner = workspace.focusCoordinator(for: .preview).actualTarget(in: window)
                let mustMove: Bool = switch owner {
                case .filmstrip: !visible.contains(position == .left ? .filmstripLeft : .filmstripBottom)
                case .metadata: old.contains(.details) && !visible.contains(.details)
                case .folders: !visible.contains(.folders)
                default: false
                }
                if mustMove {
                    window.makeFirstResponder(nil)
                    focus = .canvas
                }
            }
    }
}
