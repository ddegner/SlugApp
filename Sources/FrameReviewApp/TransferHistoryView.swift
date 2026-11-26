import FrameReviewCore
import SwiftUI

struct TransferHistoryView: View {
    let workspace: Workspace

    private var summaries: [FileJobSummary] {
        var summaries = workspace.historySummaries
        let activeID = workspace.runningTransfer ? workspace.currentJobSummary?.id : nil
        if let current = workspace.currentJobSummary {
            if let index = summaries.firstIndex(where: { $0.id == current.id }) { summaries[index] = current }
            else { summaries.append(current) }
        }
        func priority(_ summary: FileJobSummary) -> Int {
            if summary.id == activeID { return 0 }
            if summary.failedCount > 0 { return 1 }
            return summary.isComplete ? 3 : 2
        }
        return summaries.sorted { first, second in
            let firstPriority = priority(first)
            let secondPriority = priority(second)
            return firstPriority == secondPriority ? first.createdAt > second.createdAt : firstPriority < secondPriority
        }
    }

    var body: some View {
        let jobs = summaries
        if jobs.isEmpty {
            if workspace.historyLoading {
                ProgressView("Loading transfers…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = workspace.historyIndexError {
                ContentUnavailableView("Transfer History Unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text(verbatim: error))
            } else {
                ContentUnavailableView("No Transfers", systemImage: "tray")
            }
        } else {
            HSplitView {
                VStack(spacing: 0) {
                    List(jobs, selection: Binding(get: { workspace.historyDetailID }, set: workspace.selectHistoryJob)) { job in
                        TransferHistoryJobRow(workspace: workspace, summary: job)
                            .tag(job.id)
                    }
                    .listStyle(.sidebar)
                    .accessibilityLabel("Transfers")
                    if let error = workspace.historyIndexError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                            .padding(8)
                    }
                }
                .frame(minWidth: 210, idealWidth: 245, maxWidth: 335, maxHeight: .infinity)
                selection(jobs.first { $0.id == workspace.historyDetailID })
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private func selection(_ summary: FileJobSummary?) -> some View {
        if let summary {
            let running = workspace.runningTransfer && workspace.currentJobSummary?.id == summary.id
            let detail = running ? workspace.currentJob : workspace.historyDetail
            if let detail, detail.id == summary.id {
                TransferHistoryDetail(workspace: workspace, summary: summary, job: detail, running: running)
                    .id(summary.id)
            } else if workspace.historyDetailLoading {
                ProgressView("Loading transfer…")
            } else if let error = workspace.historyDetailError {
                ContentUnavailableView {
                    Label("Transfer Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Retry", action: workspace.reloadHistoryDetail)
                }
            } else {
                ContentUnavailableView("No Transfer Details", systemImage: "doc.questionmark")
            }
        } else {
            ContentUnavailableView("Select a Transfer", systemImage: "tray")
        }
    }
}

private extension FileJobSummary {
    var historyLabel: String {
        if kind == .rename { return "Rename" }
        if autoIngestRuleID != nil { return "Auto Ingest" }
        if isPhotoCopy { return "Copy Photos" }
        return isIngest ? "Ingest" : "Copy"
    }

    var historyIcon: String {
        if kind == .rename { return "pencil" }
        if autoIngestRuleID != nil { return "externaldrive.badge.plus" }
        return isIngest ? "tray.and.arrow.down" : "document.on.document"
    }
}

private struct TransferHistoryJobRow: View {
    let workspace: Workspace
    let summary: FileJobSummary

    var body: some View {
        let running = workspace.runningTransfer && workspace.currentJobSummary?.id == summary.id
        let progress = running ? workspace.liveTransferProgress : nil
        let failures = progress?.failedCount ?? summary.failedCount
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.historyLabel).fontWeight(.medium)
                if let folder = summary.primaryDirectory {
                    Text(verbatim: folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                }
                Text(summary.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                HStack(spacing: 6) {
                    Text("\(progress?.completedCount ?? summary.completedCount)/\(summary.totalCount) verified")
                    if running { Text("Running") }
                    if failures > 0 {
                        Text("\(failures) failed").foregroundStyle(.orange)
                    }
                }
                .monospacedDigit()
            }
            .font(.caption)
            .padding(.vertical, 3)
        } icon: {
            Image(systemName: summary.historyIcon)
        }
    }
}

private struct TransferHistoryDetail: View {
    let workspace: Workspace
    let summary: FileJobSummary
    let job: FileJob
    let running: Bool
    @State private var files: FileProjection?
    @State private var showAllFiles = false

    var body: some View {
        let progress = running ? workspace.liveTransferProgress : nil
        let failed = progress?.failedCount ?? summary.failedCount
        let unfinishedFiles = running ? nil : files?.unfinishedFiles
        let hasUnfinishedFilter = unfinishedFiles.map { $0.count < job.items.count } ?? false
        let hasBackup = summary.backupDirectory != nil
        let projectionKey = SnapshotKey(completed: summary.completedCount, failed: summary.failedCount, running: running)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.historyLabel).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Text(summary.createdAt, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let folder = summary.primaryDirectory {
                destination(folder, role: hasBackup ? "Primary" : "Destination", counts: hasBackup ? files?.primary : nil,
                            live: hasBackup ? progress?.primary : nil, spansFolders: files?.primary.spansFolders == true,
                            canReconnect: files?.canReconnectPrimary == true)
            }
            if let folder = summary.backupDirectory {
                destination(folder, role: "Backup", counts: files?.backup, live: progress?.backup,
                            spansFolders: files?.backup.spansFolders == true, canReconnect: files?.canReconnectBackup == true)
            }
            if !hasBackup || running || failed > 0 || hasUnfinishedFilter {
                HStack(spacing: 12) {
                    if !hasBackup {
                        Text("\(progress?.completedCount ?? summary.completedCount) of \(summary.totalCount) verified")
                    }
                    if failed > 0 {
                        Label("\(failed) failed", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    if running {
                        ProgressView(value: Double(progress?.completedCount ?? summary.completedCount),
                                     total: Double(max(1, summary.totalCount)))
                            .frame(maxWidth: 130)
                            .accessibilityLabel("Transfer progress")
                    }
                    Spacer()
                    if hasUnfinishedFilter {
                        Picker("Files", selection: $showAllFiles) {
                            Text("Unfinished").tag(false)
                            Text("All Files").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }
                .font(.callout)
                .monospacedDigit()
            }
            List(showAllFiles ? job.items : (unfinishedFiles ?? job.items)) { item in
                TransferHistoryItemRow(
                    workspace: workspace, job: job, original: item, running: running,
                    firstFolder: item.role == .backup ? summary.backupDirectory : summary.primaryDirectory,
                    groupUnfinished: files?.unfinishedGroups.contains(item.group) == true
                )
            }
            .listStyle(.inset)
            footer
        }
        .padding(14)
        .task(id: projectionKey) {
            let items = job.items, primary = summary.primaryDirectory, backup = summary.backupDirectory
            let orderUnfinished = !running && !summary.isComplete && (summary.completedCount > 0 || summary.failedCount > 0)
            let worker = Task.detached(priority: .utility) {
                FileProjection(items, primary: primary, backup: backup, orderUnfinished: orderUnfinished)
            }
            let projection = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let projection else { return }
            files = projection
        }
    }

    private func destination(_ folder: URL, role: String, counts: FileCounts?, live: TransferFileProgress?,
                             spansFolders: Bool, canReconnect: Bool) -> some View {
        TransferHistoryFolderRow(workspace: workspace, job: job, folder: folder, role: role,
                                 completed: live?.completed ?? counts?.completed,
                                 total: live?.total ?? counts?.total, failed: running ? nil : counts?.failed,
                                 spansFolders: spansFolders,
                                 canReconnect: canReconnect && !running && !summary.isPhotoCopy)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let error = workspace.historyDetailError {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            } else if let message = workspace.historyActionMessage {
                Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
            } else if workspace.currentJobSummary?.id == summary.id, let message = workspace.operationMessage {
                Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if running {
                    Button("Stop", action: workspace.stopTransfer)
                } else if !summary.isComplete {
                    if summary.isPhotoCopy {
                        Text("Repeat Copy Photos with the same selection and destination.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button("Resume Unfinished Files") { workspace.retry(job) }
                            .disabled(!workspace.canResumeTransfers)
                    }
                }
            }
        }
    }

    private struct SnapshotKey: Equatable {
        let completed: Int
        let failed: Int
        let running: Bool
    }

    private struct FileCounts: Sendable {
        var completed = 0
        var failed = 0
        var total = 0
        var spansFolders = false

        mutating func include(_ item: FileJobItem, firstFolder: URL?) {
            total += 1
            if item.status == .complete { completed += 1 }
            if item.status == .failed { failed += 1 }
            if !spansFolders, let firstFolder {
                spansFolders = item.destination.deletingLastPathComponent() != firstFolder
            }
        }
    }

    private struct FileProjection: Sendable {
        var primary = FileCounts()
        var backup = FileCounts()
        var unfinishedFiles: [FileJobItem]?
        var unfinishedGroups: Set<Int> = []
        var canReconnectPrimary = false
        var canReconnectBackup = false

        init?(_ items: [FileJobItem], primary primaryFolder: URL?, backup backupFolder: URL?, orderUnfinished: Bool) {
            var failedFiles: [FileJobItem] = []
            var pendingFiles: [FileJobItem] = []
            for (offset, item) in items.enumerated() {
                if offset.isMultiple(of: 1024), Task.isCancelled { return nil }
                if item.role == .backup { backup.include(item, firstFolder: backupFolder) }
                else { primary.include(item, firstFolder: primaryFolder) }
                guard item.status != .complete else { continue }
                unfinishedGroups.insert(item.group)
                if orderUnfinished {
                    if item.status == .failed { failedFiles.append(item) }
                    else { pendingFiles.append(item) }
                }
            }
            if orderUnfinished {
                failedFiles.append(contentsOf: pendingFiles)
                unfinishedFiles = failedFiles
            }
            // A verified primary can serve as the remaining backup's source.
            if !unfinishedGroups.isEmpty {
                for (offset, item) in items.enumerated() where unfinishedGroups.contains(item.group) {
                    if offset.isMultiple(of: 1024), Task.isCancelled { return nil }
                    if !canReconnectPrimary, let primaryFolder { canReconnectPrimary = includes(item, in: primaryFolder) }
                    if !canReconnectBackup, let backupFolder { canReconnectBackup = includes(item, in: backupFolder) }
                    if (primaryFolder == nil || canReconnectPrimary) && (backupFolder == nil || canReconnectBackup) { break }
                }
            }
        }

        private func includes(_ item: FileJobItem, in folder: URL) -> Bool {
            item.destination.deletingLastPathComponent() == folder || item.source.deletingLastPathComponent() == folder
        }
    }
}

private struct TransferHistoryFolderRow: View {
    let workspace: Workspace
    let job: FileJob
    let folder: URL
    let role: String
    let completed: Int?
    let total: Int?
    let failed: Int?
    let spansFolders: Bool
    let canReconnect: Bool
    @State private var exists = false

    var body: some View {
        HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(role).fontWeight(.medium)
                    if let completed, let total, total > 0 { Text("\(completed)/\(total) verified").monospacedDigit() }
                    if let failed, failed > 0 { Text("\(failed) failed").foregroundStyle(.orange).monospacedDigit() }
                    if spansFolders { Text("All folders").foregroundStyle(.secondary) }
                }
                .font(.caption)
                HStack(spacing: 6) {
                    if spansFolders { Text("First folder").fixedSize() }
                    Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle)
                }
                .font(.caption).foregroundStyle(.secondary)
                .help(folder.path)
            }
            Spacer()
            if exists {
                Button("Show in Finder", systemImage: "folder") { workspace.revealHistoryFolder(folder) }
                    .labelStyle(.iconOnly).help("Show \(folder.lastPathComponent) in Finder")
            }
            if canReconnect {
                Button("Reconnect", systemImage: "link") { workspace.reconnectHistoryFolder(folder, for: job) }
                    .labelStyle(.iconOnly).help("Reconnect \(folder.lastPathComponent)")
                    .disabled(!workspace.canResumeTransfers)
            }
        }
        .task(id: FolderCheck(folder: folder, hasVerifiedFiles: (completed ?? 0) > 0, accessMessage: workspace.historyActionMessage)) {
            let folder = folder
            let available = await Task.detached(priority: .utility) {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }.value
            guard !Task.isCancelled else { return }
            exists = available
        }
    }

    private struct FolderCheck: Equatable {
        let folder: URL
        let hasVerifiedFiles: Bool
        let accessMessage: String?
    }
}

private struct TransferHistoryItemRow: View {
    let workspace: Workspace
    let job: FileJob
    let original: FileJobItem
    let running: Bool
    let firstFolder: URL?
    let groupUnfinished: Bool

    var body: some View {
        let item = (running ? workspace.runningTransferItems[original.id] : nil) ?? original
        let destination = item.destination.deletingLastPathComponent()
        let source = item.source.deletingLastPathComponent()
        let usesAnotherFolder = firstFolder.map { $0 != destination } ?? false
        let canReconnect = !running && !job.isPhotoCopy && (item.status != .complete || groupUnfinished)
        HStack(spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.destination.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(item.role == .rename ? status(item.status) : "\(item.role.rawValue.capitalized) · \(status(item.status))")
                        .font(.caption).foregroundStyle(.secondary)
                    if usesAnotherFolder {
                        Text(verbatim: destination.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if let error = item.error { Text(verbatim: error).font(.caption).foregroundStyle(.orange) }
                }
            } icon: {
                Image(systemName: icon(item.status))
                    .foregroundStyle(item.status == .failed ? Color.orange : Color.secondary)
            }
            if item.status != .complete || usesAnotherFolder || canReconnect {
                Spacer(minLength: 0)
                Menu {
                    folderActions(source: source, destination: destination, canReconnect: canReconnect)
                } label: {
                    Label("Folder Actions", systemImage: "folder").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .fixedSize()
                .help("Folder Actions")
                .accessibilityLabel("Folders for \(item.destination.lastPathComponent)")
            }
        }
        .help(item.destination.path)
        .contextMenu {
            folderActions(source: source, destination: destination, canReconnect: canReconnect)
        }
    }

    @ViewBuilder private func folderActions(source: URL, destination: URL, canReconnect: Bool) -> some View {
        Button("Show Destination in Finder", systemImage: "folder") { workspace.revealHistoryFolder(destination) }
        if canReconnect {
            if source == destination {
                Button("Reconnect Folder", systemImage: "link") { workspace.reconnectHistoryFolder(destination, for: job) }
                    .disabled(!workspace.canResumeTransfers)
            } else {
                Button("Reconnect Source Folder", systemImage: "link") { workspace.reconnectHistoryFolder(source, for: job) }
                    .disabled(!workspace.canResumeTransfers)
                Button("Reconnect Destination Folder", systemImage: "link") { workspace.reconnectHistoryFolder(destination, for: job) }
                    .disabled(!workspace.canResumeTransfers)
            }
        }
    }

    private func status(_ status: FileJobStatus) -> String {
        switch status {
        case .pending: "Pending"
        case .failed: "Failed"
        case .complete: "Verified"
        }
    }

    private func icon(_ status: FileJobStatus) -> String {
        switch status {
        case .pending: "clock"
        case .failed: "exclamationmark.circle"
        case .complete: "checkmark.circle"
        }
    }
}
