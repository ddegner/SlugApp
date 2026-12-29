import FrameReviewCore
import SwiftUI

extension ServerReview {
    var canShowTrash: Bool {
        supportsTrashPhotos && canStartCommand && workspace?.serverReview === self && workspace?.hasReviewModal == false
    }

    func showTrash() {
        guard canShowTrash, let workspace else { return }
        workspace.showGrid()
        workspace.serverTrash = ServerTrashBrowser(self)
    }
}

@MainActor @Observable
final class ServerTrashBrowser: Identifiable {
    let server: ServerReview
    let generation: UUID
    var batches: [RemoteTrashBatch]?
    var issue: String?

    init(_ server: ServerReview) {
        self.server = server
        generation = server.generation
    }

    private var current: Bool {
        server.generation == generation && server.workspace?.serverReview === server &&
        server.workspace?.serverTrash === self && server.canStartCommand && server.supportsTrashPhotos
    }

    func load() async {
        guard current else { return }
        do {
            let request: RemoteCommand = server.supportsFolderJobs ? .listTrashWithFolders : .listTrash
            guard case .trashBatches(let batches) = try await server.client.command(request) else {
                throw RemoteError("Could not read Server Trash.")
            }
            if current { self.batches = batches }
        } catch { issue = error.localizedDescription }
    }

    func canRestore(_ batch: RemoteTrashBatch) -> Bool {
        current && server.canEdit && (!batch.isFolder || server.supportsFolderJobs) && batch.problem == nil && batches?.contains(where: { $0.id == batch.id }) == true
    }

    func restore(_ batch: RemoteTrashBatch) {
        guard canRestore(batch) else { return }
        server.workspace?.serverTrash = nil
        server.message = nil
        if let step = server.historyStore.next(.undo), step.effect?.serverReceipt == batch.id,
           server.canReplay(step) {
            server.history(.undo)
        } else {
            let request: ServerFileRequest = batch.isFolder ? .restoreFolder(batch.id) : .restore(batch.id)
            server.enqueue(.edit, patch: XMPPatch(), keys: [], files: request)
        }
    }
}

struct ServerTrashSheet: View {
    let browser: ServerTrashBrowser
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Server Trash").font(.title2.weight(.semibold))
            Text("Restore photos or folders to their original locations. Existing files are kept.")
                .foregroundStyle(.secondary)
            if let issue = browser.issue {
                Text(issue).textSelection(.enabled)
            } else if !browser.server.connected {
                Text("Reconnect to browse Server Trash.")
            } else if let batches = browser.batches {
                if batches.isEmpty {
                    Text("Server Trash is empty for this folder.")
                        .frame(maxWidth: .infinity, minHeight: 100)
                } else {
                    List(batches) { batch in
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(batch.date.formatted(date: .abbreviated, time: .standard)).font(.headline)
                                let items = batch.isFolder ? "1 folder" : "\(batch.count) \(batch.count == 1 ? "photo" : "photos")"
                                Text("\(items) · \(batch.files) \(batch.files == 1 ? "file" : "files")")
                                Text(batch.examples.joined(separator: ", ") + (batch.count > batch.examples.count ? "…" : ""))
                                    .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                if let problem = batch.problem { Text(problem).foregroundStyle(.orange) }
                            }
                            Spacer()
                            Button("Restore") { browser.restore(batch) }
                                .buttonStyle(.bordered)
                                .disabled(!browser.canRestore(batch))
                        }
                        .padding(.vertical, 5)
                    }
                    .frame(height: 270)
                }
            } else {
                ProgressView("Checking Server Trash…").frame(maxWidth: .infinity, minHeight: 100)
            }
            HStack {
                if !browser.server.writable { Text("Restoring requires write access.").foregroundStyle(.secondary) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await browser.load() }
    }
}
