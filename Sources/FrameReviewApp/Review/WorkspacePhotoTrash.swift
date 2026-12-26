import Foundation
import FrameReviewCore

extension Workspace {
    func canMovePhotosToTrash(_ captures: [PhotoCapture], in tab: ReviewTab) -> Bool {
        operations != nil && !isQuitting && !hasReviewModal && activeTab === tab
            && tab.canReviewPhotos && !tab.isLoading && !captures.isEmpty
            && dialog == nil && exports.applicationMoveTask == nil
            && (dropTransferTask == nil || !transferWorkflow.pendingTrash.isEmpty) && reviewFileReplayID == nil
            && captures.allSatisfy {
                !$0.hasAmbiguousCompanions && !tab.pendingTrashIDs.contains($0.id)
                    && exports.reservation?.blocksMetadata(for: $0.primary.url) != true
                    && !reviewHistoryBlocksWrites(to: $0.id)
                    && transferBlock(for: $0, afterAcceptedCommands: true) == nil
            }
    }

    private func updateTrashPresentation(_ selection: PhotoFileSelection, restoring: Bool = false) {
        for tab in tabs where tab.projectTrash(selection, restoring: restoring) {
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels,
                              knownLabelIDs: knownLabelIDs, afterMark: .removedSelection)
            if tab === activeTab { loadFocusedMetadata() }
        }
    }

    func requestPhotoTrash(
        _ captures: [PhotoCapture], in tab: ReviewTab, window: ReviewWindow,
        using trashPhotos: (@Sendable ([PhotoCapture], URL, FolderScanRootIdentity?) async throws -> PhotoTrashResult)? = nil
    ) {
        guard let operations, canMovePhotosToTrash(captures, in: tab),
              captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return }
        let captureIDs = Set(captures.map(\.id))
        if deferPhotoCommand(retaining: captures, in: tab, matching: captureIDs.contains, window: window,
                             resume: { [weak self, weak tab] current in
            guard let tab else { return }
            self?.requestPhotoTrash(current, in: tab, window: window, using: trashPhotos)
        }) { return }

        // Keep the selected photographs through earlier saves and tab changes.
        let selection = PhotoFileSelection(captures, lease: tab.lease)
        let rootIdentity = tab.scanRootIdentity
        let id = UUID()
        acceptFileCommand(selection)
        let history = beginReviewAction("Move to Trash", leases: [selection.lease], targets: captureIDs, id: id)
        let path = selection.lease.url.path
        // Each request keeps its own receipts, Stop target and Undo position.
        // Only the worker waits for its predecessor. Quit waits for the tail.
        let previous = transferWorkflow.pendingTrash.last?.task
        let task = Task {
            await previous?.value
            var affected: [ReviewTab] = []
            var needsScan = false
            defer {
                if !history.settled { reviewUndoHistory.finish(history, with: nil) }
                transferWorkflow.pendingTrash.removeFirst()
                finishFileCommand(selection)
                if transferWorkflow.pendingTrash.isEmpty { dropTransferTask = nil }
                // An unchanged failure can reappear now. A moved or uncertain
                // member must wait for the scanner to identify any survivors.
                if needsScan {
                    for tab in tabs where !tab.pendingTrashIDs.isEmpty && !affected.contains(where: { $0 === tab }) {
                        scan(tab)
                    }
                } else { updateTrashPresentation(selection, restoring: true) }
                resumeReview(affected)
                withExtendedLifetime(selection.lease) {}
            }
            do {
                try Task.checkCancellation()
                try await awaitEarlierMetadata(for: selection)
                guard !isQuitting, !selection.captures.contains(where: { reviewHistoryBlocksWrites(to: $0.id) }) else {
                    throw HandoffAdmissionError(reason: "The photos changed. Review them and choose Move to Trash again.")
                }
                if let block = selection.captures.lazy.compactMap({ self.executionHandoffBlock(for: $0) }).first
                    ?? newTransferPlanBlock(for: selection.captures.map(\.primary.url)) {
                    throw HandoffAdmissionError(reason: block)
                }
                transferWorkflow.pendingTrash[0].status.phase = .running
                affected = holdReviewForChanges(at: selection.captures.map(\.primary.url), origin: tab)
                // The worker rechecks the folder identity and every companion on disk
                // before moving the first file, independently of open tabs.
                let result: PhotoTrashResult = if let trashPhotos {
                    try await trashPhotos(selection.captures, selection.lease.url, rootIdentity)
                } else {
                    try await operations.movePhotosToTrash(
                        selection.captures, under: selection.lease.url, expectedRoot: rootIdentity
                    )
                }
                needsScan = !result.receipts.isEmpty || result.outcome(at: 0) == .uncertain
                for receipt in result.receipts {
                    recordJobLog(jobID: id, workflow: .application, step: "Moved to Trash",
                                 message: receipt.original.path, affectedPath: receipt.trash?.path)
                }
                if !result.receipts.isEmpty {
                    await followFileHistory(.locations(result.receipts), action: history, recordMarks: true)
                    if result.failure != nil { history.name = "Completed Changes" }
                    reviewUndoHistory.finish(history, with: .locations(result.receipts))
                }
                if let failure = result.failure {
                    let files = result.captures.flatMap(\.files)
                    var counts: [OperationOutcome: Int] = [:]
                    for index in files.indices.dropFirst(result.movedFileCount) {
                        let outcome = result.outcome(at: index)
                        counts[outcome, default: 0] += 1
                        let path = files[index].url.path
                        recordJobLog(jobID: id, workflow: .application,
                                     severity: outcome == .unattempted ? .info : .error,
                                     step: "Move to Trash · \(outcome.label)", message: path, affectedPath: path)
                    }
                    let remainder = [OperationOutcome.failed, .uncertain, .unattempted].compactMap { outcome in
                        counts[outcome].map { "\($0) \(outcome.label)" }
                    }
                    let detail = remainder.isEmpty ? failure : remainder.joined(separator: ", ") + ". " + failure
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: result.stopped ? .stopped : .failed,
                                             destination: path, message: "Moved \(result.movedFileCount) of \(files.count) files to the Trash. \(detail)",
                                             titleOverride: "Move to Trash"))
                } else {
                    showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: path,
                                             message: selection.captures.count == 1 ? "Photo moved to Trash."
                                                : "\(selection.captures.count) photos moved to Trash.",
                                             titleOverride: "Moved to Trash"))
                }
            } catch {
                let stopped = error is CancellationError
                // A rejected preflight has no verified changes or Trash receipts.
                for file in selection.captures.flatMap(\.files) {
                    recordJobLog(jobID: id, workflow: .application, step: "Move to Trash · unattempted",
                                 message: file.url.path, affectedPath: file.url.path)
                }
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: stopped ? .stopped : .failed, destination: path,
                                         message: stopped ? "Stopped." : error.localizedDescription, titleOverride: "Move to Trash"))
            }
        }
        let status = JobStatus(id: id, workflow: .application, phase: .preparing,
                               destination: path, titleOverride: "Moving Photos to Trash")
        transferWorkflow.pendingTrash.append(.init(selection: selection, status: status, task: task))
        dropTransferTask = task
        updateTrashPresentation(selection)
    }
}
