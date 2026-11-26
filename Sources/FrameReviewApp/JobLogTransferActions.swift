import AppKit
import FrameReviewCore
import SwiftUI

extension FileJob {
    var canResumeTransfer: Bool { !isPhotoCopy && !isComplete }

    fileprivate var unfinishedTransferGroups: Set<Int> {
        Set(items.lazy.filter { $0.status != .complete }.map(\.group))
    }

    func canReconnectTransferFolder(_ folder: URL) -> Bool {
        guard canResumeTransfer else { return false }
        let groups = unfinishedTransferGroups
        return items.contains { item in
            groups.contains(item.group) && (item.source.deletingLastPathComponent().path == folder.path
                || item.destination.deletingLastPathComponent().path == folder.path)
        }
    }
}

/// Recovery choices come from the committed transfer record, independent of the paths in log messages.
struct TransferRecoverySnapshot: Sendable {
    let job: FileJob
    let destinations: [URL]
    let reconnectFolders: [URL]
    let canResume: Bool
    let repeatCopy: Bool

    init(_ job: FileJob) {
        self.job = job
        let unfinished = job.unfinishedTransferGroups
        canResume = !job.isPhotoCopy && !unfinished.isEmpty
        repeatCopy = job.isPhotoCopy && !unfinished.isEmpty

        var destinations = Set<URL>()
        var reconnectFolders = Set<URL>()
        for item in job.items {
            let destination = item.destination.deletingLastPathComponent()
            destinations.insert(destination)
            if canResume, unfinished.contains(item.group) {
                reconnectFolders.insert(item.source.deletingLastPathComponent())
                reconnectFolders.insert(destination)
            }
        }
        self.destinations = destinations.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        self.reconnectFolders = reconnectFolders.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

extension Workspace {
    func readTransferRecovery(jobID: UUID) async throws -> TransferRecoverySnapshot? {
        let job: FileJob?
        if let currentJob, currentJob.id == jobID { job = currentJob }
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

    private var request: ReadRequest {
        let current = workspace.currentJobSummary.flatMap { $0.id == jobID ? $0 : nil }
        return ReadRequest(jobID: jobID, current: current, isRunning: current != nil && workspace.runningTransfer)
    }

    var body: some View {
        let latest = displayed == request ? recovery : nil
        HStack(spacing: 10) {
            if displayed == request, let message = message ?? readError {
                Text(verbatim: message).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(message)
            } else if latest?.repeatCopy == true {
                Text("Repeat Copy Photos with the same selection and destination.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let latest {
                folderActions(latest)
                if latest.canResume {
                    Button("Resume Unfinished Files") {
                        guard isSelected() else { return }
                        workspace.resumeLoggedTransfer(latest.job) { message = $0 }
                    }
                    .disabled(!workspace.canResumeTransfers)
                }
            } else if displayed != request {
                ProgressView().controlSize(.small).accessibilityLabel("Loading Transfer")
            }
            Button("Transfer Details") {
                guard isSelected() else { return }
                workspace.selectHistoryJob(jobID)
                workspace.showHistory()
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
