import AppKit
import FrameReviewCore
import SwiftUI

extension Workspace {
    var historyDetail: FileJob? {
        if let currentJob, currentJob.id == historyDetailID { return currentJob }
        return loadedHistoryDetail
    }

    var canResumeTransfers: Bool {
        dialog == nil && historyReconnectPanel == nil && !isQuitting && !runningTransfer
            && !exports.isWorking && transferCommitTask == nil
    }

    var historyReconnectIsKey: Bool { historyWindowIsKey && historyReconnectPanel != nil }

    func showHistory() {
        guard !isQuitting else { return }
        if historyVisible { refreshHistoryIndex() }
        presentHistoryWindow?()
    }

    func showCurrentTransfer() {
        guard !isQuitting else { return }
        if let currentJob { selectHistoryJob(currentJob.id) }
        showHistory()
    }

    func historyWindowDidAppear() {
        guard !historyVisible else { return }
        historyVisible = true
        if runningTransfer, let currentJob { selectHistoryJob(currentJob.id) }
        refreshHistoryIndex()
    }

    func updateHistoryKeyWindow(_ key: NSWindow?) {
        let isKey = key.map { ($0.sheetParent ?? $0) === historyWindow } ?? false
        if historyWindowIsKey != isKey { historyWindowIsKey = isKey }
    }

    func historyWindowDidClose() {
        historyVisible = false
        historyIndexTask?.cancel()
        historyIndexTask = nil
        historyLoading = false
        selectHistoryJob(nil)
        if let panel = historyReconnectPanel {
            historyReconnectPanel = nil
            panel.sheetParent?.endSheet(panel, returnCode: .cancel)
        }
        historyWindow = nil
        historyWindowIsKey = false
    }

    func refreshHistoryIndex() {
        guard historyVisible, let reader = operations?.historyReader else {
            historyIndexError = operationsError
            return
        }
        historyIndexTask?.cancel()
        historyIndexError = nil
        historyLoading = true
        historyIndexTask = Task { [weak self] in
            let result = await Result { try await reader.jobSummaries() }
            guard !Task.isCancelled, let self, historyVisible else { return }
            historyIndexTask = nil
            historyLoading = false
            switch result {
            case .success(let summaries):
                historySummaries = summaries
                if let selected = historyDetailID,
                   selected == currentJob?.id || summaries.contains(where: { $0.id == selected }) {
                    if historyDetailError != nil { reloadHistoryDetail() }
                    return
                }
                let first = (runningTransfer ? currentJob?.id : nil)
                    ?? summaries.first(where: { $0.failedCount > 0 })?.id
                    ?? summaries.first(where: { !$0.isComplete })?.id
                    ?? summaries.first?.id ?? currentJob?.id
                selectHistoryJob(first)
            case .failure(let error):
                historyIndexError = error.localizedDescription
            }
        }
    }

    func selectHistoryJob(_ id: UUID?) {
        guard id != historyDetailID else { return }
        historyDetailID = id
        historyActionMessage = nil
        reloadHistoryDetail()
    }

    func reloadHistoryDetail() {
        historyDetailTask?.cancel()
        historyDetailTask = nil
        historyDetailLoading = false
        loadedHistoryDetail = nil
        historyDetailError = nil
        guard let id = historyDetailID, id != currentJob?.id, let reader = operations?.historyReader else { return }
        historyDetailLoading = true
        historyDetailTask = Task { [weak self] in
            let result = await Result { try await reader.job(id: id) }
            guard !Task.isCancelled, let self, historyDetailID == id else { return }
            historyDetailTask = nil
            historyDetailLoading = false
            switch result {
            case .success(let job):
                loadedHistoryDetail = job
                if job == nil { historyDetailError = "The transfer record is unavailable." }
            case .failure(let error):
                historyDetailError = error.localizedDescription
            }
        }
    }

    func revealHistoryFolder(_ folder: URL) {
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            historyActionMessage = "Reconnect “\(folder.lastPathComponent)” to reveal it in Finder."
            return
        }
        historyActionMessage = nil
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    func reconnectHistoryFolder(_ folder: URL, for job: FileJob) {
        guard !job.isComplete, canResumeTransfers, historyDetailID == job.id,
              let window = historyWindow, window.attachedSheet == nil else { return }
        let unfinishedGroups = Set(job.items.lazy.filter { $0.status != .complete }.map(\.group))
        guard job.items.contains(where: { item in
            unfinishedGroups.contains(item.group) && (item.source.deletingLastPathComponent().path == folder.path
                || item.destination.deletingLastPathComponent().path == folder.path)
        }) else { return }

        let panel = NSOpenPanel()
        panel.title = "Reconnect “\(folder.lastPathComponent)”"
        panel.prompt = "Reconnect"
        panel.directoryURL = folder
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        historyReconnectPanel = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            MainActor.assumeIsolated {
                guard let self, let panel, self.historyReconnectPanel === panel else { return }
                self.historyReconnectPanel = nil
                guard response == .OK, let url = panel.url, self.historyDetailID == job.id else { return }
                self.reconnectHistoryGrant(url, covering: folder, jobID: job.id)
            }
        }
    }

    func reconnectHistoryGrant(_ chosen: URL, covering folder: URL, jobID: UUID) {
        guard chosen.isFileURL else { return }
        let lease = FolderLease(chosen)
        let root = lease.url.resolvingSymlinksInPath().pathComponents
        let target = folder.resolvingSymlinksInPath().pathComponents
        guard target.starts(with: root), (try? lease.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            historyActionMessage = "Choose “\(folder.lastPathComponent)” or a folder that contains it."
            return
        }
        access.remember(lease, asRecent: false)
        jobLeases[jobID, default: []].removeAll { $0.url == lease.url }
        jobLeases[jobID, default: []].append(lease)
        historyActionMessage = "Folder access updated. Resume when ready."
    }
}

struct HistoryWindowRegistration: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> RegistrationView {
        let view = RegistrationView()
        view.workspace = workspace
        return view
    }

    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        weak var workspace: Workspace?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                workspace?.historyWindow = window
                workspace?.updateHistoryKeyWindow(NSApp?.keyWindow)
            }
        }
    }
}
