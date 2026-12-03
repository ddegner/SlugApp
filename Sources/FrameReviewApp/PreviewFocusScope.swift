import SwiftUI

/// Focus and key routing stay in the same SwiftUI graph as the panes inside the file-drop host.
struct PreviewFocusScope<Content: View>: View {
    let workspace: Workspace
    let session: PreviewSession
    let commands: PreviewCommandContext
    let foldersHaveFocus: Bool
    let position: FilmstripPosition
    @ViewBuilder let content: (FocusState<PreviewFocus?>.Binding) -> Content
    @FocusState private var focus: PreviewFocus?

    var body: some View {
        content($focus)
            .onKeyPress(phases: [.down, .repeat]) { key in
                guard !(session.panes.visible.contains(.folders) && foldersHaveFocus) else { return .ignored }
                return commands.handle(key, workspace: workspace, filmstrip: focus == .filmstrip)
            }
            .task(id: ObjectIdentifier(session)) {
                await Task.yield()
                if !Task.isCancelled { focus = session.focus }
            }
            .onChange(of: session.focusRequest) { _, _ in focus = session.focus }
            .onChange(of: focus) { _, value in if let value { session.focus = value } }
            .onChange(of: session.panes.visible) { old, visible in
                if focus == .filmstrip && !visible.contains(position == .left ? .filmstripLeft : .filmstripBottom)
                    || old.contains(.details) && !visible.contains(.details)
                    || foldersHaveFocus && !visible.contains(.folders)
                {
                    focus = .canvas
                }
            }
    }
}
