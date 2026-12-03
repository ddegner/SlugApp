import Foundation
import FrameReviewCore
import Observation
import SwiftUI

@MainActor @Observable
final class ContactSheetFolderDrawer {
    private(set) var isOpen = false
    private(set) var children: [FolderReference] = []
    private(set) var isLoading = false
    @ObservationIgnored private var listing: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func show(in tab: ReviewTab, workspace: Workspace) {
        guard !isOpen else { return }
        isOpen = true
        isLoading = true
        let token = UUID()
        generation = token
        let lease = tab.lease
        listing = Task { [weak self, weak tab, weak workspace] in
            guard let workspace else { return }
            do {
                for try await children in workspace.openFolderChildrenUpdates(lease) {
                    guard let self, !Task.isCancelled, generation == token, tab?.lease === lease else { return }
                    if self.children != children { self.children = children }
                    isLoading = false
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, generation == token else { return }
                isLoading = false
                workspace.notice = error.localizedDescription
            }
        }
    }

    func hide() {
        generation = UUID()
        listing?.cancel()
        listing = nil
        isOpen = false
        isLoading = false
    }

    isolated deinit { listing?.cancel() }
}

struct ContactSheetFolderDrawerView: View {
    let workspace: Workspace
    let tab: ReviewTab

    var body: some View {
        let folder = tab.lease.url
        let parent = folder.deletingLastPathComponent()
        ContactSheetFolderShelf(
            style: .cards,
            parent: parent.path == folder.path ? nil : FolderReference(path: parent.path, bookmark: nil),
            children: tab.folderDrawer.children,
            open: { reference in
                tab.folderDrawer.hide()
                workspace.openContactSheetShelfFolder(reference, from: tab)
            }, close: { tab.folderDrawer.hide() })
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                if tab.folderDrawer.isLoading { ProgressView().controlSize(.small).padding(.trailing, 48) }
            }
    }
}
