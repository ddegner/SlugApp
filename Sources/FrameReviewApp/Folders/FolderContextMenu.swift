import FrameReviewCore
import SwiftUI

struct FolderContextMenu: View {
    let workspace: Workspace
    let window: ReviewWindow
    let location: FolderBrowserLocation
    let open: (() -> Void)?
    var unavailable = false

    private var canOpen: Bool { !workspace.hasReviewModal && !workspace.isQuitting }

    var body: some View {
        if let open {
            Button("Open in \(AppMetadata.displayName)", action: open)
                .disabled(!canOpen)
        }
        item(.openFolderInFinder, "Open in Finder")
        Divider()
        item(.trashFolder, "Move to Trash", symbol: "trash")
        Divider()
        item(.folderInfo, "Get Info")
        item(.renameFolder, "Rename")
        item(.duplicateFolder, "Duplicate")
    }

    private func item(_ kind: ShortcutCommand, _ title: String? = nil, symbol: String? = nil) -> some View {
        let label = title ?? kind.title
        let command = workspace.folderAction(kind, url: location.reference.url, in: window,
                                             unavailable: unavailable) { location }
        return Button(action: command.perform) {
            if let symbol { Label(label, systemImage: symbol).labelStyle(.titleAndIcon) }
            else { Text(label) }
        }
        .disabled(!command.isEnabled)
        .help(command.disabledReason ?? workspace.shortcutHelp(kind.title, for: kind))
    }
}
