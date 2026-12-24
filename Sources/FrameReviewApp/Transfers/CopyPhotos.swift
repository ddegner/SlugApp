import AppKit
import Foundation
import FrameReviewCore

extension CopyDraft {
    var matchingCopyCaptures: [PhotoCapture] {
        copyOptions.components == .both ? copyCaptures : copyCaptures.filter(copyOptions.includes)
    }
}

extension Workspace {
    var canBeginCopyPhotos: Bool { copyPhotosAction(in: activeReviewMode).isEnabled }

    func beginCopyPhotos(in mode: ReviewMode? = nil) {
        copyPhotosAction(in: mode ?? activeReviewMode).perform()
    }

    func copyPhotosAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard !hasReviewModal, !isQuitting else { return .unavailable }
        if copyDraft != nil {
            return .init(isEnabled: true) { self.presentTransferWindow?(.copyPhotos) }
        }
        guard let tab = activeTab, let photos = deliverySelection(in: mode) else { return .unavailable }
        let source = tab.lease
        let canWrite = tab.canWrite
        return .init(isEnabled: true) {
            guard self.dialog == nil, !self.isQuitting else { return }
            let selection = PhotoFileSelection(photos, lease: source)
            let canCopyToSource = canWrite && FileManager.default.isWritableFile(atPath: source.url.path)
            let draft = CopyDraft(selection: selection, canCopyToSource: canCopyToSource)
            let initial = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: "Edit", completion: .open)
            self.setCopyPhotoOptions(draft.copyTemplate(self.saved.copyPhotoOptions ?? initial), for: draft)
            self.transferWorkflow.draft = draft
        }
    }

    func setCopyPhotoOptions(_ options: CopyPhotoOptions, for draft: CopyDraft, retryDestination: Bool = false) {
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
    func setCopyParent(_ path: String?, for draft: CopyDraft) {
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

    func chooseCopyPhotoFolder(_ draft: CopyDraft) {
        guard canEditTransferDraft(draft) else { return }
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

    func saveCopyPhotoPreset(_ name: String, from draft: CopyDraft) {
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

    func loadCopyPhotoPreset(_ preset: CopyPhotoPreset, in draft: CopyDraft) {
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

    func previewCopyPhotos(_ draft: CopyDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let root = draft.copyDestinationRoot, let source = draft.source else { return nil }
        let options = draft.copyOptions
        let writePolicy = preferences.metadataWriteMode
        let order = preferences.metadataReadOrder
        let embedsSavedXMP = options.embedSavedXMP ?? writePolicy.embedsDevelopedImage
        let run = MetadataTemplateRun(date: draft.namingDate, timeZone: draft.namingTimeZone, slug: options.slug)
        let templateName: String?
        let metadata: MetadataTemplatePreparation?
        do {
            if let template = try copyMetadataTemplate(for: options) {
                if let invalid = template.validationError { throw invalid }
                var preparation = MetadataTemplatePreparation(template)
                preparation.readOrder = order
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
        let policy: PhotoCopyCollisionPolicy = switch options.collision {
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
            let (groups, locationWarning) = try await Self.copyPhotoGroups(
                captures, options: options, metadata: metadata, run: run, places: places, writePolicy: writePolicy
            )
            try Task.checkCancellation()
            let preview = try await operations.previewPhotoCopy(
                groups: groups, destination: root.url, subfolder: subfolder, conflicts: policy,
                jobID: draft.acceptedAction?.id ?? request
            )
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.copyOptions == options,
                  draft.copyDestinationRoot === root else { return }
            draft.review = ReviewedCopy(
                preview: preview, captures: captures, root: root, options: options, embedsSavedXMP: embedsSavedXMP,
                template: .init(name: templateName, hasChanges: groups.contains { $0.metadata != nil }),
                gpsFields: metadata?.requestedGPSFields ?? [], locationWarning: locationWarning
            )
        }
    }

    private static let copyOptionsChanged = "Copy settings changed."
    private static let copyMetadataChanged = "Metadata changed."

    func commitCopyPhotos(_ draft: CopyDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, let review = draft.review, review.canCommit else { return nil }
        guard review.matches(draft) else {
            draft.invalidatePlan()
            draft.error = Self.copyOptionsChanged
            return nil
        }
        let preview = review.preview
        let captures = review.captures
        let options = review.options
        let storedOptions = draft.storedCopyOptions
        draft.committing = true
        draft.error = nil
        draft.waitingForCopyMetadata = needsDeliveryMetadataWait(for: captures)
        let action: PhotoCopyFinishAction? = switch options.completion {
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
                if draft.waitingForCopyMetadata {
                    defer { draft.waitingForCopyMetadata = false }
                    try await awaitMetadataForDelivery(captures)
                    guard !isQuitting, dialog === draft, draft.review != nil else { return }
                }
                let job = try await operations.confirmPhotoCopy(preview, after: action) { @MainActor in
                    // Consume an in-flight history refresh before freezing the projection through launch.
                    while let refresh = self.historyTask { await refresh.value }
                    try Task.checkCancellation()
                    guard self.dialog === draft else { throw CancellationError() }
                    guard review.matches(draft) else {
                        draft.invalidatePlan()
                        throw HandoffAdmissionError(reason: Self.copyOptionsChanged)
                    }
                    guard draft.matchingCopyCaptures == captures else {
                        draft.invalidatePlan()
                        throw HandoffAdmissionError(reason: Self.copyMetadataChanged)
                    }
                    if let block = self.copyJPEGDeliveryBlock(captures, options: options, embedsSavedXMP: review.embedsSavedXMP) {
                        throw HandoffAdmissionError(reason: block)
                    }
                    if let block = self.copyPlanBlock(for: preview) { throw HandoffAdmissionError(reason: block) }
                    self.transferWorkflow.admit(captures)
                }
                let destination = FolderLease.reusing(review.root, for: preview.destination)
                let locationWarning = review.locationWarning
                guard startConfirmedTransfer(draft, job: job, copyDestination: destination) != nil else { return }
                if let locationWarning {
                    recordJobLog(jobID: job.id, workflow: .copyPhotos, severity: .warning, step: "Template GPS",
                                 message: locationWarning, affectedPath: destination.url.path)
                }
                saved.copyPhotoOptions = storedOptions
                saveWorkspace()
            } catch {
                if !Task.isCancelled { draft.error = error.localizedDescription }
            }
        }
        transferWorkflow.commitTask = task
        return task
    }

    func finishCopyPhotos(at destination: FolderLease, action: PhotoCopyFinishAction) {
        switch action {
        case .open:
            addTab(destination, reference: access.remember(destination, asRecent: true), activateTab: false)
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

    @concurrent nonisolated private static func copyPhotoGroups(
        _ captures: [PhotoCapture], options: CopyPhotoOptions, metadata: MetadataTemplatePreparation?, run: MetadataTemplateRun,
        places: MetadataTemplatePlaces?, writePolicy: MetadataWritePolicy
    ) async throws -> ([PhotoCopyGroup], String?) {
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
                case .raw, .adjustment: selection != .jpegOnly && selection != .developedOnly
                case .raster: selection != .rawOnly
                case .audio: options.includeAudio
                case .xmp: patch == nil
                }
            }
            let urls = members.map(\.url)
            let metadata = patch.map { patch in
                return PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: patch,
                                         writePolicy: writePolicy, readOrder: metadata?.readOrder ?? .default)
            }
            let hasOutputXMP = metadata != nil || members.contains { $0.kind == .xmp }
            return PhotoCopyGroup(
                files: urls,
                outputStem: try options.outputStem(original: capture.storageStem, on: run.date, offset: offset, timeZone: run.timeZone),
                metadata: metadata,
                expectedNoSidecar: hasOutputXMP ? nil : capture.reviewSidecar,
                reviewedCapture: capture,
                embedSavedJPEG: hasOutputXMP && options.deliversJPEG(capture) && (options.embedSavedXMP ?? writePolicy.embedsDevelopedImage)
            )
        }
        return (groups, warnings.message(lookupAllowed: places?.lookupAllowed == true, results: places?.results))
    }
}
