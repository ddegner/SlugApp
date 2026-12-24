import Foundation
import FrameReviewCore

extension Workspace {
    func canMovePhotosToTrash(_ captures: [PhotoCapture], in tab: ReviewTab) -> Bool {
        operations != nil && !isQuitting && !hasReviewModal && activeTab === tab
            && tab.canReviewPhotos && !tab.isLoading && !captures.isEmpty
            && dialog == nil && exports.applicationMoveTask == nil
            && dropTransferTask == nil && reviewFileReplayID == nil
            && captures.allSatisfy {
                !$0.hasAmbiguousCompanions
                    && exports.reservation?.conflicts(with: $0.primary.url) != true
                    && !reviewHistoryBlocksWrites(to: $0.id)
                    && transferBlock(for: $0) == nil
            }
    }

    func requestPhotoTrash(
        _ captures: [PhotoCapture], in tab: ReviewTab, window: ReviewWindow,
        using trashPhotos: (@Sendable ([PhotoCapture], URL, FolderScanRootIdentity?) async throws -> PhotoTrashResult)? = nil
    ) {
        guard let operations, canMovePhotosToTrash(captures, in: tab),
              captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return }
        let captureIDs = Set(captures.map(\.id))
        let affectsDraft = selectionMetadataScope?.captureIDs.isDisjoint(with: captureIDs) == false
            || captureIDs.contains(where: { hasPendingEditorialPaste(for: $0) })
        if deferSelectionMetadataDeparture(in: tab.id, when: affectsDraft, window: window, resume: { [weak self] in
            let current = captures.compactMap { tab.byID[$0.id] }
            guard current.count == captures.count else { return }
            self?.requestPhotoTrash(current, in: tab, window: window, using: trashPhotos)
        }) { return }

        // Keep the selected photographs through earlier saves and tab changes.
        let selection = PhotoFileSelection(captures, lease: tab.lease)
        let rootIdentity = tab.scanRootIdentity
        let id = UUID()
        for capture in captures { finishMetadataAutosave(for: capture.id) }
        let history = beginReviewAction("Move to Trash", leases: [selection.lease], targets: captureIDs, id: id)
        transferWorkflow.pendingTrash = selection
        let path = selection.lease.url.path
        pendingTrashCaptureIDs = captureIDs
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing,
                                  destination: path, titleOverride: "Moving Photos to Trash")
        dropTransferTask = Task {
            defer {
                if !history.settled { reviewUndoHistory.finish(history, with: nil) }
                transferWorkflow.pendingTrash = nil
                pendingTrashCaptureIDs.removeAll()
                dropJobStatus = nil
                dropTransferTask = nil
                withExtendedLifetime(selection.lease) {}
            }
            do {
                try await awaitMetadataForDelivery(selection.captures)
                guard !isQuitting, !selection.captures.contains(where: {
                    reviewHistoryBlocksWrites(to: $0.id) || metadataSaves.embeddingIssues[$0.id]?.isEmpty == false
                }) else {
                    throw HandoffAdmissionError(reason: "The photos changed. Review them and choose Move to Trash again.")
                }
                if let block = selection.captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first
                    ?? newTransferPlanBlock(for: selection.captures.map(\.primary.url)) {
                    throw HandoffAdmissionError(reason: block)
                }
                transferWorkflow.pendingTrash = nil
                dropJobStatus?.phase = .running
                // The worker rechecks the folder identity and every companion on disk
                // before moving the first file, independently of open tabs.
                let result: PhotoTrashResult = if let trashPhotos {
                    try await trashPhotos(selection.captures, selection.lease.url, rootIdentity)
                } else {
                    try await operations.movePhotosToTrash(
                        selection.captures, under: selection.lease.url, expectedRoot: rootIdentity
                    )
                }
                for receipt in result.receipts {
                    recordJobLog(jobID: id, workflow: .application, step: "Moved to Trash",
                                 message: receipt.original.path, affectedPath: receipt.trash?.path)
                }
                // The worker trashes files in capture order and stops at the first failure.
                var remaining = result.movedFileCount
                for capture in result.captures {
                    guard remaining > 0 else { break }
                    let moved = min(remaining, capture.files.count)
                    remaining -= moved
                    if !capture.files.dropFirst(moved).contains(where: { $0.kind.isImage }) {
                        if let mark = marksStore.removeLocalMark(for: capture.id) {
                            history.locationMarks[capture.id] = (mark, nil)
                        }
                        marksStore.removePortableTag(for: capture.id)
                    }
                }
                if !history.locationMarks.isEmpty { saveTagChanges() }
                if !result.receipts.isEmpty {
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
            for openTab in tabs where openTab === tab || selection.captures.contains(where: { openTab.byID[$0.id] != nil }) {
                scan(openTab)
            }
        }
    }
}
