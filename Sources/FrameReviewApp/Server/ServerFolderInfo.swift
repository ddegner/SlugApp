import Foundation
import FrameReviewCore

/// A folder can be inspected without visiting it or changing the review.
@MainActor
final class ServerFolderInfo {
    private weak var server: ServerReview?
    private let lease: FolderLease
    private let generation: UUID
    let path: [String]
    let title: String
    let writable: Bool

    init(_ server: ServerReview, path: [String]) {
        self.server = server
        lease = server.tab.lease
        generation = server.generation
        self.path = path
        title = path.last ?? server.shareName
        writable = server.writable
    }

    func read(update: (RemoteFolderInfo) -> Void) async throws {
        guard let server else { throw RemoteError("Reconnect to the server.") }
        var next: UUID?
        do {
            repeat {
                try Task.checkCancellation()
                guard server.connected, server.workspace?.serverReview === server, server.generation == generation,
                      server.tab.lease === lease, path.starts(with: server.basePath) else {
                    throw RemoteError("Reopen Get Info from the original server folder.")
                }
                guard case .folderInfo(let info) = try await server.client.command(.folderInfo(path: path, next: next)) else {
                    throw RemoteError("Couldn’t read the folder information.")
                }
                next = info.next
                try Task.checkCancellation()
                guard server.generation == generation, server.workspace?.serverReview === server,
                      server.tab.lease === lease, server.connected else { throw RemoteError("Reconnect to the server.") }
                update(info)
                if next != nil { await Task.yield() }
            } while next != nil
        } catch {
            if let next {
                // The sheet may already be gone. End this scan only, even if
                // the photographer has started another Get Info meanwhile.
                let client = server.client
                await Task { [path] in
                    _ = try? await client.command(.folderInfo(path: path, next: next, stop: true))
                }.value
            }
            throw error
        }
    }
}

extension ServerReview {
    private func canInspectFolder(_ target: [String]) -> Bool {
        guard supportsFolderInfo, connected, !loading, target.starts(with: basePath),
              let workspace, workspace.serverReview === self, !workspace.hasReviewModal, !workspace.isQuitting else { return false }
        if path.starts(with: target) { return true }
        guard let name = target.last else { return false }
        return folders[Array(target.dropLast())]?.contains(name) == true
    }

    func infoAction(for target: [String], in window: ReviewWindow) -> ReviewCommandAction {
        let reason = supportsFolderInfo ? "Choose a connected server folder." : "Update Slug Server to get folder info."
        let token = generation
        return .init(isEnabled: canInspectFolder(target), reason: reason) { [weak self] in
            guard let self, generation == token, canInspectFolder(target) else { return }
            let info = ServerFolderInfo(self, path: target)
            let url = target.dropFirst(basePath.count).reduce(ServerFolder.displayRoot) {
                $0.appendingPathComponent($1, isDirectory: true)
            }
            workspace?.folderActionPrompt = FolderActionPrompt(window: window, source: FolderLease(url),
                                                               kind: .info(FolderInfoSnapshot(remote: info)))
        }
    }
}
