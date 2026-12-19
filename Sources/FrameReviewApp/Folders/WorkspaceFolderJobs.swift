import Foundation
import FrameReviewCore

private extension FolderJob.Kind {
    var copies: Bool { self == .copy || self == .duplicate }

    var title: String {
        switch self {
        case .move: "Move Folders"
        case .copy: "Copy Folders"
        case .duplicate: FolderMutation.duplicate.title
        case .rename: FolderMutation.rename.title
        case .trash: FolderMutation.trash.title
        case .restore: "Restore Folder"
        }
    }

    var completed: String {
        switch self {
        case .move: "Folders Moved"
        case .copy: "Folders Copied"
        case .duplicate: "Folder Duplicated"
        case .rename: "Folder Renamed"
        case .trash: "Moved to Trash"
        case .restore: "Folder Restored"
        }
    }

    func historyName(count: Int) -> String {
        switch self {
        case .move, .copy: count == 1 ? "folder \(rawValue)" : "\(rawValue) of \(count) folders"
        case .rename: "folder rename"
        default: title
        }
    }
}

extension FolderJob {
    var failureSummary: String {
        let counts = Dictionary(grouping: items, by: \.outcome).mapValues(\.count)
        var parts: [String] = []
        if items.count > 1, let kind = items.first?.kind {
            let verb = kind == .copy ? "copied" : kind == .move ? "moved" : "verified"
            parts.append("\(counts[.verified, default: 0]) of \(items.count) folders \(verb).")
        }
        let remainder = [OperationOutcome.failed, .uncertain, .unattempted].compactMap { outcome in
            counts[outcome].map { "\($0) \(outcome.rawValue)" }
        }
        if !remainder.isEmpty { parts.append(remainder.joined(separator: ", ") + ".") }
        parts.append(stopped ? "Stopped." : problem ?? "The folder operation was interrupted.")
        return parts.joined(separator: " ")
    }
}

extension Workspace {
    @discardableResult
    func transferDroppedFolders(_ drop: ReviewFolderDrop) -> Bool {
        guard canAcceptFolderTransfer, drop.action != .move || folderMoveBlock(drop.transfers) == nil,
              drop.transfers.allSatisfy({
                  (try? FileOperations.previewReviewFolderTransfer($0.source, into: drop.destination.url, action: drop.action)) == $0
              }) else { return false }
        return startFolderJob(drop.transfers.map(FolderRequest.transfer), sources: drop.sources,
                              parent: drop.destination, sourceParents: drop.sourceParents)
    }

    @discardableResult
    func startFolderJob(_ requests: [FolderRequest], sources: [FolderLease], parent: FolderLease,
                        sourceParents: [FolderLease] = []) -> Bool {
        guard canAcceptFolderTransfer, let operations, let kind = requests.first?.intent.kind else { return false }
        let id = UUID()
        let roots = requests.map(\.intent.source)
        let captures = folderCaptures(within: roots)
        for capture in captures { finishMetadataAutosave(for: capture.id) }
        let history = beginReviewAction(kind.historyName(count: requests.count),
                                        leases: sources + sourceParents + [parent], targets: [])
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing,
                                  destination: parent.url.path, titleOverride: kind.title)
        dropTransferTask = Task {
            defer {
                if !history.settled { reviewUndoHistory.finish(history, with: nil) }
                transferWorkflow.snapshotRoots = []
                folderRenameInProgress = false
                dropJobStatus = nil
                dropTransferTask = nil
            }
            do {
                try await awaitMetadataForDelivery(captures)
                try Task.checkCancellation()
                guard !isQuitting, !hasReviewModal, !runningTransfer, !exports.isWorking,
                      captureOneCatalogTask == nil, dialog == nil, reviewFileReplayID == nil else {
                    throw HandoffAdmissionError(reason: "The folder operation could not start while another command was active.")
                }
                if kind.copies {
                    try reserveFolderSnapshot(roots)
                } else {
                    if roots.contains(where: { uncommittedSelectionMetadataScope(in: $0) != nil }) {
                        throw HandoffAdmissionError(reason: "Save the selected photos’ metadata before changing this folder.")
                    }
                    if let block = folderMutationBlock(for: roots) { throw HandoffAdmissionError(reason: block) }
                    cancelSidebarFolderOpen()
                    folderRenameInProgress = true
                }
                dropJobStatus?.phase = .running
                let job = try await runFolderWorker(id, requests: requests, using: operations, sources: sources, parent: parent)
                await presentFolderJob(job, operations: operations, history: history, parent: parent)
            } catch {
                showJobOutcome(JobStatus(id: id, workflow: .application,
                                         phase: error is CancellationError ? .stopped : .failed,
                                         destination: parent.url.path, message: error.localizedDescription,
                                         titleOverride: kind.title))
            }
        }
        return true
    }

    func recoverFolderJobs(using operations: FileOperations) async throws {
        let paths = try await operations.pendingFolderPaths()
        guard !paths.isEmpty else { return }
        let leases = access.authorizations(for: paths)
        // Insert earlier commands below later ones, including edits made while loading history.
        for job in try await operations.recoverFolderJobs().reversed() {
            try Task.checkCancellation()
            guard job.id != dropJobStatus?.id, job.id != reviewFileReplayID,
                  !jobOutcomes.contains(where: { $0.id == job.id }) else { continue }
            updateFolderViews(job)
            await presentFolderJob(job, operations: operations, recoveredLeases: leases)
        }
    }

    private func presentFolderJob(_ job: FolderJob, operations: FileOperations,
                                  history: ReviewHistoryAction? = nil, parent: FolderLease? = nil, recoveredLeases: [FolderLease] = []) async {
        guard let first = job.items.first else { return }
        let kind = first.kind
        let name = job.complete ? kind.historyName(count: job.items.count) : "Verified Changes"
        if !job.receipts.isEmpty {
            let effect = ReviewHistoryEffect.folders(job.receipts)
            if let history {
                history.name = name
                reviewUndoHistory.finish(history, with: effect)
            } else {
                let action = ReviewHistoryAction(name: name, leases: recoveredLeases, targets: [],
                                                 recorder: MetadataChangeRecorder(budget: reviewUndoHistory.budget))
                reviewUndoHistory.restore(action, effect: effect)
            }
        }
        let status = JobStatus(id: job.id, workflow: .application,
                               phase: job.stopped ? .stopped : (job.complete ? .done : .failed),
                               destination: parent?.url.path ?? first.destination?.path ?? first.source.path,
                               message: job.complete ? nil : job.failureSummary,
                               titleOverride: job.complete ? kind.completed : kind.title)
        let event = showJobOutcome(status)
        await finishFolderJob(event, using: operations, submitted: history == nil ? nil : job)
    }

    func runFolderWorker(_ id: UUID, requests: [FolderRequest], using operations: FileOperations,
                         sources: [FolderLease] = [], parent: FolderLease? = nil) async throws -> FolderJob {
        // Capture the kernel's spelling before a move removes the old path. Tab IDs use it too.
        let originals = requests.map { request -> URL in
            let item = request.intent
            return item.kind == .move || item.kind == .rename ? reviewDirectory(for: item.source) : item.source
        }
        let job = try await operations.performFolderJob(id: id, requests: requests)
        updateFolderViews(job, originals: originals, sources: sources, parent: parent)
        return job
    }

    private func updateFolderViews(_ job: FolderJob, originals: [URL] = [], sources: [FolderLease] = [],
                                   parent: FolderLease? = nil) {
        for (index, item) in job.items.enumerated() {
            if item.outcome == .verified {
                switch item.receipt {
                case .relocation(let plan):
                    let source = sources.isEmpty ? plan.source : sources[index].url
                    let canonical = originals.isEmpty ? reviewDirectory(for: plan.source.deletingLastPathComponent())
                        .appendingPathComponent(plan.source.lastPathComponent, isDirectory: true) : originals[index]
                    let lease = FolderLease(plan.destination, parent: parent ?? (try? access.authorization(for: plan.destination)))
                    relocateReviewFolder(from: source, into: lease, canonicalSource: canonical,
                                         caseSensitive: PhotoLibrary.caseSensitiveNames(at: plan.destination))
                case .location(let location):
                    if location.trash != nil { forgetTrashedFolder(location.original) }
                    refreshFoldersContaining(location.original)
                case nil: break
                }
            }
            recordJobLog(jobID: job.id, workflow: .application, step: "\(item.kind.title) · \(item.outcome.rawValue)",
                         message: item.source.path, affectedPath: item.destination?.path ?? item.source.path)
            if let staging = item.staging, FileManager.default.fileExists(atPath: staging.path) {
                recordJobLog(jobID: job.id, workflow: .application, step: "Temporary folder",
                             message: item.source.path, affectedPath: staging.path)
            }
        }
    }

    func finishFolderJob(_ event: JobLogEvent, using operations: FileOperations, submitted: FolderJob? = nil) async {
        // A failure between publication and readback still needs its proof for relaunch.
        guard submitted?.items.contains(where: { $0.outcome == .uncertain }) != true,
              let id = event.jobID, await jobLog.recorded(event) else { return }
        do { try await operations.finishFolderJob(id) }
        catch { operationMessage = error.localizedDescription }
    }
}
