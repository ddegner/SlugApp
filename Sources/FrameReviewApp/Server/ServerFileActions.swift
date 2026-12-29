import Foundation
import FrameReviewCore

extension RemoteFileJobKind {
    var title: String {
        switch self {
        case .copy: "Copy on Server"
        case .upload: "Upload Files"
        case .duplicate: ShortcutCommand.duplicatePhotos.title
        case .rename: "Rename Photos"
        case .trash: "Move to Server Trash"
        case .restore: "Restore from Server Trash"
        case .folderDuplicate: FolderMutation.duplicate.title
        case .folderRename: FolderMutation.rename.title
        case .folderMove: "Move Folder"
        case .folderTrash: "Move Folder to Server Trash"
        case .folderRestore: "Restore Folder from Server Trash"
        }
    }

    func title(for action: ServerReview.History) -> String {
        switch action {
        case .edit: title
        case .undo: "Undo " + title
        case .redo: "Redo " + title
        }
    }
}

/// The server owns paths, membership checks and publication. Only a Copy
/// command has a separate destination and an explicit component selection.
enum ServerFileRequest {
    case copy(RemoteCopyParent, String?, Bool, ServerFileSelection)
    case dropCopy([String])
    case upload([String], AsyncStream<RemoteUpload>)
    case duplicate
    case rename([String])
    case trash
    case restore(UUID)
    case restoreFolder(UUID)
    case folder([String], base: [String], RemoteFolderOperation)

    var restoredBatch: UUID? {
        switch self {
        case .restore(let id), .restoreFolder(let id): id
        default: nil
        }
    }

    var kind: RemoteFileJobKind {
        switch self {
        case .copy, .dropCopy: .copy
        case .upload: .upload
        case .duplicate: .duplicate
        case .rename: .rename
        case .trash: .trash
        case .restore: .restore
        case .restoreFolder: .folderRestore
        case .folder(_, _, let operation): operation.kind
        }
    }

    var keepSubfolders: Bool {
        if case .copy(_, _, let keep, _) = self { return keep }
        return false
    }

    var destinationToken: UUID? {
        switch self {
        case .copy(let parent, _, _, _): parent.token
        case .folder(_, _, .move(let token)): token
        default: nil
        }
    }

    @MainActor func command(job: UUID, photos: [RemotePhoto], server: ServerReview,
                            upload: inout RemoteUpload?) async throws -> RemoteCommand {
        switch self {
        case .upload(let path, let delivery):
            var files = delivery.makeAsyncIterator()
            guard let reader = await files.next() else { throw CancellationError() }
            upload = reader
            return .beginUpload(job: job, destination: path, groups: reader.groups)
        case .dropCopy(let path):
            guard case .copyParent(let parent) = try await server.destination(at: path), parent.path == path else {
                throw SlugRefusal(reason: "Choose the destination again.")
            }
            let items = photos.map { RemoteCopyPlan.Item($0, names: $0.files.map(\.name)) }
            return .beginCopy(job: job, plan: RemoteCopyPlan(parent: parent, subfolder: nil, keepSubfolders: false, items: items))
        case .copy(let parent, let folder, let keep, let choice):
            let items = try photos.map { photo in
                guard let match = choice.transfer(photo) else { throw SlugRefusal(reason: "Check the files to copy.") }
                return RemoteCopyPlan.Item(photo, names: match.files.map(\.name))
            }
            return .beginCopy(job: job, plan: RemoteCopyPlan(parent: parent, subfolder: folder,
                                                             keepSubfolders: keep, items: items))
        case .duplicate: return .beginDuplicate(job: job, targets: photos.map(RemotePhotoVersion.init))
        case .trash: return .beginTrash(job: job, targets: photos.map(RemotePhotoVersion.init))
        case .restore(let previous), .restoreFolder(let previous): return .restoreTrash(job: job, previous: previous)
        case .folder(let source, let base, let operation):
            return .beginFolder(job: job, source: source, base: base, operation: operation)
        case .rename(let stems):
            return .beginRename(job: job, targets: zip(photos, stems).map { RemoteRename($0, stem: $1) })
        }
    }
}

extension ServerReview {
    func destination(at path: [String]) async throws -> RemoteReply {
        try await client.command(.copyParent(path: path, retaining: commands.compactMap(\.destinationToken)))
    }

    func supportsFileJob(_ kind: RemoteFileJobKind) -> Bool {
        switch kind {
        case .copy: supportsCopyPhotos
        case .upload: supportsUploadFiles
        case .duplicate: supportsDuplicatePhotos
        case .rename: supportsRenamePhotos
        case .trash, .restore: supportsTrashPhotos
        case .folderDuplicate, .folderRename, .folderMove, .folderTrash, .folderRestore: supportsFolderJobs
        }
    }

    func fileProblem(_ photos: [PhotoCapture], for kind: RemoteFileJobKind) -> String? {
        guard connected else { return "Reconnect to the server." }
        guard supportsFileJob(kind) else { return "Update Slug Server to use \(kind.title)." }
        guard writable else { return "\(kind.title) requires write access." }
        guard canEdit && canStartCommand else {
            return "Finish the current operation first."
        }
        guard (1...2000).contains(photos.count) else { return "Select up to 2,000 photos." }
        guard photos.allSatisfy({ tab.byID[$0.id] == $0 && rows[$0.id]?.ambiguous == false &&
            !tab.pendingTrashIDs.contains($0.id) }) else {
            return "Check the selected photos and their companions."
        }
        return nil
    }

    /// Share RenameRecipe with the inline field and the Rename window. A
    /// worker receives stems in display order and expands the issued files.
    func rename(_ photos: [PhotoCapture], recipe: RenameRecipe) throws -> Task<Void, Never> {
        if let problem = fileProblem(photos, for: .rename) { throw RemoteError(problem) }
        let stems = try photos.enumerated().map { offset, photo in
            try recipe.filename(groupOffset: offset, extension: "", original: photo.storageStem)
        }
        guard let task = enqueue(.edit, patch: XMPPatch(), keys: photos.map(\.id), files: .rename(stems)) else {
            throw RemoteError("Check the selected photos and try again.")
        }
        message = nil
        return task
    }

    func trashAction(_ photos: [PhotoCapture]) -> ReviewCommandAction {
        let problem = fileProblem(photos, for: .trash)
        var command = ReviewCommandAction(isEnabled: problem == nil, reason: problem) { [weak self, generation] in
            guard let self, self.generation == generation, workspace?.serverReview === self,
                  fileProblem(photos, for: .trash) == nil else { return }
            message = nil
            enqueue(.edit, patch: XMPPatch(), keys: photos.map(\.id), files: .trash)
        }
        command.title = RemoteFileJobKind.trash.title
        return command
    }

    func duplicateAction(in mode: ReviewMode) -> ReviewCommandAction {
        let photos = workspace?.fileTargets(in: mode) ?? []
        let problem = fileProblem(photos, for: .duplicate)
        return .init(isEnabled: problem == nil, reason: problem) { [weak self, generation] in
            guard let self, self.generation == generation, workspace?.serverReview === self,
                  fileProblem(photos, for: .duplicate) == nil else { return }
            message = nil
            enqueue(.edit, patch: XMPPatch(), keys: photos.map(\.id), files: .duplicate)
        }
    }
}
