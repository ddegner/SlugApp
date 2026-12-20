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

    func canDeliver(_ captures: [PhotoCapture], exporting: Bool = false) -> Bool {
        (exporting ? canOpenExport : canOpenHandoff) && !captures.isEmpty && captures.allSatisfy {
            !$0.hasAmbiguousCompanions && transferBlock(for: $0) == nil
        }
    }

    var canOpenHandoff: Bool { !runningTransfer && canOpenExport }

    var allowsExportDuringTransfer: Bool {
        exports.applicationMoveTask == nil && allowsExportAlongsideTransfer
    }

    var allowsExportAlongsideTransfer: Bool {
        guard transferWorkflow.isRunning else { return true }
        guard let job = currentJobSummary, job.isIngest else { return false }
        return transferReservations?[job.id] != nil
    }

    var canOpenExport: Bool {
        dialog == nil && activeTab?.isLoading == false && allowsExportDuringTransfer && !exports.isWorking
            && captureOneCatalogStatus == nil
    }

    func handoffBlock(for capture: PhotoCapture) -> String? {
        if capture.hasAmbiguousCompanions { return "Resolve the file companions for \(capture.filename)." }
        if !metadataSaves.recovering.isEmpty,
           tabs.contains(where: { metadataSaves.recovering.contains($0.id) && $0.byID[capture.id] != nil }) {
            return Self.metadataInspectionMessage
        }
        if metadataSaves.hasAdmission(for: capture.id) || marksStore.entry(for: capture.id).isPending { return "Wait for the metadata save for \(capture.filename)." }
        if metadataSaves.interruptedSidecars[capture.id] != nil { return "\(capture.filename). \(InterruptedSidecarWrite.message)" }
        if let block = imageOnlyRecoveryBlock(for: capture) { return block }
        if draftStore.session(for: capture.id).draft?.isDirty == true { return "Save the metadata draft for \(capture.filename) first." }
        if let error = marksStore.entry(for: capture.id).error { return "\(capture.filename). \(error)" }
        return transferBlock(for: capture)
    }

    func deliveryHandoffBlock(for capture: PhotoCapture) -> String? {
        if selectionMetadataWriteInProgress(for: capture) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if let block = selectionHandoffBlock(for: capture) { return block }
        if editorialPastes[capture.id] != nil { return "Save the metadata paste for \(capture.filename) first." }
        return handoffBlock(for: capture)
    }

    func awaitMetadataForDelivery(_ captures: [PhotoCapture]) async throws {
        try Task.checkCancellation()
        let ids = Set(captures.map(\.id))
        await metadataSaves.drainAdmissions(for: ids)
        try Task.checkCancellation()
        if !metadataSaves.recoveryTasks.isEmpty {
            for tab in tabs where ids.contains(where: { tab.byID[$0] != nil }) {
                await metadataSaves.recoveryTasks[tab.id]?.value
            }
        }
        await awaitSelectionMetadataWrites(for: captures)
        try Task.checkCancellation()
        try await flushMetadataAutosaves(for: captures)
        try Task.checkCancellation()
    }

    func needsDeliveryMetadataWait(for captures: [PhotoCapture]) -> Bool {
        let ids = Set(captures.map(\.id))
        return metadataSaves.hasAdmission(for: ids) || captures.contains {
            marksStore.entry(for: $0.id).isPending || draftStore.session(for: $0.id).draft?.isDirty == true
                || selectionMetadataWriteInProgress(for: $0)
        }
    }

    func advanceHandoffMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        metadataSaves.advanceAcceptedCapture(id, updating: update)
        transferWorkflow.pendingClipboard?.advance(id, updating: update)
        transferWorkflow.pendingDrop?.advance(id, updating: update)
        if let reviewed = transferWorkflow.pendingInlineRename, reviewed.id == id {
            transferWorkflow.pendingInlineRename = update(reviewed)
        }
        copyDraft?.advanceCopyMetadataCapture(id, updating: update)
        exports.draft?.advanceMetadataCapture(id, updating: update)
    }

    func admitHandoff(_ captures: [PhotoCapture], copyPlan: PhotoCopyPreview? = nil) throws {
        if let copyPlan, let block = copyPlanBlock(for: copyPlan) {
            throw HandoffAdmissionError(reason: block)
        }
        if let block = captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
            throw HandoffAdmissionError(reason: block)
        }
        transferWorkflow.admit(captures)
    }

    func releaseHandoffAdmission() {
        transferWorkflow.releaseAdmission()
    }

    var canRename: Bool { renameSelectionProblem == nil }

    var renameSelectionProblem: String? { renameSelectionProblem(in: activeReviewMode) }

    func renameSelectionProblem(in mode: ReviewMode) -> String? {
        guard let tab = activeTab else { return "Select photos to rename." }
        return renameProblem(for: fileTargets(in: mode), in: tab)
    }

    func renameProblem(for captures: [PhotoCapture], in tab: ReviewTab) -> String? {
        guard !captures.isEmpty else { return "Select photos to rename." }
        guard tab.canWrite else { return "Rename requires a writable local APFS folder." }
        guard canOpenHandoff else { return "Wait for the current operation to finish before renaming." }
        return captures.lazy.compactMap { self.renameDraftBlock(for: $0) }.first
    }

    func renameDraftBlock(for capture: PhotoCapture) -> String? {
        tagSaveIssue ?? deliveryHandoffBlock(for: capture)
    }
}
