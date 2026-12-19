import Foundation
import FrameReviewCore

struct PhotoTrashRequest: Identifiable {
    let id = UUID()
    let window: ReviewWindow
    let tabID: UUID
    let lease: FolderLease
    let rootIdentity: FolderScanRootIdentity?
    let captures: [PhotoCapture]

    var fileCount: Int { captures.reduce(0) { $0 + $1.files.count } }

    var title: String {
        if let photo = captures.first, captures.count == 1 {
            return "Move “\(photo.filename)” to the Trash?"
        }
        return "Move \(captures.count) photos to the Trash?"
    }

    var details: String? {
        let companions = fileCount - captures.count
        guard companions > 0 else { return nil }
        if captures.count == 1, let photo = captures.first, fileCount <= 5 {
            return "Files to move to the Trash\n" +
                photo.files.map { $0.url.lastPathComponent }.joined(separator: "\n")
        }
        return "\(fileCount) files will be moved to the Trash, including \(companions) companion \(companions == 1 ? "file" : "files")."
    }
}

extension Workspace {
    func photoTrashTargets(in mode: ReviewMode) -> [PhotoCapture] {
        activeTab?.selectedCaptures(in: mode) ?? []
    }

    func canMovePhotosToTrash(_ captures: [PhotoCapture], in tab: ReviewTab) -> Bool {
        operations != nil && !isQuitting && !hasReviewModal && activeTab === tab
            && tab.canReviewPhotos && !tab.isLoading && !captures.isEmpty
            && dialog == nil && !runningTransfer && !exports.isWorking && captureOneCatalogStatus == nil
            && dropTransferTask == nil && reviewFileReplayID == nil
            && captures.allSatisfy {
                !$0.hasAmbiguousCompanions
                    && !pendingTrashCaptureIDs.contains($0.id)
                    && !trashingPhotoIDs.contains($0.id)
                    && !reviewHistoryBlocksWrites(to: $0.id)
                    && transferBlock(for: $0) == nil
            }
    }

    func requestPhotoTrash(_ captures: [PhotoCapture], in tab: ReviewTab, window: ReviewWindow) {
        guard canMovePhotosToTrash(captures, in: tab),
              captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return }
        let affectsDraft = selectionMetadataScope?.captureIDs.isDisjoint(with: captures.map(\.id)) == false
        if deferSelectionMetadataDeparture(in: tab.id, when: affectsDraft, window: window, resume: { [weak self] in
            self?.requestPhotoTrash(captures, in: tab, window: window)
        }) { return }

        photoTrashRequest = PhotoTrashRequest(window: window, tabID: tab.id, lease: tab.lease,
                                              rootIdentity: tab.scanRootIdentity, captures: captures)
    }

    func confirmPhotoTrash(
        _ request: PhotoTrashRequest,
        using trashPhotos: (@Sendable ([PhotoCapture], URL, FolderScanRootIdentity?) async throws -> PhotoTrashResult)? = nil
    ) {
        guard photoTrashRequest?.id == request.id else { return }
        photoTrashRequest = nil
        guard let tab = activeTab, tab.id == request.tabID, tab.lease === request.lease,
              let operations, canMovePhotosToTrash(request.captures, in: tab) else {
            notice = "The photos are unavailable. Review the selection and choose Move to Trash again."
            return
        }

        let path = request.lease.url.path
        let captureIDs = Set(request.captures.map(\.id))
        pendingTrashCaptureIDs.formUnion(captureIDs)
        dropJobStatus = JobStatus(id: request.id, workflow: .application, phase: .preparing,
                                  destination: path, titleOverride: "Moving Photos to Trash")
        dropTransferTask = Task {
            defer {
                pendingTrashCaptureIDs.subtract(captureIDs)
                trashingPhotoIDs.subtract(captureIDs)
                dropJobStatus = nil
                dropTransferTask = nil
                withExtendedLifetime(request.lease) {}
            }
            do {
                try await awaitMetadataForDelivery(request.captures)
                guard !isQuitting, activeTab === tab, tab.lease === request.lease,
                      !request.captures.contains(where: { reviewHistoryBlocksWrites(to: $0.id) }),
                      request.captures.allSatisfy({ tab.byID[$0.id] == $0 }) else {
                    throw HandoffAdmissionError(reason: "The photos changed. Review them and choose Move to Trash again.")
                }
                if let block = request.captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
                    throw HandoffAdmissionError(reason: block)
                }
                trashingPhotoIDs.formUnion(captureIDs)
                let history = beginReviewAction("Move to Trash", leases: [request.lease], targets: captureIDs)
                defer { if !history.settled { reviewUndoHistory.finish(history, with: nil) } }
                let result: PhotoTrashResult = if let trashPhotos {
                    try await trashPhotos(request.captures, request.lease.url, request.rootIdentity)
                } else {
                    try await operations.movePhotosToTrash(
                        request.captures, under: request.lease.url, expectedRoot: request.rootIdentity
                    )
                }
                for receipt in result.receipts {
                    recordJobLog(jobID: request.id, workflow: .application, step: "Moved to Trash",
                                 message: receipt.original.path, affectedPath: receipt.trash?.path)
                }
                // The worker trashes files in capture order and stops at the first failure.
                var remaining = result.movedFileCount
                for capture in request.captures {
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
                    if result.failure != nil { history.name = "Verified Changes" }
                    reviewUndoHistory.finish(history, with: .locations(result.receipts))
                }
                if let failure = result.failure {
                    throw HandoffAdmissionError(reason: "Moved \(result.movedFileCount) of \(request.fileCount) files to the Trash. \(failure)")
                }
                showJobOutcome(JobStatus(id: request.id, workflow: .application, phase: .done, destination: path,
                                         message: request.captures.count == 1 ? "Photo moved to Trash."
                                            : "\(request.captures.count) photos moved to Trash.",
                                         titleOverride: "Moved to Trash"))
            } catch {
                showJobOutcome(JobStatus(id: request.id, workflow: .application, phase: Task.isCancelled ? .stopped : .failed, destination: path,
                                         message: error.localizedDescription, titleOverride: "Couldn’t Move Photos to Trash"))
            }
            for openTab in tabs where openTab === tab || request.captures.contains(where: { openTab.byID[$0.id] != nil }) {
                scan(openTab)
            }
        }
    }
}
