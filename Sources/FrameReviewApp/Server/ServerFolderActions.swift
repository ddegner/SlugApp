import SwiftUI
import FrameReviewCore

extension ServerReview {
    func canChangeFolder(_ source: [String]) -> Bool {
        guard supportsFolderJobs, canStartCommand, canEdit, workspace?.serverReview === self,
              source.starts(with: basePath), source.count > basePath.count, let name = source.last else { return false }
        return path.starts(with: source) || folders[Array(source.dropLast())]?.contains(name) == true
    }

    func folderEdit(_ command: ShortcutCommand, at source: [String], in window: ReviewWindow) -> ReviewCommandAction {
        let reason: String?
        if !supportsFolderJobs { reason = "Update Slug Server to change folders." }
        else if source == basePath { reason = "Choose a folder inside this shortcut." }
        else if !writable { reason = "Folder changes require write access." }
        else if !canChangeFolder(source) || workspace?.hasReviewModal == true { reason = "Check the folder or finish the current operation." }
        else { reason = nil }
        var action = ReviewCommandAction(isEnabled: reason == nil, reason: reason) { [weak self, generation, folderRevision] in
            guard let self, self.generation == generation, self.folderRevision == folderRevision, canChangeFolder(source),
                  let workspace, !workspace.hasReviewModal else { return }
            switch command {
            case .renameFolder, .moveServerFolder:
                workspace.serverFolderPrompt = ServerFolderPrompt(self, command: command, source: source, window: window)
            case .duplicateFolder: changeFolder(source, operation: .duplicate)
            case .trashFolder: changeFolder(source, operation: .trash)
            default: break
            }
        }
        if command == .trashFolder { action.title = RemoteFileJobKind.folderTrash.title }
        return action
    }

    @discardableResult
    func changeFolder(_ source: [String], operation: RemoteFolderOperation) -> Task<Void, Never>? {
        guard canChangeFolder(source) else { return nil }
        message = nil
        return enqueue(.edit, patch: XMPPatch(), keys: [], files: .folder(source, base: basePath, operation))
    }
}

struct ServerFolderEditMenu: View {
    let server: ServerReview
    let source: [String]
    let window: ReviewWindow

    var body: some View {
        if source.count > server.basePath.count {
            Divider()
            item(.renameFolder, "Rename…", "pencil")
            item(.duplicateFolder, "Duplicate", "plus.square.on.square")
            item(.moveServerFolder, "Move Folder…", "folder")
            item(.trashFolder, RemoteFileJobKind.folderTrash.title, "trash")
        }
    }

    private func item(_ command: ShortcutCommand, _ title: String, _ symbol: String) -> some View {
        let action = server.folderEdit(command, at: source, in: window)
        return Button(title, systemImage: symbol, action: action.perform)
            .disabled(!action.isEnabled)
            .help(action.disabledReason ?? title)
    }
}

@MainActor @Observable
final class ServerFolderPrompt: Identifiable, ServerDestination {
    let server: ServerReview
    let command: ShortcutCommand
    let source: [String]
    let window: ReviewWindow
    private let generation: UUID
    var path: [String]
    var parent: RemoteCopyParent?
    var issue: String?
    var browsing = UUID()
    var excluded: [String]? { source }
    var current: Bool {
        server.workspace?.serverFolderPrompt === self && generation == server.generation && server.canChangeFolder(source)
    }

    init(_ server: ServerReview, command: ShortcutCommand, source: [String], window: ReviewWindow) {
        self.server = server
        self.command = command
        self.source = source
        self.window = window
        generation = server.generation
        path = Array(source.dropLast())
    }

    var canMove: Bool {
        current && command == .moveServerFolder && parent?.path == path && path.starts(with: server.basePath) &&
        path.count < 64 && path != Array(source.dropLast()) && !path.starts(with: source)
    }

    func cancel() {
        if server.workspace?.serverFolderPrompt === self { server.workspace?.serverFolderPrompt = nil }
    }

    func rename(_ text: String) {
        guard current, command == .renameFolder else { return }
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        cancel()
        guard name != source.last else { return }
        guard SlugWire.isLeaf(name), !name.contains(":") else {
            server.workspace?.notice = "Enter a valid folder name."
            return
        }
        server.changeFolder(source, operation: .rename(name))
    }

    func move() {
        guard canMove, let parent else { return }
        cancel()
        server.changeFolder(source, operation: .move(parent: parent.token))
    }
}

struct ServerFolderPromptSheet: View {
    let prompt: ServerFolderPrompt

    var body: some View {
        if prompt.command == .renameFolder {
            FolderRenameSheet(name: prompt.source.last ?? "", rename: prompt.rename)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text("Move Folder").font(.title2.bold())
                Text("Move “\(prompt.source.last ?? "")” and all its contents into the selected folder.")
                    .fixedSize(horizontal: false, vertical: true)
                ServerDestinationBrowser(draft: prompt, height: 174)
                if let problem = prompt.issue { Text(problem).foregroundStyle(.red) }
                else {
                    let destination = ServerFolder.pathText(prompt.path + prompt.source.suffix(1))
                    Text(verbatim: destination).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(destination)
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: prompt.cancel).keyboardShortcut(.cancelAction)
                    Button("Move", action: prompt.move).keyboardShortcut(.defaultAction).disabled(!prompt.canMove)
                }
            }
            .padding(20)
            .frame(width: 460)
        }
    }
}
