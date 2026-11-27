import AppKit
import FrameReviewCore

extension Workspace {
    var canResumeTransfers: Bool {
        dialog == nil && transferReconnectPanel == nil && !isQuitting && !runningTransfer
            && !exports.isWorking && transferCommitTask == nil
    }

    var transferReconnectIsKey: Bool {
        guard let panel = transferReconnectPanel else { return false }
        // Refresh command validation when AppKit sends a key-window change.
        _ = transferReconnectKeyRevision
        guard let key = NSApp?.keyWindow else { return false }
        return key === panel || key === transferReconnectOwner
    }

    func revealTransferFolder(_ folder: URL) -> String? {
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return "Reconnect “\(folder.lastPathComponent)” to reveal it in Finder."
        }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
        return nil
    }

    func reconnectTransferFolder(
        _ folder: URL, for job: FileJob, in window: NSWindow,
        isSelected: @escaping @MainActor () -> Bool, report: @escaping @MainActor (String) -> Void
    ) {
        guard canResumeTransfers, isSelected(), job.canReconnectTransferFolder(folder),
              window.attachedSheet == nil else { return }

        let panel = NSOpenPanel()
        panel.title = "Reconnect “\(folder.lastPathComponent)”"
        panel.prompt = "Reconnect"
        panel.directoryURL = folder
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        transferReconnectOwner = window
        transferReconnectPanel = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel, weak window] response in
            MainActor.assumeIsolated {
                guard let self, let panel, self.transferReconnectPanel === panel else { return }
                self.transferReconnectOwner = nil
                self.transferReconnectPanel = nil
                guard response == .OK, let url = panel.url, let window, window.isVisible,
                      self.canResumeTransfers, isSelected(),
                      self.currentJob?.id != job.id || self.currentJob?.isComplete == false
                else { return }
                report(self.reconnectTransferGrant(url, covering: folder, jobID: job.id))
            }
        }
    }

    func cancelTransferReconnect(in window: NSWindow) {
        guard transferReconnectOwner === window, let panel = transferReconnectPanel else { return }
        transferReconnectOwner = nil
        transferReconnectPanel = nil
        panel.sheetParent?.endSheet(panel, returnCode: .cancel)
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
        return "Folder access updated. Resume when ready."
    }
}
