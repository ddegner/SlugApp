import Foundation
import FrameReviewCore

struct HandoffAdmissionError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

extension Workspace {
    var handoffAdmissionCaptureIDs: Set<String> { transferWorkflow.admittedCaptureIDs }

    var canHandoff: Bool { canHandoff(in: activeReviewMode) }

    func canHandoff(in mode: ReviewMode) -> Bool {
        guard canOpenHandoff else { return false }
        let selection = fileTargets(in: mode)
        return !selection.isEmpty && selection.allSatisfy { deliveryHandoffBlock(for: $0) == nil }
    }

    func deliverySelection(in mode: ReviewMode) -> [PhotoCapture]? {
        let captures = fileTargets(in: mode)
        return canDeliver(captures) ? captures : nil
    }

    func canDeliver(_ captures: [PhotoCapture]) -> Bool {
        canOpenHandoff && !captures.isEmpty && captures.allSatisfy {
            !$0.hasAmbiguousCompanions && transferBlock(for: $0) == nil
        }
    }

    var canOpenHandoff: Bool { !runningTransfer && canOpenExport }

    var allowsExportDuringTransfer: Bool {
        exports.applicationMoveTask == nil && exports.applicationOpenTask == nil && allowsExportAlongsideTransfer
    }

    var allowsExportAlongsideTransfer: Bool {
        guard transferTask != nil else { return true }
        guard let job = currentJobSummary, job.isIngest else { return false }
        return transferReservations?[job.id] != nil
    }

    var canOpenExport: Bool {
        dialog == nil && activeTab?.isLoading == false && allowsExportDuringTransfer && !exports.isWorking
            && captureOneCatalogStatus == nil
    }

    func handoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if capture.hasAmbiguousCompanions { return "Resolve the file companions for \(capture.filename)." }
        if marksStore.isWriting(capture.id) { return "Wait for the metadata save for \(capture.filename)." }
        if metadataSaves.interruptedSidecars[capture.id] != nil { return "\(capture.filename). \(InterruptedSidecarWrite.message)" }
        if draftStore.draft(for: capture.id)?.isDirty == true { return "Save the metadata draft for \(capture.filename) first." }
        if let error = marksStore.error(for: capture.id) {
            // Only an error with a known, independent destination can be ignored.
            guard filesOnly != nil, marksStore.hasFailedWrite(for: capture.id),
                  marksStore.entry(for: capture.id).failedWrites.values.contains(where: { $0.message == error })
            else { return "\(capture.filename). \(error)" }
        }
        if marksStore.hasFailedWrite(for: capture.id) {
            let failures = marksStore.entry(for: capture.id).failedWrites
            guard let filesOnly, failures.keys.allSatisfy({ url in
                if url == capture.reviewSidecar { return !filesOnly.contains(.xmp) }
                guard let file = capture.files.first(where: { $0.url == url }) else { return false }
                return !filesOnly.contains(ExportFileType(file))
            }) else {
                return "Couldn’t confirm the metadata for \(capture.filename). Check the photo and save the failed fields again."
            }
        }
        return transferBlock(for: capture)
    }

    func deliveryHandoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if selectionMetadataWriteInProgress(for: capture) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if let block = selectionHandoffBlock(for: capture) { return block }
        if hasPendingEditorialPaste(for: capture.id) { return "Save the metadata paste for \(capture.filename) first." }
        return handoffBlock(for: capture, filesOnly: filesOnly)
    }

    func awaitMetadataForDelivery(_ captures: [PhotoCapture]) async throws {
        try Task.checkCancellation()
        await awaitSelectionMetadataWrites(for: captures)
        try Task.checkCancellation()
        // The flush drains the edit queue before settling each pending draft.
        try await flushMetadataAutosaves(for: captures)
        try Task.checkCancellation()
    }

    func needsDeliveryMetadataWait(for captures: [PhotoCapture]) -> Bool {
        captures.contains {
            marksStore.isWriting($0.id) || draftStore.draft(for: $0.id)?.isDirty == true
                || selectionMetadataWriteInProgress(for: $0)
        }
    }

    /// Every frozen selection follows the same image through verified writes
    /// and grouping changes. File commands discover their sidecars at execution.
    func advanceHandoffPhoto(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        advanceHandoffMetadataCapture(id, updating: update)
        transferWorkflow.pendingClipboard?.advance(id, updating: update)
        transferWorkflow.pendingDrop?.advance(id, updating: update)
        transferWorkflow.pendingInlineRename?.advance(id, updating: update)
        renameDraft?.selection?.advance(id, updating: update)
    }

    func advanceHandoffMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        metadataSaves.advanceAcceptedCapture(id, updating: update)
        for request in transferWorkflow.previewRequests.values { request.advance(id, updating: update) }
        transferWorkflow.pendingTrash?.advance(id, updating: update)
        copyDraft?.selection?.advance(id, updating: update)
        exports.advance(id, updating: update)
    }

    func checkOriginalsHandoff(_ captures: [PhotoCapture], originalsOnly: ExternalEditorFiles?) throws {
        for capture in captures {
            // Primary Original can mean a RAW for one photo and a JPEG for the next.
            let types = originalsOnly.map { Set($0.files(for: capture).map(ExportFileType.init)) }
            if let block = deliveryHandoffBlock(for: capture, filesOnly: types) {
                throw HandoffAdmissionError(reason: block)
            }
        }
    }

    func admitHandoff(_ captures: [PhotoCapture], originalsOnly: ExternalEditorFiles? = nil) throws {
        try checkOriginalsHandoff(captures, originalsOnly: originalsOnly)
        transferWorkflow.admit(captures)
    }

    func releaseHandoffAdmission() {
        transferWorkflow.releaseAdmission()
    }

    var canRename: Bool { renameSelectionProblem == nil }

    var renameSelectionProblem: String? { renameSelectionProblem(in: activeReviewMode) }

    func renameSelectionProblem(in mode: ReviewMode) -> String? {
        guard let tab = activeTab else { return "Select photos to rename." }
        return renameProblem(for: fileTargets(in: mode, scope: .marks), in: tab)
    }

    func renameProblem(for captures: [PhotoCapture], in tab: ReviewTab) -> String? {
        guard !captures.isEmpty else { return "Select photos to rename." }
        guard tab.canWrite else { return "Rename requires a writable local APFS folder." }
        guard canOpenHandoff else { return "Wait for the current operation to finish before renaming." }
        // Earlier accepted writes finish before planning. A staged edit still needs a decision.
        return captures.lazy.compactMap { capture -> String? in
            if self.marksStore.isWriting(capture.id)
                || self.draftStore.autosaves[capture.id] != nil { return nil }
            return self.renameDraftBlock(for: capture)
        }.first
    }

    func renameDraftBlock(for capture: PhotoCapture) -> String? {
        tagSaveIssue ?? deliveryHandoffBlock(for: capture)
    }
}
