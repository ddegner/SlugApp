import FrameReviewCore
import SwiftUI

struct FolderActionPrompt: Identifiable {
    enum Kind {
        case rename(FolderScanRootIdentity)
        case trash(FolderScanRootIdentity)
        case info(FolderInfoSnapshot)
    }

    let id = UUID()
    let window: ReviewWindow
    let source: FolderLease
    let kind: Kind

    var confirmsTrash: Bool {
        if case .trash = kind { return true }
        return false
    }
}

struct FolderActionDialogs: ViewModifier {
    let workspace: Workspace
    let window: ReviewWindow

    private var prompt: FolderActionPrompt? {
        workspace.folderActionPrompt.flatMap { $0.window == window ? $0 : nil }
    }

    private var trash: FolderActionPrompt? { prompt.flatMap { $0.confirmsTrash ? $0 : nil } }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { workspace.serverFolderPrompt.flatMap { $0.window == window ? $0 : nil } },
                set: { if $0 == nil, workspace.serverFolderPrompt?.window == window { workspace.serverFolderPrompt = nil } }
            )) { prompt in
                ServerFolderPromptSheet(prompt: prompt)
                    .presentationSizing(.fitted)
                    .modifier(ReviewWindowSurface())
            }
            .sheet(item: Binding(
                get: { prompt.flatMap { $0.confirmsTrash ? nil : $0 } },
                set: { if $0 == nil, prompt?.confirmsTrash == false { workspace.folderActionPrompt = nil } }
            )) { request in
                Group {
                    switch request.kind {
                    case .rename:
                        FolderRenameSheet(name: request.source.url.lastPathComponent) {
                            workspace.confirmFolderRename(request, name: $0)
                        }
                    case .info(let values):
                        FolderInfoSheet(lease: request.source, values: values)
                    case .trash:
                        EmptyView()
                    }
                }
                .presentationSizing(.fitted)
                .modifier(ReviewWindowSurface())
            }
            .alert(trash.map { "Move “\($0.source.url.lastPathComponent)” to the Trash?" } ?? "Move Folder to Trash?",
                   isPresented: Binding(get: { trash != nil }, set: { if !$0, trash != nil { workspace.folderActionPrompt = nil } }),
                   presenting: trash) { request in
                Button("Move to Trash", role: .destructive) { workspace.confirmFolderTrash(request) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("\(AppMetadata.displayName) can’t undo this move on this volume.")
            }
    }
}

struct FolderRenameSheet: View {
    @State var name: String
    let rename: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Folder").font(.headline)
            TextField("Folder name", text: $name)
                .labelsHidden()
                .focused($nameFocused)
                .accessibilityIdentifier("folderRenameName")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") { rename(name) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .defaultFocus($nameFocused, true)
    }
}
