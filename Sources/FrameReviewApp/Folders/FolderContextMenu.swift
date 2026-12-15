import FrameReviewCore
import SwiftUI

struct FolderContextMenu: View {
    let workspace: Workspace
    let window: ReviewWindow
    let location: FolderBrowserLocation
    let open: (() -> Void)?
    var unavailable = false

    private var canOpen: Bool { !workspace.hasReviewModal && !workspace.isQuitting }
    private var canChange: Bool {
        let parts = location.reference.url.pathComponents
        let isVolumeRoot = parts.count <= 3 && parts.dropFirst().first == "Volumes"
        return workspace.canAcceptFolderTransfer && !unavailable && parts.count > 1 && !isVolumeRoot
    }

    private var canWriteAPFS: Bool {
        workspace.tabs.first { $0.lease.url.path == location.reference.path }?.canWrite != false
    }

    var body: some View {
        if let open {
            Button("Open in \(AppMetadata.displayName)", action: open)
                .disabled(!canOpen)
        }
        Button("Open in Finder") {
            workspace.openFolderInFinder(location.reference, within: location.authorization ?? location.reference)
        }
        .disabled(!canOpen || unavailable)
        Divider()
        Button("Move to Trash", systemImage: "trash") { mutate(.trash) }
            .labelStyle(.titleAndIcon)
            .disabled(!canChange)
        Divider()
        Button("Get Info") { workspace.showFolderInfo(location, in: window) }
            .disabled(!canOpen || unavailable)
        Button("Rename") { mutate(.rename) }
            .disabled(!canChange || !canWriteAPFS)
        Button("Duplicate") { mutate(.duplicate) }
            .disabled(!canChange || !canWriteAPFS)
    }

    private func mutate(_ mutation: FolderMutation) {
        workspace.requestFolderMutation(mutation, at: location, in: window)
    }
}
