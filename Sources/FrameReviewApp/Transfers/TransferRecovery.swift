import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct TransferReconnectRequest: Identifiable {
    let id = UUID()
    let job: FileJob
    let folder: URL
    let isSelected: @MainActor () -> Bool
    let report: @MainActor (String) -> Void
    var isPresented = true
}

struct TransferReconnectFileImporter: ViewModifier {
    @Bindable var workspace: Workspace

    func body(content: Content) -> some View {
        let request = workspace.transferReconnectRequest
        content
            .fileImporter(
                isPresented: Binding(
                    get: { workspace.transferReconnectRequest?.isPresented == true },
                    set: { presented in
                        guard let request, workspace.transferReconnectRequest?.id == request.id else { return }
                        workspace.transferReconnectRequest?.isPresented = presented
                    }
                ),
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                if let request { workspace.finishTransferReconnect(request, result: result) }
            } onCancellation: {
                if let request { workspace.cancelTransferReconnect(request) }
            }
            .fileDialogDefaultDirectory(request?.folder)
            .fileDialogConfirmationLabel("Reconnect")
            .fileDialogMessage(request.map { "Reconnect “\($0.folder.lastPathComponent)”" } ?? "Reconnect Folder")
            .onDisappear {
                if let request { workspace.cancelTransferReconnect(request) }
            }
    }
}

extension Workspace {
    var canReconnectTransferFolders: Bool {
        dialog == nil && transferReconnectRequest == nil && !isQuitting && !runningTransfer
            && !exports.isWorking && transferCommitTask == nil && captureOneCatalogStatus == nil
    }

    var transferReconnectIsKey: Bool {
        guard let request = transferReconnectRequest, request.isPresented else { return false }
        // Refresh command validation when AppKit sends a key-window change.
        _ = transferReconnectKeyRevision
        guard let key = NSApp?.keyWindow, let owner = jobLogWindow else { return false }
        return key === owner || key === owner.attachedSheet || key.sheetParent === owner
    }

    func revealTransferFolder(_ folder: URL) -> String? {
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return "“\(folder.lastPathComponent)” is unavailable. Mount its drive to show it in Finder."
        }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
        return nil
    }

    @discardableResult
    func beginTransferReconnect(
        _ folder: URL, for job: FileJob,
        isSelected: @escaping @MainActor () -> Bool, report: @escaping @MainActor (String) -> Void
    ) -> TransferReconnectRequest? {
        guard canReconnectTransferFolders, isSelected(), job.canReconnectTransferFolder(folder),
              jobLogWindow?.attachedSheet == nil else { return nil }
        let request = TransferReconnectRequest(job: job, folder: folder, isSelected: isSelected, report: report)
        transferReconnectRequest = request
        return request
    }

    func finishTransferReconnect(_ request: TransferReconnectRequest, result: Result<[URL], any Error>) {
        guard transferReconnectRequest?.id == request.id else { return }
        transferReconnectRequest = nil
        guard !isQuitting, jobLogWindow?.isVisible != false,
              let chosen = try? result.get().first,
              let message = recordTransferReconnectSelection(
                  chosen, covering: request.folder, for: request.job, isSelected: request.isSelected
              )
        else { return }
        request.report(message)
    }

    func recordTransferReconnectSelection(
        _ chosen: URL, covering folder: URL, for job: FileJob, isSelected: @MainActor () -> Bool
    ) -> String? {
        // Recording access does not start the transfer and can proceed while another workflow is open.
        guard !isQuitting, isSelected(), job.canReconnectTransferFolder(folder),
              currentJob?.id != job.id || currentJob?.isComplete == false else { return nil }
        return reconnectTransferGrant(chosen, covering: folder, jobID: job.id)
    }

    func cancelTransferReconnect(_ request: TransferReconnectRequest? = nil) {
        if let request, transferReconnectRequest?.id != request.id { return }
        transferReconnectRequest = nil
    }

    func reconnectTransferGrant(_ chosen: URL, covering folder: URL, jobID: UUID) -> String {
        let invalid = "Choose “\(folder.lastPathComponent)” or a folder that contains it."
        guard chosen.isFileURL else { return invalid }
        let lease = FolderLease(chosen)
        let root = lease.url.resolvingSymlinksInPath().pathComponents
        let target = folder.resolvingSymlinksInPath().pathComponents
        guard target.starts(with: root),
              (try? lease.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { return invalid }
        access.remember(lease, asRecent: false)
        jobLeases[jobID, default: []].removeAll { $0.url == lease.url }
        jobLeases[jobID, default: []].append(lease)
        if transferWorkflow.stoppedIngest?.id == jobID {
            transferWorkflow.stoppedIngest?.message = nil
            return "Folder access updated. Use Continue in Activity when you’re ready."
        }
        return "Folder access updated. Review the files in Finder. The interrupted rename remains stopped."
    }
}
