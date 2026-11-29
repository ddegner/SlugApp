import AppKit
import FrameReviewCore
import SwiftUI

extension FileJob {
    var canResumeTransfer: Bool { kind == .rename && !isComplete }

    var freshStartMessage: String? {
        guard kind == .copy else { return nil }
        if isPhotoCopy { return "Start a new Copy Photos job from the original selection." }
        let action = autoIngestRuleID == nil ? "Start a new Ingest" : "Auto Ingest paused. Start a new manual Ingest"
        return "\(action) from the original card or folder. Choose an empty job folder if names are already in use."
    }

    var resultCounts: String? {
        guard kind == .copy else { return nil }
        let completed = completedCount
        let failed = failedCount
        return "\(completed) verified, \(failed) failed, \(items.count - completed - failed) unfinished."
    }

    func canReconnectTransferFolder(_ folder: URL) -> Bool {
        guard canResumeTransfer else { return false }
        return unfinishedRenameItems.contains { item in
            item.source.deletingLastPathComponent().path == folder.path
                || item.destination.deletingLastPathComponent().path == folder.path
        }
    }
}

/// Recovery choices come from the committed transfer record, independent of the paths in log messages.
struct TransferRecoverySnapshot: Sendable {
    struct Count: Sendable {
        var verified = 0
        var total = 0
        var spansFolders = false

        mutating func include(_ item: FileJobItem, in folder: URL, firstFolder: URL?) {
            total += 1
            if item.status == .complete { verified += 1 }
            if folder != firstFolder { spansFolders = true }
        }
    }

    let job: FileJob
    let summary: FileJobSummary
    let primary: Count
    let backup: Count
    let unfinishedFiles: [FileJobItem]
    fileprivate let unfinishedGroups: Set<Int>
    let destinations: [URL]
    let reconnectFolders: [URL]
    let canResume: Bool
    let restartMessage: String?

    init(_ job: FileJob) {
        self.job = job
        summary = job.summary
        let unfinished = Set(job.unfinishedRenameItems.map(\.group))
        unfinishedGroups = unfinished
        canResume = job.canResumeTransfer
        restartMessage = job.isComplete ? nil : job.freshStartMessage

        var primary = Count()
        var backup = Count()
        var failed: [FileJobItem] = []
        var pending: [FileJobItem] = []
        var destinations = Set<URL>()
        var reconnectFolders = Set<URL>()
        for item in job.items {
            let destination = item.destination.deletingLastPathComponent()
            if item.role == .backup { backup.include(item, in: destination, firstFolder: summary.backupDirectory) }
            else { primary.include(item, in: destination, firstFolder: summary.primaryDirectory) }
            if item.status == .failed { failed.append(item) }
            else if item.status == .pending { pending.append(item) }

            destinations.insert(destination)
            if unfinished.contains(item.group) {
                reconnectFolders.insert(item.source.deletingLastPathComponent())
                reconnectFolders.insert(destination)
            }
        }
        self.primary = primary
        self.backup = backup
        unfinishedFiles = failed + pending
        self.destinations = destinations.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        self.reconnectFolders = reconnectFolders.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

extension Workspace {
    func readTransferRecovery(jobID: UUID) async throws -> TransferRecoverySnapshot? {
        let job: FileJob?
        if runningTransfer, let currentJob, currentJob.id == jobID { job = currentJob }
        else { job = try await operations?.historyReader.job(id: jobID) }
        guard let job else { return nil }
        try Task.checkCancellation()
        return await Task.detached(priority: .utility) { TransferRecoverySnapshot(job) }.value
    }

    func resumeLoggedTransfer(_ job: FileJob, report: (String?) -> Void = { _ in }) {
        guard job.canResumeTransfer else { return }
        retry(job, report: report)
    }

    func jobLogWindowDidClose() {
        if let jobLogWindow { cancelTransferReconnect(in: jobLogWindow) }
        jobLogWindow = nil
    }
}

struct JobLogWindowRegistration: NSViewRepresentable {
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
            if let window { workspace?.jobLogWindow = window }
        }
    }
}

struct JobLogTransferActions: View {
    private struct ReadRequest: Equatable {
        let jobID: UUID
        let current: FileJobSummary?
        let isRunning: Bool
    }

    let workspace: Workspace
    let jobID: UUID
    let isSelected: @MainActor () -> Bool
    @State private var recovery: TransferRecoverySnapshot?
    @State private var displayed: ReadRequest?
    @State private var readError: String?
    @State private var message: String?
    @State private var showsFiles = false
    @State private var showsAllFiles = false

    private var request: ReadRequest {
        let current = workspace.currentJobSummary.flatMap { $0.id == jobID ? $0 : nil }
        return ReadRequest(jobID: jobID, current: current, isRunning: current != nil && workspace.runningTransfer)
    }

    var body: some View {
        let read = request
        let latest = displayed == read ? recovery : nil
        VStack(alignment: .leading, spacing: 7) {
            if let latest { summary(latest, running: read.isRunning) }
            HStack(spacing: 10) {
                if displayed == read, let message = message ?? readError {
                    Text(verbatim: message).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(message)
                } else if let instruction = latest?.restartMessage, !read.isRunning {
                    Text(verbatim: instruction).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let latest {
                    folderActions(latest)
                    if read.isRunning {
                        Button(workspace.transferStopRequested ? "Stopping…" : "Stop") {
                            guard isSelected(), workspace.currentJobSummary?.id == jobID else { return }
                            workspace.stopTransfer()
                        }
                        .disabled(workspace.transferStopRequested)
                    } else if latest.canResume {
                        Button("Finish Rename") {
                            guard isSelected() else { return }
                            workspace.resumeLoggedTransfer(latest.job) { message = $0 }
                        }
                        .disabled(!workspace.canResumeTransfers)
                    }
                } else if displayed != read {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading Transfer")
                }
            }
            if let latest {
                DisclosureGroup("Transfer Files", isExpanded: $showsFiles) {
                    files(latest, running: read.isRunning)
                }
                .font(.callout)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .task(id: request) {
            let requested = request
            message = nil
            do {
                let value = try await workspace.readTransferRecovery(jobID: requested.jobID)
                guard !Task.isCancelled, requested == request else { return }
                recovery = value
                if !requested.isRunning, value?.unfinishedFiles.isEmpty == false { showsFiles = true }
                readError = value == nil ? "The transfer record is unavailable." : nil
                displayed = requested
            } catch {
                guard !Task.isCancelled, requested == request else { return }
                recovery = nil
                readError = error.localizedDescription
                displayed = requested
            }
        }
    }

    @ViewBuilder private func summary(_ recovery: TransferRecoverySnapshot, running: Bool) -> some View {
        let progress = running ? workspace.liveTransferProgress : nil
        let summary = recovery.summary
        let failed = progress?.failedCount ?? summary.failedCount
        if let primary = summary.primaryDirectory {
            destination(primary, role: summary.backupDirectory == nil ? "Destination" : "Primary",
                        spansFolders: recovery.primary.spansFolders,
                        verified: progress?.primary.completed ?? recovery.primary.verified,
                        total: progress?.primary.total ?? recovery.primary.total)
        }
        if let backup = summary.backupDirectory {
            destination(backup, role: "Backup", spansFolders: recovery.backup.spansFolders,
                        verified: progress?.backup.completed ?? recovery.backup.verified,
                        total: progress?.backup.total ?? recovery.backup.total)
        }
        if failed > 0 {
            Label("\(failed) failed", systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange).font(.caption).monospacedDigit()
        }
    }

    private func destination(_ folder: URL, role: String, spansFolders: Bool, verified: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            Text(role).fontWeight(.medium)
            Text(verbatim: folderLabel(folder)).lineLimit(1).truncationMode(.head)
                .foregroundStyle(.secondary).help(folder.path)
            if spansFolders { Text("and other folders").foregroundStyle(.secondary).fixedSize() }
            Spacer(minLength: 4)
            Text("\(verified) / \(total) verified").monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func files(_ recovery: TransferRecoverySnapshot, running: Bool) -> some View {
        let hasUnfinishedFilter = !running && !recovery.unfinishedFiles.isEmpty
            && recovery.unfinishedFiles.count < recovery.job.items.count
        if hasUnfinishedFilter {
            Picker("Transfer Files", selection: $showsAllFiles) {
                Text("Unfinished").tag(false)
                Text("All Files").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
        List(hasUnfinishedFilter && !showsAllFiles ? recovery.unfinishedFiles : recovery.job.items) { original in
            let item = (running ? workspace.runningTransferItems[original.id] : nil) ?? original
            fileRow(item, recovery: recovery, running: running)
        }
        .listStyle(.inset)
        .frame(height: 150)
        .accessibilityLabel("Transfer Files")
    }

    private func fileRow(_ item: FileJobItem, recovery: TransferRecoverySnapshot, running: Bool) -> some View {
        let folder = item.destination.deletingLastPathComponent()
        let source = item.source.deletingLastPathComponent()
        let status = switch item.status {
        case .pending: "Pending"
        case .failed: "Failed"
        case .complete: "Verified"
        }
        let canReconnect = !running && recovery.canResume && recovery.unfinishedGroups.contains(item.group)
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: item.destination.lastPathComponent).fontWeight(.medium)
                .lineLimit(1).truncationMode(.middle)
            Text(item.role == .rename ? status : "\(item.role.rawValue.capitalized) · \(status)")
                .foregroundStyle(.secondary)
            Text(verbatim: folderName(source) + " → " + folderName(folder))
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let error = item.error {
                Text(verbatim: error).foregroundStyle(.orange)
            }
            if let issue = item.stageCleanupIssue {
                let message = item.residualStage.map { "\(issue) \($0.path)" } ?? issue
                Text(verbatim: message).foregroundStyle(.orange).textSelection(.enabled)
            } else if !running, let stage = item.possibleResidualStage, recovery.job.kind == .copy {
                Text(verbatim: "A temporary copy may remain at \(stage.path).").foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .font(.callout)
        .help("\(item.source.path) → \(item.destination.path)")
        .contextMenu {
            Button("Show Destination in Finder") { reveal(folder) }
            if canReconnect {
                if source == folder {
                    Button("Reconnect Folder…") { reconnect(folder, for: recovery.job) }
                        .disabled(!workspace.canResumeTransfers)
                } else {
                    Button("Reconnect Source Folder…") { reconnect(source, for: recovery.job) }
                        .disabled(!workspace.canResumeTransfers)
                    Button("Reconnect Destination Folder…") { reconnect(folder, for: recovery.job) }
                        .disabled(!workspace.canResumeTransfers)
                }
            }
        }
    }

    private func folderActions(_ recovery: TransferRecoverySnapshot) -> some View {
        Menu("Folders", systemImage: "folder") {
            if recovery.destinations.count == 1, let folder = recovery.destinations.first {
                Button("Show in Finder") { reveal(folder) }
            } else {
                Menu("Show in Finder") {
                    ForEach(recovery.destinations, id: \.self) { folder in
                        Button(folderLabel(folder)) { reveal(folder) }
                    }
                }
            }
            if !recovery.reconnectFolders.isEmpty {
                if recovery.reconnectFolders.count == 1, let folder = recovery.reconnectFolders.first {
                    Button("Reconnect Folder…") { reconnect(folder, for: recovery.job) }
                        .disabled(!workspace.canResumeTransfers)
                } else {
                    Menu("Reconnect Folder…") {
                        ForEach(recovery.reconnectFolders, id: \.self) { folder in
                            Button(folderLabel(folder)) { reconnect(folder, for: recovery.job) }
                        }
                    }
                    .disabled(!workspace.canResumeTransfers)
                }
            }
        }
        .disabled(recovery.destinations.isEmpty)
    }

    private func folderName(_ folder: URL) -> String {
        folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent
    }

    private func folderLabel(_ folder: URL) -> String {
        (folder.path as NSString).abbreviatingWithTildeInPath
    }

    private func reveal(_ folder: URL) {
        guard isSelected() else { return }
        message = workspace.revealTransferFolder(folder)
    }

    private func reconnect(_ folder: URL, for job: FileJob) {
        guard let window = workspace.jobLogWindow else { return }
        workspace.reconnectTransferFolder(folder, for: job, in: window, isSelected: isSelected) { message = $0 }
    }
}
