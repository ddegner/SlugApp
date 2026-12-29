import Foundation
import FrameReviewCore

/// A slug URL is a display path shared by many accounts. Bind a proposed
/// drop to the session, shortcut, tab and generation that displayed it.
@MainActor
struct ServerDropTarget {
    let server: ServerReview
    let path: [String]
    private let generation: UUID
    private let tabID: UUID

    init?(_ url: URL, in workspace: Workspace) {
        let root = ServerFolder.displayRoot
        guard let server = workspace.serverReview, url.scheme == root.scheme, url.host == root.host,
              url.pathComponents.starts(with: root.pathComponents) else { return nil }
        self.server = server
        generation = server.generation
        tabID = server.tab.id
        path = server.sharedPath(for: url)
        guard current else { return nil }
    }

    var current: Bool {
        guard server.generation == generation, server.tab.id == tabID,
              let workspace = server.workspace, workspace.serverReview === server, !workspace.hasReviewModal,
              server.hasSession, server.canEdit, server.canStartCommand else { return false }
        return path.allSatisfy(SlugWire.isLeaf) && server.hasListedFolder(path)
    }

    /// Avoid downloading our own file promises just to upload them again.
    func copy(_ selection: PhotoFileSelection) -> Bool {
        let captures = selection.captures
        guard current, server.tab.lease === selection.lease, server.fileProblem(captures, for: .copy) == nil else { return false }
        let keys = captures.map(\.id)
        let sameParent = keys.allSatisfy { key in
            guard let row = server.rows[key] else { return false }
            return server.path + row.relativeFolder == path
        }
        let request: ServerFileRequest = sameParent ? .duplicate : .dropCopy(path)
        server.message = nil
        return server.enqueue(.files(request), keys: keys) != nil
    }

    /// The file receiver owns the source grants until publication. Reserve
    /// the server position before a provider can suspend or the view changes.
    func reserveUpload(_ id: UUID) -> (files: AsyncStream<RemoteUpload>.Continuation, task: Task<Void, Never>)? {
        let (delivery, files) = AsyncStream<RemoteUpload>.makeStream()
        guard current, let task = server.enqueue(.files(.upload(path, delivery)), keys: [], job: id)
        else { return nil }
        // A delayed file provider must not hold up the next server job
        // after Stop. The receiver still owns cleanup of its staged files.
        server.commands.last?.stopReceiving = { [weak workspace = server.workspace] in
            files.finish()
            workspace?.transferWorkflow.fileJobs.first { $0.status.id == id }?.task.cancel()
        }
        server.message = nil
        return (files, task)
    }
}

extension ServerCommand {
    /// Stop before publication if the Mac can no longer read the accepted
    /// file. A transport failure goes through the usual job receipt lookup.
    func sendUpload(_ source: RemoteUpload, progress: RemoteCopyProgress, client: any ServerSession) async throws -> RemoteReply {
        while !stopping {
            let block: RemoteCommand?
            do { block = try await source.next(progress) }
            catch {
                let reply = try await client.command(.continueCopy(progress: progress, stop: true))
                guard case .result(var result) = reply, result.job == progress.job else {
                    throw RemoteError("Check the upload status on reconnect.")
                }
                result.stopped = false
                result.failures.append(error.localizedDescription)
                return .result(result)
            }
            guard !stopping, let block else { break }
            let reply = try await client.command(block)
            if case .result = reply { return reply }
            guard case .ok = reply else { throw RemoteError("Check the upload status on reconnect.") }
        }
        return try await client.command(.continueCopy(progress: progress, stop: stopping))
    }
}
