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
        guard let job = currentJobSummary else { return false }
        if job.isIngest { return transferReservations?[job.id] != nil }
        return metadataSaves.fileCommands.values.contains { $0.transferID == job.id }
    }

    var canOpenExport: Bool {
        dialog == nil && activeTab?.isLoading == false && allowsExportDuringTransfer
            && captureOneCatalogStatus == nil
    }

    func handoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if marksStore.isWriting(capture.id) { return "Wait for the metadata save for \(capture.filename)." }
        if draftStore.draft(for: capture.id)?.isDirty == true { return "Save the metadata draft for \(capture.filename) first." }
        return executionHandoffBlock(for: capture, filesOnly: filesOnly)
    }

    /// Check the result of earlier work. Subsequent instructions may already
    /// be visible in the inspector or on the sheet.
    func executionHandoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if marksStore.isWriting(capture.id), !metadataSaves.hasAdmission(for: capture.id) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if capture.hasAmbiguousCompanions { return "Resolve the file companions for \(capture.filename)." }
        if metadataSaves.interruptedSidecars[capture.id] != nil { return "\(capture.filename). \(InterruptedSidecarWrite.message)" }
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

    /// Submit pending typing and freeze the preceding work before returning
    /// control to the UI. Waiting on a live queue here would include later edits.
    func acceptFileCommand(_ inputs: PhotoFileSelection, transferID: UUID? = nil) {
        let key = ObjectIdentifier(inputs)
        guard metadataSaves.fileCommands[key] == nil else { return }
        let captures = inputs.captures
        for photo in captures { finishMetadataAutosave(for: photo.id) }
        let ids = Set(captures.map(\.id))
        var earlier = selectionMetadataWrites(for: ids)
        let edits = metadataSaves.acceptedEdits.filter { !ids.isDisjoint(with: $0.positions.keys) }
        earlier += ids.compactMap { metadataSaves.sidecarChecks[$0] }
        let files = metadataSaves.fileCommands.values.filter { !ids.isDisjoint(with: $0.selection.captureIDs) }
        let problem = captures.lazy.compactMap { [self] photo -> String? in
            if let issue = selectionHandoffBlock(for: photo) { return issue }
            if hasPendingEditorialPaste(for: photo.id), editorialPastes[photo.id]?.save == nil {
                return "Save the metadata paste for \(photo.filename) first."
            }
            if let draft = draftStore.existingSession(for: photo.id),
               draft.isDirty && (!draft.editsToSave.isEmpty || draft.invalidKeywordInput != nil) {
                return "Save the metadata draft for \(photo.filename) first."
            }
            if marksStore.isWriting(photo.id), metadataSaves.write(for: photo.id) == nil {
                return "Wait for the metadata save for \(photo.filename)."
            }
            return nil
        }.first
        metadataSaves.fileCommands[key] = .init(inputs, transferID: transferID, earlier: earlier, files: files, edits: edits, problem: problem)
    }

    func orderedTransferID(for photo: PhotoCapture) -> UUID? {
        // Only one journal transfer can be active. Other readers of the
        // same photo never confer permission to use a reserved destination.
        metadataSaves.fileCommands.values.first { $0.transferID != nil && $0.selection.contains(photo) }?.transferID
    }

    func awaitEarlierMetadata(for inputs: PhotoFileSelection) async throws {
        guard let command = metadataSaves.fileCommands[ObjectIdentifier(inputs)] else { throw CancellationError() }
        if let problem = command.problem { throw HandoffAdmissionError(reason: problem) }
        for file in command.files {
            await file.wait()
            if let photo = inputs.captures.first(where: { file.failedRenames.contains($0.id) }) {
                throw HandoffAdmissionError(reason: "\(photo.filename). The earlier rename did not finish. Review the name before continuing.")
            }
        }
        for task in command.earlier {
            try Task.checkCancellation()
            await task.value
        }
        for edit in command.edits { await edit.task?.value }
        try Task.checkCancellation()
        // A rejected input (for example an unsaved caption) cannot be
        // presented as the approved version. A partial publication instead
        // needs the per-destination check in executionHandoffBlock.
        var required = command.ids
        for edit in command.edits.reversed() {
            guard let result = edit.result else { throw CancellationError() }
            for outcome in result.outcomes where required.remove(outcome.id) != nil {
                if outcome.status.needsAttention && outcome.status != .partial {
                    throw HandoffAdmissionError(reason: "\(outcome.filename). \(outcome.detail ?? "The metadata save did not finish.")")
                }
            }
        }
    }

    func finishFileCommand(_ inputs: PhotoFileSelection) {
        metadataSaves.fileCommands.removeValue(forKey: ObjectIdentifier(inputs))?.finish()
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
        transferWorkflow.presentedRename?.selection.advance(id, updating: update)
        presentedRenameDraft?.selection?.advance(id, updating: update)
    }

    func advanceHandoffMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        selectionMetadataState.departure?.targets?.advance(id, updating: update)
        metadataSaves.advanceAcceptedCapture(id, updating: update)
        for request in transferWorkflow.previewRequests.values { request.advance(id, updating: update) }
        for request in transferWorkflow.pendingTrash { request.selection.advance(id, updating: update) }
        copyDraft?.selection?.advance(id, updating: update)
        copyDraft?.acceptedInputs?.advance(id, updating: update)
        exports.advance(id, updating: update)
    }

    func checkOriginalsHandoff(_ captures: [PhotoCapture], originalsOnly: ExternalEditorFiles?, accepted: Bool = false) throws {
        for capture in captures {
            // Primary Original can mean a RAW for one photo and a JPEG for the next.
            let types = originalsOnly.map { Set($0.files(for: capture).map(ExportFileType.init)) }
            let block = accepted ? executionHandoffBlock(for: capture, filesOnly: types)
                : deliveryHandoffBlock(for: capture, filesOnly: types)
            if let block {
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
        guard activeTab === tab, tab.canReviewPhotos, !isQuitting else { return "Choose an available folder." }
        guard tab.canWrite else { return "Rename requires a writable local APFS folder." }
        if let draft = dialog { return "Finish or close \(draft.purpose.rawValue) before renaming a photo." }
        guard canOpenHandoff, !hasReviewModal, transferCommitTask == nil, reviewFileReplayID == nil else {
            return "Wait for the current operation to finish before renaming."
        }
        guard operations != nil else { return operationsError ?? "The transfer journal is unavailable." }
        guard captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return XMPStoreError.sourceChanged.localizedDescription }
        // Earlier accepted writes finish before planning. A staged edit still needs a decision.
        return captures.lazy.compactMap { capture -> String? in
            if self.marksStore.isWriting(capture.id)
                || self.draftStore.autosaves[capture.id] != nil { return nil }
            return self.renameDraftBlock(for: capture)
        }.first
    }

    func renameDraftBlock(for capture: PhotoCapture, accepted: Bool = false) -> String? {
        tagSaveIssue ?? (accepted ? executionHandoffBlock(for: capture) : deliveryHandoffBlock(for: capture))
    }
}
