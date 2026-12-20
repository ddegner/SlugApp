import AppKit
import FrameReviewCore
import SwiftUI

extension FileJob {
    var canResumeTransfer: Bool { false }

    var freshStartMessage: String? {
        guard kind == .copy else { return nil }
        if isPhotoCopy { return "Start a new Copy Photos job from the original selection." }
        return "Start a new Ingest from the original card or folder. Choose an empty job folder if names are already in use."
    }

    var resultCounts: String? {
        let counts = Dictionary(grouping: items, by: \.outcome).mapValues(\.count)
        return "\(counts[.verified, default: 0]) verified, \(counts[.failed, default: 0]) failed, "
            + "\(counts[.uncertain, default: 0]) uncertain, \(counts[.unattempted, default: 0]) unattempted."
    }

    func canReconnectTransferFolder(_ folder: URL) -> Bool {
        // Reconnecting authorizes inspection of an interrupted rename only.
        guard kind == .rename, !isComplete else { return false }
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

    init(_ job: FileJob) {
        self.job = job
        summary = job.summary
        let unfinished = Set(job.unfinishedRenameItems.map(\.group))
        unfinishedGroups = unfinished
        canResume = job.canResumeTransfer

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
        cancelTransferReconnect()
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
    let persistedSummary: FileJobSummary?
    let result: JobLogEvent.TransferResult?
    let isSelected: @MainActor () -> Bool
    @State private var recovery: TransferRecoverySnapshot?
    @State private var displayed: ReadRequest?
    @State private var readError: String?
    @State private var message: String?
    @State private var showsFiles = false
    @State private var showsAllFiles = false

    private var request: ReadRequest {
        let current = workspace.currentJob?.id == jobID
        return ReadRequest(jobID: jobID, current: current ? persistedSummary : nil, isRunning: current && workspace.runningTransfer)
    }

    var body: some View {
        let read = request
        let latest = displayed == read ? recovery : nil
        let known = read.current ?? persistedSummary ?? latest?.summary
        let needsRecovery = !read.isRunning && (known.map { ($0.kind == .rename || $0.isIngest) && !$0.isComplete } ?? false)
        let load = showsFiles || needsRecovery ? read : nil
        VStack(alignment: .leading, spacing: 7) {
            if let known { summary(known, details: latest, running: read.isRunning) }
            HStack(spacing: 10) {
                if let message = message ?? (displayed == read ? readError : nil) {
                    Text(verbatim: message).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(message)
                }
                Spacer(minLength: 4)
                if let latest {
                    folderActions(latest)
                } else if let known {
                    let folders = [known.primaryDirectory, known.backupDirectory].compactMap { $0 }
                    if !folders.isEmpty {
                        Menu("Folders", systemImage: "folder") {
                            ForEach(folders, id: \.self) { folder in
                                Button(folderLabel(folder)) { reveal(folder) }
                            }
                        }
                    }
                }
                if read.isRunning {
                    Button(workspace.transferStopRequested ? "Stopping…" : "Stop") {
                        guard isSelected(), workspace.currentJobSummary?.id == jobID else { return }
                        workspace.stopTransfer()
                    }
                    .disabled(workspace.transferStopRequested)
                } else if needsRecovery, displayed != read {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading Transfer")
                }
            }
            Button {
                showsFiles.toggle()
            } label: {
                Label("Transfer Files", systemImage: showsFiles ? "chevron.down" : "chevron.right")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.callout)
            .accessibilityIdentifier("jobLogTransferFiles")
            .accessibilityValue(showsFiles ? "Expanded" : "Collapsed")
            if showsFiles {
                if let latest {
                    files(latest, running: read.isRunning)
                } else if displayed != read {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading Transfer Files")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .task(id: load) {
            guard let requested = load, displayed != requested else { return }
            do {
                let value = try await workspace.readTransferRecovery(jobID: requested.jobID)
                guard !Task.isCancelled, requested == request else { return }
                recovery = value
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

    @ViewBuilder private func summary(_ summary: FileJobSummary, details: TransferRecoverySnapshot?, running: Bool) -> some View {
        let progress = running ? workspace.liveTransferProgress : nil
        let failed = progress?.failedCount ?? summary.failedCount
        let primaryCount = progress.map { JobStatus.Count(completed: $0.primary.completed, total: $0.primary.total) }
            ?? details.map { JobStatus.Count(completed: $0.primary.verified, total: $0.primary.total) }
            ?? result?.primary
        let backupCount = progress.map { JobStatus.Count(completed: $0.backup.completed, total: $0.backup.total) }
            ?? details.map { JobStatus.Count(completed: $0.backup.verified, total: $0.backup.total) }
            ?? result?.backup
        if let primary = summary.primaryDirectory {
            destination(primary, spansFolders: details?.primary.spansFolders == true,
                        count: summary.backupDirectory == nil
                            ? JobStatus.Count(completed: progress?.completedCount ?? summary.completedCount, total: summary.totalCount)
                            : primaryCount)
        }
        if let backup = summary.backupDirectory {
            destination(backup, spansFolders: details?.backup.spansFolders == true, count: backupCount)
            if primaryCount == nil || backupCount == nil {
                Text("\(summary.completedCount) / \(summary.totalCount) verified across both destinations")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        if !running, let ending = details?.job.ingestEnding {
            Text(ending.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
        } else if failed > 0 {
            Label("\(failed) failed", systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange).font(.caption).monospacedDigit()
        }
    }

    private func destination(_ folder: URL, spansFolders: Bool, count: JobStatus.Count?) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: folderLabel(folder)).lineLimit(1).truncationMode(.middle).help(folder.path)
            if spansFolders { Text("and other folders").foregroundStyle(.secondary).fixedSize() }
            Spacer(minLength: 4)
            if let count {
                Text("\(count.completed) / \(count.total) verified").monospacedDigit().foregroundStyle(.secondary)
            }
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
        let destination = recovery.summary.backupDirectory == nil ? folderName(folder) : folderLabel(folder)
        let status = switch item.outcome {
        case .unattempted: running ? "Pending" : "Unattempted"
        case .uncertain: running && item.status == .pending ? "Pending" : "Uncertain"
        case .failed: "Failed"
        case .verified: "Verified"
        }
        let canReconnect = !running && recovery.canResume && recovery.unfinishedGroups.contains(item.group)
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: item.destination.lastPathComponent).fontWeight(.medium)
                .lineLimit(1).truncationMode(.middle)
            Text(status).foregroundStyle(.secondary)
            Text(verbatim: folderName(source) + " → " + destination)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let error = item.error {
                Text([item.failure?.stage.logTitle, error].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.orange)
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
                Button("Reveal in Finder") { reveal(folder) }
            } else {
                Menu("Reveal in Finder") {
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
        guard workspace.jobLogWindow != nil else { return }
        workspace.beginTransferReconnect(folder, for: job, isSelected: isSelected) { message = $0 }
    }
}
