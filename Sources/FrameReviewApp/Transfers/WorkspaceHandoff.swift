import Foundation
import FrameReviewCore

struct HandoffAdmissionError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

extension Workspace {
    var handoffAdmissionCaptureIDs: Set<String> { transferWorkflow.admittedCaptureIDs }

    /// Inspect earlier removals at acceptance only. Later jobs may already
    /// have hidden these photos by the time this command executes.
    func pendingMutationBlock(for id: String) -> String? {
        if reviewHistoryBlocksWrites(to: id) { return "Wait for Undo or Redo to finish." }
        if transferWorkflow.fileJobs.contains(where: { $0.trash?.captureIDs.contains(id) == true }) {
            return "Wait for Move to Trash to finish."
        }
        if catalogDelivery.containsPendingPhoto(id) { return "Wait for the Capture One catalog handoff to finish." }
        if metadataSaves.fileCommands.values.contains(where: { $0.access == .removal && $0.includes(id) }) {
            return "Wait for the move to finish."
        }
        return nil
    }

    func deliverySelection(in mode: ReviewMode, loadingHistory: Bool = false) -> [PhotoCapture]? {
        let captures = fileTargets(in: mode)
        guard !isQuitting, !hasReviewModal, canOpenHandoff, !captures.isEmpty, captures.allSatisfy({
            !$0.hasAmbiguousCompanions && pendingMutationBlock(for: $0.id) == nil
                && transferBlock(for: $0, afterAcceptedCommands: true, loadingHistory: loadingHistory) == nil
        }) else { return nil }
        return captures
    }

    var canUseFileWorker: Bool { exports.applicationMoveTask == nil && allowsExportAlongsideTransfer }

    var canOpenHandoff: Bool {
        dialog == nil && activeTab?.isLoading == false && canUseFileWorker
            && transferWorkflow.commitTask == nil && captureOneCatalogStatus == nil
    }

    var allowsExportAlongsideTransfer: Bool {
        guard transferTask != nil else { return true }
        if metadataSaves.fileCommands.values.contains(where: { $0.access == .journal }) { return true }
        guard let job = currentJobSummary else { return false }
        return job.isIngest && transferReservations?[job.id] != nil
    }

    func deliveryHandoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if selectionMetadataWriteInProgress(for: capture) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if let block = unsubmittedProblem(for: capture) { return block }
        if marksStore.isWriting(capture.id) { return "Wait for the metadata save for \(capture.filename)." }
        if draftStore.draft(for: capture.id)?.isDirty == true { return "Save the metadata draft for \(capture.filename) first." }
        return executionHandoffBlock(for: capture, filesOnly: filesOnly)
    }

    /// Check the result of earlier work. Subsequent instructions may already
    /// be visible in the inspector or on the sheet.
    func executionHandoffBlock(for capture: PhotoCapture, filesOnly: Set<ExportFileType>? = nil) -> String? {
        if hasUnorderedWrite(for: capture.id) {
            return "Wait for the metadata save for \(capture.filename)."
        }
        if capture.hasAmbiguousCompanions { return "Resolve the file companions for \(capture.filename)." }
        if filesOnly?.contains(.xmp) != false, metadataSaves.interruptedSidecars[capture.id] != nil {
            return "\(capture.filename). \(InterruptedSidecarWrite.message)"
        }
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

    /// File lists protect the supplied members, including a lone sidecar.
    /// Filter by name before resolving parent aliases in a large open folder.
    func matchingMembers(of files: [URL]) -> (PhotoCapture) -> Bool {
        func key(_ value: String) -> String { PhotoLibrary.identifierComponent(value, caseSensitive: false) }
        let names = Set(files.map { key($0.lastPathComponent) })
        let paths = Set(files.map { key(PhotoLibrary.resolvedMemberURL($0).path) })
        return { photo in
            photo.files.contains { file in
                names.contains(key(file.url.lastPathComponent)) && paths.contains(key(PhotoLibrary.resolvedMemberURL(file.url).path))
            }
        }
    }

    func reviewedSources(for files: [URL]) -> [PhotoCapture] {
        guard !files.isEmpty else { return [] }
        let matches = matchingMembers(of: files)
        var seen = Set<String>()
        var photos = [PhotoCapture]()
        func consider(_ photo: PhotoCapture) {
            if !seen.contains(photo.id), matches(photo) {
                seen.insert(photo.id)
                photos.append(photo)
            }
        }
        for tab in tabs { for photo in tab.captures { consider(photo) } }
        for edit in metadataSaves.acceptedEdits { for photo in edit.captures { consider(photo) } }
        return photos
    }

    /// Submit pending typing and freeze the preceding work before returning
    /// control to the UI. Waiting on a live queue here would include later edits.
    func acceptFileCommand(
        _ inputs: PhotoFileSelection, transferID: UUID? = nil,
        access: MetadataSaveCoordinator.FileCommand.Access = .read, roots: [URL] = [], explicitFiles: Bool = false
    ) {
        let key = ObjectIdentifier(inputs)
        precondition(metadataSaves.fileCommands[key] == nil)
        let captures = inputs.captures
        var ids = Set(captures.map(\.id))
        if !roots.isEmpty {
            ids.formUnion(reservedMetadataPhotoIDs.filter { id in
                roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
            })
        }
        let readsMetadata = access.pairedJPEG == nil && access != .editorialSnapshot
        if readsMetadata {
            for id in draftStore.pendingAutosaveIDs where ids.contains(id) { finishMetadataAutosave(for: id) }
        } else if let pairedJPEG = access.pairedJPEG {
            for photo in captures where preferences.metadataWriteMode.requestsProjection(of: reviewSource(photo, pairedJPEG: pairedJPEG), in: photo) {
                finishMetadataAutosave(for: photo.id)
            }
        }
        let earlier = readsMetadata ? selectionMetadataWrites(for: ids) + ids.compactMap { metadataSaves.sidecarChecks[$0] } : []
        let files = metadataSaves.fileCommands.values.filter { file in
            (access == .journal && file.access == .journal) || ids.contains(where: file.includes) || file.selection.captureIDs.contains { id in
                roots.contains { PhotoLibrary.captureID(id, isWithin: $0) }
            }
        }
        // Finder and Continue supply individual files. Only final conflict choices identify removals.
        var problem = ids.lazy.compactMap { self.pendingMutationBlock(for: $0) }.first
        if problem == nil, readsMetadata && !explicitFiles {
            problem = captures.lazy.compactMap { self.unsubmittedProblem(for: $0) }.first
        }
        if explicitFiles, let photo = captures.first(where: { hasUnorderedWrite(for: $0.id) }) {
            problem = "Wait for the metadata save for \(photo.filename)."
        }
        if !roots.isEmpty, problem == nil {
            problem = folderMetadataBlock(for: roots, at: .accepting)
        }
        metadataSaves.fileCommands[key] = .init(inputs, access: access, roots: roots, transferID: transferID,
                                               earlier: earlier, files: files, problem: problem,
                                               explicitFiles: explicitFiles, candidates: metadataSaves.acceptedEdits)
    }

    func hasUnorderedWrite(for id: String) -> Bool {
        marksStore.isWriting(id) && !metadataSaves.hasAdmission(for: id)
    }

    func hasUnsubmittedDraft(for id: String) -> Bool {
        guard let draft = draftStore.existingSession(for: id), draft.isDirty else { return false }
        return !draft.editsToSave.isEmpty || draft.invalidKeywordInput != nil
    }

    private func unappliedMetadataProblem(for photo: PhotoCapture) -> String? {
        if let issue = selectionHandoffBlock(for: photo) { return issue }
        if hasPendingEditorialPaste(for: photo.id), editorialPastes[photo.id]?.save == nil {
            return "Save the metadata paste for \(photo.filename) first."
        }
        return nil
    }

    private func unsubmittedProblem(for photo: PhotoCapture) -> String? {
        if let problem = unappliedMetadataProblem(for: photo) { return problem }
        if hasUnsubmittedDraft(for: photo.id) {
            return "Save the metadata draft for \(photo.filename) first."
        }
        if marksStore.isWriting(photo.id), metadataSaves.write(for: photo.id) == nil {
            return "Wait for the metadata save for \(photo.filename)."
        }
        return nil
    }

    func orderedTransferIDs(for photo: PhotoCapture) -> Set<UUID> {
        Set(metadataSaves.fileCommands.values.compactMap {
            $0.access != .removal && $0.selection.contains(photo) ? $0.transferID : nil
        })
    }

    func awaitEarlierMetadata(for inputs: PhotoFileSelection) async throws {
        guard let command = metadataSaves.fileCommands[ObjectIdentifier(inputs)] else { throw CancellationError() }
        if let problem = command.problem { throw HandoffAdmissionError(reason: problem) }
        for file in command.files {
            try Task.checkCancellation()
            await file.wait()
            if let photo = inputs.captures.first(where: { file.failedRenames.contains($0.id) }) {
                throw HandoffAdmissionError(reason: "\(photo.filename). The earlier rename did not finish. Review the name before continuing.")
            }
        }
        if let original = command.explicitSources, original != inputs.captures.map(\.primary.url) {
            throw HandoffAdmissionError(reason: "A supplied file moved. Check the source files before continuing.")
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
        if let pairedJPEG = command.access.pairedJPEG {
            for photo in inputs.captures {
                let image = reviewSource(photo, pairedJPEG: pairedJPEG)
                if let issue = marksStore.entry(for: photo.id).failedWrites[image.url] {
                    throw HandoffAdmissionError(reason: issue.message)
                }
                let last = command.edits.last { $0.writes(image, in: photo) }
                if let outcome = last?.result?.outcomes.first(where: { $0.id == photo.id }),
                   outcome.files.first(where: { $0.url == image.url })?.outcome != .verified {
                    throw HandoffAdmissionError(reason: "Couldn’t confirm the metadata for \(image.url.lastPathComponent).")
                }
                guard image.isCurrent() else { throw FileOperationError.changed(image.url) }
            }
            return
        }
        var required = command.ids
        if !command.roots.isEmpty {
            for edit in command.edits { required.formUnion(edit.positions.keys.filter { command.includes($0) }) }
        }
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
        transferWorkflow.pendingDrop?.advance(id, updating: update)
        presentedRenameDraft?.selection?.advance(id, updating: update)
    }

    func advanceHandoffMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        selectionMetadataState.departure?.targets?.advance(id, updating: update)
        metadataSaves.advanceAcceptedCapture(id, updating: update)
        for command in metadataSaves.fileCommands.values { command.selection.advance(id, updating: update) }
        copyDraft?.selection?.advance(id, updating: update)
        printLayout.selection?.inputs.advance(id, updating: update)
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

    func canRenamePreviewPhoto(_ photo: PhotoCapture, in tab: ReviewTab) -> Bool {
        tab.isCandidate(photo, in: tab.previewMode) && renameProblem(for: [photo], in: tab) == nil
    }

    var canRename: Bool { renameSelectionProblem == nil }

    var renameSelectionProblem: String? { renameSelectionProblem(in: activeReviewMode) }

    func renameSelectionProblem(in mode: ReviewMode) -> String? {
        guard let tab = activeTab else { return "Select photos to rename." }
        return renameProblem(for: fileTargets(in: mode), in: tab)
    }

    func renameProblem(for captures: [PhotoCapture], in tab: ReviewTab) -> String? {
        guard !captures.isEmpty else { return "Select photos to rename." }
        guard activeTab === tab, tab.canReviewPhotos, !isQuitting else { return "Choose an available folder." }
        guard tab.canWrite else { return "Rename requires a writable local APFS folder." }
        if let draft = dialog { return "Finish or close \(draft.purpose.rawValue) before renaming a photo." }
        guard canOpenHandoff, !hasReviewModal, reviewFileReplayID == nil else {
            return "Wait for the current operation to finish before renaming."
        }
        guard operations != nil else { return operationsError ?? "The transfer journal is unavailable." }
        guard captures.allSatisfy({ tab.byID[$0.id] == $0 }) else { return XMPStoreError.sourceChanged.localizedDescription }
        // Earlier accepted writes finish before planning. A staged edit still needs a decision.
        return captures.lazy.compactMap { capture -> String? in
            if let block = self.pendingMutationBlock(for: capture.id) ?? self.transferBlock(for: capture, afterAcceptedCommands: true) {
                return block
            }
            if let block = self.unappliedMetadataProblem(for: capture) { return block }
            if self.marksStore.isWriting(capture.id) || self.draftStore.autosaves[capture.id] != nil
                || !self.orderedTransferIDs(for: capture).isEmpty { return nil }
            return self.renameDraftBlock(for: capture)
        }.first
    }

    func renameDraftBlock(for capture: PhotoCapture, accepted: Bool = false) -> String? {
        tagSaveIssue ?? (accepted ? executionHandoffBlock(for: capture) : deliveryHandoffBlock(for: capture))
    }
}
