import AppKit
import Foundation
import FrameReviewCore

extension TransferDraft {
    var matchingCopyCaptures: [PhotoCapture] {
        copyOptions.components == .both ? copyCaptures : copyCaptures.filter(copyOptions.includes)
    }
}

extension Workspace {
    var canBeginCopyPhotos: Bool {
        !hasReviewModal && !isQuitting && (dialog?.purpose == .copyPhotos || canBeginDelivery)
    }

    func beginCopyPhotos() {
        guard canBeginCopyPhotos else { return }
        if dialog?.purpose == .copyPhotos {
            presentTransferWindow?(.copyPhotos)
            return
        }
        guard let tab = activeTab else { return }
        let canCopyToSource = tab.canWrite && FileManager.default.isWritableFile(atPath: tab.lease.url.path)
        let draft = TransferDraft(purpose: .copyPhotos, prefix: "", copyCaptures: currentSelection,
                                  canCopyToSource: canCopyToSource)
        draft.source = tab.lease
        let initial = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Edit", completion: .open)
        setCopyPhotoOptions(draft.copyTemplate(saved.copyPhotoOptions ?? initial), for: draft)
        draft.optionsExpanded = draft.copyDestinationRoot == nil || draft.copyIssue != nil
        transferWorkflow.draft = draft
    }

    func setCopyPhotoOptions(_ options: CopyPhotoOptions, for draft: TransferDraft, retryDestination: Bool = false) {
        var options = options
        if !draft.canCopyToSource, !options.destination.usesFolderPicker {
            // A preset for the original folder may contain a dormant subfolder pattern.
            if options.destination == .sourceFolder { options.subfolderPattern = "" }
            options.destination = .chooseEachTime
            draft.primary = nil
        }
        let previous = draft.copyOptions
        draft.copyOptions = options
        if options.destination == .chosenFolder {
            let destinationChanged = previous.destination != .chosenFolder
                || previous.chosenFolderPath != options.chosenFolderPath
            if destinationChanged || (retryDestination && draft.primary == nil) {
                draft.primary = options.chosenFolderPath.flatMap { try? access.restoredDestination(at: $0) }
            }
        } else if previous.destination != options.destination {
            draft.primary = nil
        }
        draft.invalidatePlan()
    }

    /// Resolve typed paths only on submission, never by probing a volume on each keystroke.
    func setCopyParent(_ path: String?, for draft: TransferDraft) {
        guard canEditTransferDraft(draft) else { return }
        var options = draft.copyOptions
        if let path {
            let absolute = (path as NSString).expandingTildeInPath
            guard absolute.hasPrefix("/") else {
                draft.error = "Enter a full folder path or choose a folder."
                return
            }
            options.destination = .chosenFolder
            options.chosenFolderPath = URL(filePath: absolute, directoryHint: .isDirectory).standardizedFileURL.path
        } else {
            options.destination = .sourceSubfolder
            options.chosenFolderPath = nil
        }
        draft.enteredCopyPath = nil
        setCopyPhotoOptions(options, for: draft, retryDestination: true)
    }

    func chooseCopyPhotoFolder(_ draft: TransferDraft) {
        guard draft.purpose == .copyPhotos, canEditTransferDraft(draft) else { return }
        let mode = draft.copyOptions.destination
        let reconnect = draft.copyNeedsDestinationReconnect
        let startingFolder = draft.primary?.url ?? (reconnect ? draft.copyOptions.chosenFolderPath.map {
            URL(filePath: $0, directoryHint: .isDirectory)
        } : draft.source?.url)
        pickFolders(reconnect ? "Reconnect the Copy Photos destination" : "Choose the Copy Photos destination",
                    prompt: reconnect ? "Reconnect" : "Choose Folder", startingAt: startingFolder,
                    transferDraft: draft) { [weak self, weak draft] urls in
            guard let self, let draft, canEditTransferDraft(draft), draft.copyOptions.destination == mode,
                  let url = urls.first else { return }
            let lease = access.authorize(url)
            draft.primary = lease
            draft.enteredCopyPath = nil
            draft.copyOptions.destination = .chosenFolder
            draft.copyOptions.chosenFolderPath = lease.url.path
            draft.invalidatePlan()
        }
    }

    func saveCopyPhotoPreset(_ name: String, from draft: TransferDraft) {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return }
        var presets = saved.copyPhotoPresets ?? []
        if let index = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame }) {
            presets[index].name = label
            presets[index].options = draft.copyOptions
        } else {
            presets.append(CopyPhotoPreset(name: label, options: draft.copyOptions))
        }
        saved.copyPhotoPresets = presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        saveWorkspace()
    }

    func loadCopyPhotoPreset(_ preset: CopyPhotoPreset, in draft: TransferDraft) {
        if preset.options.destination == .chooseEachTime { draft.primary = nil }
        setCopyPhotoOptions(draft.copyTemplate(preset.options), for: draft, retryDestination: true)
    }

    func deleteCopyPhotoPreset(_ preset: CopyPhotoPreset) {
        saved.copyPhotoPresets?.removeAll { $0.id == preset.id }
        saveWorkspace()
    }

    func copyMetadataNamingVariables(for options: CopyPhotoOptions) -> Set<String> {
        guard let template = try? copyMetadataTemplate(for: options) else { return [] }
        return MetadataTemplatePreparation(template).referencedVariables.intersection(CopyPhotoOptions.supportedMetadataNamingVariables)
    }

    func copyMetadataTemplate(for options: CopyPhotoOptions) throws -> CaptionTemplate? {
        guard options.applyTemplate else { return nil }
        return try templateLibrary.resolveCaptionTemplate(id: options.captionTemplateID)
    }

    func copyMetadataCompatibilityIssue(for options: CopyPhotoOptions) -> String? {
        do {
            guard let template = try copyMetadataTemplate(for: options) else { return nil }
            return template.validationError?.localizedDescription ?? MetadataTemplatePreparation(template).compatibilityIssue
        } catch {
            return error.localizedDescription
        }
    }

    func previewCopyPhotos(
        _ draft: TransferDraft, operations: FileOperations, collisionOverride: CopyPhotoCollision? = nil,
        copyWhenReady: Bool = false
    ) -> Task<Void, Never>? {
        guard dialog === draft, let root = draft.copyDestinationRoot, let source = draft.source else { return nil }
        let options = draft.copyOptions
        if copyWhenReady {
            guard options == options.copyOnly, collisionOverride == nil, draft.copyIssue == nil else { return nil }
        }
        let writePolicy = preferences.metadataWriteMode
        let embedsSavedXMP = options.embedSavedXMP ?? writePolicy.embedsJPEG
        let run = MetadataTemplateRun(date: draft.namingDate, timeZone: draft.namingTimeZone, slug: options.slug)
        let templateName: String?
        let metadata: MetadataTemplatePreparation?
        do {
            if let template = try copyMetadataTemplate(for: options) {
                if let invalid = template.validationError { throw invalid }
                let preparation = MetadataTemplatePreparation(template)
                if let issue = preparation.inputIssue(slug: options.slug) { throw HandoffAdmissionError(reason: issue) }
                templateName = templateLibrary.captionTemplateName(id: options.captionTemplateID)
                metadata = preparation.hasWork ? preparation : nil
            } else {
                templateName = nil
                metadata = nil
            }
        } catch {
            draft.error = error.localizedDescription
            return nil
        }
        let policy: PhotoCopyCollisionPolicy = switch collisionOverride ?? options.collision {
        case .review: .review
        case .skip: .skip
        case .unique: .unique
        }
        return draft.preparePreview { [self] request in
            defer { withExtendedLifetime([source, root]) {} }
            var captures = draft.matchingCopyCaptures
            if needsDeliveryMetadataWait(for: captures) {
                draft.waitingForCopyMetadata = true
                defer { if draft.isCurrentPreview(request) { draft.waitingForCopyMetadata = false } }
                try await awaitMetadataForDelivery(captures)
                captures = draft.matchingCopyCaptures
            }
            if let block = copyJPEGDeliveryBlock(captures, options: options, embedsSavedXMP: embedsSavedXMP) {
                throw HandoffAdmissionError(reason: block)
            }
            let subfolder = try options.destinationSubfolder(on: run.date, timeZone: run.timeZone)
            let places: MetadataTemplatePlaces? = if let metadata {
                try await prepareMetadataTemplatePlaces(metadata, for: captures)
            } else {
                nil
            }
            let worker = Task.detached(priority: .utility) { [captures] in
                try Self.copyPhotoGroups(captures, options: options, metadata: metadata, run: run,
                                         places: places, writePolicy: writePolicy)
            }
            let (groups, locationWarning) = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try Task.checkCancellation()
            let preview = try await operations.previewPhotoCopy(
                groups: groups, destination: root.url, subfolder: subfolder, conflicts: policy
            )
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.copyOptions == options,
                  draft.copyDestinationRoot === root, self.preferences.metadataWriteMode == writePolicy else { return }
            guard draft.matchingCopyCaptures == captures else { throw HandoffAdmissionError(reason: Self.copyMetadataChanged) }
            if let block = copyJPEGDeliveryBlock(captures, options: options, embedsSavedXMP: embedsSavedXMP) {
                throw HandoffAdmissionError(reason: block)
            }
            draft.copyPreview = preview
            draft.reviewedCopyCaptures = captures
            draft.reviewedCopyWritePolicy = writePolicy
            draft.previewCaptionTemplateName = templateName
            draft.previewCaptionTemplateHasChanges = groups.contains { $0.metadata != nil }
            draft.copyTemplateGPSFields = metadata?.requestedGPSFields ?? []
            draft.copyTemplateLocationWarning = locationWarning
            // The initial Copy action authorizes a clean plan only. Conflict resolution always
            // returns to review, and the normal admission checks still run just before writing.
            if copyWhenReady, preview.nameConflicts.isEmpty, preview.skippedGroups.isEmpty,
               !preview.items.isEmpty, preview.items.allSatisfy({ $0.metadataIssue == nil }) {
                _ = commitTransfer(draft)
            }
        }
    }

    func commitCopyPhotos(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let preview = draft.copyPreview, preview.nameConflicts.isEmpty,
              !preview.items.isEmpty, draft.copyDestinationRoot != nil else { return nil }
        let captures = draft.matchingCopyCaptures
        guard needsDeliveryMetadataWait(for: captures) else {
            return confirmCopyPhotos(draft, operations: operations)
        }
        draft.committing = true
        draft.waitingForCopyMetadata = true
        draft.error = nil
        let wait = Task {
            do {
                defer {
                    draft.copyMetadataWait = nil
                    draft.waitingForCopyMetadata = false
                    draft.committing = false
                }
                try await awaitMetadataForDelivery(captures)
            } catch {
                if !Task.isCancelled { draft.error = error.localizedDescription }
                return
            }
            guard !isQuitting, dialog === draft else { return }
            await confirmCopyPhotos(draft, operations: operations)?.value
        }
        draft.copyMetadataWait = wait
        return wait
    }

    private static let copyMetadataChanged = "Metadata changed. Review the copy plan again."

    private func confirmCopyPhotos(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let preview = draft.copyPreview, preview.nameConflicts.isEmpty,
              !preview.items.isEmpty, let root = draft.copyDestinationRoot else { return nil }
        if let policy = draft.reviewedCopyWritePolicy, policy != preferences.metadataWriteMode {
            draft.invalidatePlan()
            draft.error = "Metadata settings changed. Review the copy plan again."
            return nil
        }
        let captures = draft.matchingCopyCaptures
        guard draft.reviewedCopyCaptures == captures else {
            draft.invalidatePlan()
            draft.error = Self.copyMetadataChanged
            return nil
        }
        let options = draft.copyOptions
        let embedsSavedXMP = options.embedSavedXMP ?? preferences.metadataWriteMode.embedsJPEG
        if let block = copyJPEGDeliveryBlock(captures, options: options, embedsSavedXMP: embedsSavedXMP)
            ?? copyPlanBlock(for: preview) {
            draft.error = block
            return nil
        }
        draft.committing = true
        draft.error = nil
        let action: PhotoCopyFinishAction? = switch draft.copyOptions.completion {
        case .none: nil
        case .open: .open
        case .reveal: .reveal
        }
        let task = Task {
            defer {
                let admitted = !handoffAdmissionCaptureIDs.isEmpty
                releaseHandoffAdmission()
                draft.committing = false
                transferWorkflow.commitTask = nil
                if admitted && transferTask == nil { refreshHistory() }
            }
            do {
                let job = try await operations.confirmPhotoCopy(preview, after: action) { @MainActor in
                    // Consume an in-flight history refresh before freezing the projection through launch.
                    while let refresh = self.historyTask { await refresh.value }
                    try Task.checkCancellation()
                    guard self.dialog === draft else { throw CancellationError() }
                    if let policy = draft.reviewedCopyWritePolicy, policy != self.preferences.metadataWriteMode {
                        throw HandoffAdmissionError(reason: "Metadata settings changed. Review the copy plan again.")
                    }
                    guard draft.matchingCopyCaptures == captures else {
                        draft.invalidatePlan()
                        throw HandoffAdmissionError(reason: Self.copyMetadataChanged)
                    }
                    if let block = self.copyJPEGDeliveryBlock(captures, options: options, embedsSavedXMP: embedsSavedXMP) {
                        throw HandoffAdmissionError(reason: block)
                    }
                    try self.admitHandoff(captures, copyPlan: preview)
                }
                let destination = FolderLease.reusing(root, for: preview.destination)
                let locationWarning = draft.copyTemplateLocationWarning
                guard startConfirmedTransfer(draft, job: job, copyDestination: destination) != nil else { return }
                if let locationWarning {
                    recordJobLog(jobID: job.id, workflow: .copyPhotos, severity: .warning, step: "Template GPS",
                                 message: locationWarning, affectedPath: destination.url.path)
                }
                saved.copyPhotoOptions = draft.storedCopyOptions
                saveWorkspace()
            } catch {
                draft.error = error.localizedDescription
            }
        }
        transferWorkflow.commitTask = task
        return task
    }

    func finishCopyPhotos(at destination: FolderLease, action: PhotoCopyFinishAction) {
        switch action {
        case .open:
            access.remember(destination, asRecent: true)
            addTab(destination)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([destination.url])
        }
    }

    private func copyJPEGDeliveryBlock(_ captures: [PhotoCapture], options: CopyPhotoOptions, embedsSavedXMP: Bool) -> String? {
        captures.lazy.compactMap { capture in
            self.deliveryHandoffBlock(for: capture) ?? (options.deliversJPEG(capture)
                ? self.jpegDeliveryBlock(for: capture, embedsSavedXMP: embedsSavedXMP) : nil)
        }.first
    }

    func jpegDeliveryBlock(for capture: PhotoCapture, embedsSavedXMP: Bool) -> String? {
        guard let issue = metadataEmbeddingIssue(for: capture, format: .jpeg),
              issue.publicationUncertain || !embedsSavedXMP else { return nil }
        return issue.message
    }

    nonisolated private static func copyPhotoGroups(
        _ captures: [PhotoCapture], options: CopyPhotoOptions, metadata: MetadataTemplatePreparation?, run: MetadataTemplateRun,
        places: MetadataTemplatePlaces?, writePolicy: MetadataWritePolicy
    ) throws -> ([PhotoCopyGroup], String?) {
        let usesSequence = metadata?.requiredVariables.contains("sequence") == true
        var summary = IngestLocationSummary()
        var warnings = TemplateLocationWarnings()
        let groups = try captures.enumerated().map { offset, capture in
            try Task.checkCancellation()
            let sequence = usesSequence ? try options.sequenceValue(at: offset) : nil
            let prepared = try metadata?.prepare(capture, run: run, sequence: sequence, report: places?.reports[capture.id],
                                                 locations: places?.results, summary: &summary)
            if let prepared { warnings.record(prepared.unresolved) }
            let patch = prepared?.patch
            let selection = options.components
            let members = capture.files.filter { file in
                switch file.kind {
                case .raw, .adjustment: selection != .jpegOnly
                case .raster: selection != .rawOnly
                case .audio: options.includeAudio
                case .xmp: patch == nil
                }
            }
            let urls = members.map(\.url)
            let metadata = patch.map { patch in
                return PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: patch, writePolicy: writePolicy)
            }
            let hasOutputXMP = metadata != nil || members.contains { $0.kind == .xmp }
            return PhotoCopyGroup(
                files: urls,
                outputStem: try options.outputStem(original: capture.storageStem, on: run.date, offset: offset, timeZone: run.timeZone),
                metadata: metadata,
                expectedNoSidecar: hasOutputXMP ? nil : capture.sidecar,
                reviewedCapture: capture,
                embedSavedJPEG: hasOutputXMP && options.deliversJPEG(capture) && (options.embedSavedXMP ?? writePolicy.embedsJPEG)
            )
        }
        return (groups, warnings.message(lookupAllowed: places?.lookupAllowed == true, results: places?.results))
    }
}
