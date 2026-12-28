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
        if tab.isRemote {
            guard let server = workspace.serverReview, server.tab === tab, server.connected, !server.loading else { return }
            // The live listing already supplies children. Never start local
            // folder observation for a server display URL.
            isOpen = true
            return
        }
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

    var shelf: ContactSheetFolderShelf {
        let close = { tab.folderDrawer.hide() }
        if tab.isRemote {
            guard let server = workspace.serverReview, server.tab === tab, server.connected else {
                return ContactSheetFolderShelf(parent: nil, children: [], open: { _ in }, close: close)
            }
            let path = server.path
            let children = server.folders[path] ?? []
            let parent = path.count > server.basePath.count ? Array(path.dropLast()) : nil
            return ContactSheetFolderShelf(
                parent: parent.map(ContactSheetFolderShelf.Destination.remote),
                children: children.map { .remote(path + [$0]) },
                open: { item in
                    guard case .remote(let target) = item, workspace.serverReview === server, server.tab === tab,
                          server.canNavigate, server.path == path else { return }
                    if target != parent {
                        guard let name = target.last, target == path + [name],
                              server.folders[path]?.contains(name) == true else { return }
                    }
                    close()
                    server.open(target)
                }, close: close, canOpen: server.canNavigate)
        }
        let folder = tab.lease.url
        let parent = folder.deletingLastPathComponent()
        return ContactSheetFolderShelf(
            parent: parent.path == folder.path ? nil : .local(FolderReference(path: parent.path, bookmark: nil)),
            children: tab.folderDrawer.children.map { .local($0) },
            open: { item in
                guard case .local(let reference) = item else { return }
                close()
                workspace.openContactSheetShelfFolder(reference, from: tab)
            }, close: close)
    }

    var body: some View {
        shelf
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                if tab.folderDrawer.isLoading { ProgressView().controlSize(.small).padding(.trailing, 48) }
            }
    }
}
