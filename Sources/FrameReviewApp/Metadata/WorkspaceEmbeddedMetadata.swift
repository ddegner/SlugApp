import Foundation
import FrameReviewCore
import os

extension MetadataEmbeddingFormat {
    var commandTitle: String { "Embed Saved Metadata in \(rawValue)s…" }
    var confirmationTitle: String { "Embed Saved Metadata in \(rawValue)s?" }
}

struct MetadataEmbeddingRequest {
    let format: MetadataEmbeddingFormat
    let tabID: UUID
    let window: ReviewWindow
    let selectionIDs: [String]
    let captures: [PhotoCapture]

    var scopeText: String {
        let count = captures.count
        let scope = "Write saved ratings, color labels, and editorial metadata into \(count) selected \(format.rawValue)\(count == 1 ? "" : "s")."
        let skipped = selectionIDs.count - count
        let remaining = skipped > 0 ? " \(skipped) selected frame\(skipped == 1 ? " has" : "s have") no \(format.rawValue)." : ""
        let compatibility = switch format {
        case .arw: " Each ARW must use a verified Sony camera layout."
        case .cr3: " Each CR3 must use a verified EOS R or EOS R6 Mark III layout."
        case .nef: " Each NEF must have an existing writable XMP packet in a verified Nikon camera layout."
        case .cr2: " Each CR2 must be a standard full RAW from a Canon EOS 5D Mark IV with a writable XMP packet."
        case .orf: " Each ORF must be a normal RAW from an OM-1 with a writable XMP packet."
        case .pef: " Each PEF must be a standard 14-bit RAW from a Pentax K-3 Mark III."
        default: ""
        }
        return scope + compatibility + remaining + " The XMP sidecars stay with the photos."
    }
}

struct MetadataEmbeddingProgress {
    let jobID: UUID
    let tabID: UUID
    let format: MetadataEmbeddingFormat
    let destination: String
    let total: Int
    var processed = 0
    var verified = 0
    var stopRequested = false

    var taskID: String { jobID.uuidString }

    var jobStatus: JobStatus {
        JobStatus(id: jobID, workflow: .embedMetadata, phase: stopRequested ? .stopping : .running,
                  progress: .init(completed: verified, total: total), destination: destination,
                  message: stopRequested ? "Finishing the current file." : "Writing saved metadata to \(format.rawValue) files.",
                  canStop: !stopRequested && processed < total)
    }
}

struct MetadataEmbeddingRefresh {
    let staged = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
    var deferredTabs: Set<UUID> = []
}

struct MetadataEmbeddingIssue: Equatable {
    let message: String
    let publicationUncertain: Bool
}

struct InterruptedMetadataEmbedding {
    let record: PendingMetadataEmbedding
    let canRetry: Bool
    var canEmbedSavedMetadata = false
}

struct MetadataProjectionOutcome: Sendable {
    let capture: PhotoCapture
    let problem: String?
    var usedSidecarFallback = false
}

struct ImageOnlyMetadataWriteFailure: LocalizedError {
    let problem: String
    let publicationPossible: Bool

    var errorDescription: String? { problem }
}

extension Workspace {
    static let metadataInspectionMessage = "Checking interrupted metadata writes. Try again in a moment."

    func canEmbedMetadata(in format: MetadataEmbeddingFormat) -> Bool {
        guard let tab = activeTab, !tab.isLoading, tab.canWrite, !runningTransfer,
              metadataEmbeddingProgress == nil else { return false }
        var found = false
        for id in tab.selection where tab.position[id] != nil {
            guard let capture = tab.byID[id], format.member(of: capture) != nil else { continue }
            guard canEmbedMetadata(for: capture, in: tab) else { return false }
            found = true
        }
        return found
    }

    func requestMetadataEmbedding(in format: MetadataEmbeddingFormat) {
        guard canEmbedMetadata(in: format), !hasReviewModal, let tab = activeTab else { return }
        let selection = currentSelection
        let window = keyReviewWindow
        if window == .contactSheet && contactSheetWindow?.isVisible != true { showGrid() }
        metadataEmbeddingRequest = MetadataEmbeddingRequest(
            format: format, tabID: tab.id, window: window, selectionIDs: selection.map(\.id),
            captures: selection.filter { format.member(of: $0) != nil }
        )
    }

    @discardableResult
    func embedMetadata(_ request: MetadataEmbeddingRequest) -> Task<Void, Never>? {
        guard canEmbedMetadata(in: request.format), let tab = activeTab, tab.id == request.tabID,
              currentSelection.map(\.id) == request.selectionIDs,
              request.captures.allSatisfy({ tab.byID[$0.id] == $0 }) else {
            metadataEmbeddingRequest = nil
            notice = "The selected files changed. Review the selection and reopen the Embed Saved Metadata command."
            return nil
        }
        let lease = tab.lease
        let ids = request.captures.map(\.id)
        guard !ids.isEmpty else { return nil }
        let progress = MetadataEmbeddingProgress(jobID: UUID(), tabID: tab.id, format: request.format,
                                                 destination: lease.url.path, total: ids.count)
        let taskID = progress.taskID
        marksStore.beginWrites(ids)
        for id in ids { metadataWriteGeneration[id, default: 0] += 1 }
        metadataEmbeddingProgress = progress
        startMetadataJobProgress(progress.jobID)
        recordJobLog(jobID: progress.jobID, workflow: .embedMetadata, step: "Started",
                     message: "Embedding saved metadata in \(progress.total) \(request.format.rawValue) files.",
                     affectedPath: progress.destination)
        metadataEmbeddingRequest = nil
        let history = beginMetadataReviewAction("metadata embedding on \(ids.count) \(ids.count == 1 ? "photo" : "photos")",
                                                captures: request.captures, lease: lease)
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataEmbeddingProgress = nil
                stopMetadataJobProgress(progress.jobID)
                focusedMetadataWrites.removeValue(forKey: taskID)
                marksStore.endWrites(ids)
                loadFocusedMetadata()
            }
            var written = 0
            var unchanged = 0
            var firstFailure: String?
            var publicationUncertain = false
            await prepareArrangementForEmbedding(in: tab, lease: lease)
            for capture in request.captures {
                guard !Task.isCancelled, metadataEmbeddingProgress?.stopRequested != true else { break }
                guard let file = request.format.member(of: capture) else { continue }
                do {
                    let priorIssue = metadataEmbeddingIssue(for: capture, format: request.format)
                    let savedVersion = try await metadata.read(capture.sidecar).version
                    let updated = try await embedSavedMetadata(from: capture, in: file, tab: tab, lease: lease, recordingChanges: history.recorder)
                    if try await retireVerifiedMetadataReceipts(
                           for: capture, from: file, to: updated, in: lease, at: savedVersion,
                           requiresReceipt: priorIssue?.publicationUncertain == true
                       ) {
                        setMetadataEmbeddingIssue(nil, for: capture.id, file: file.url, resolvesUncertainty: true)
                    }
                    if updated == file {
                        unchanged += 1
                    } else {
                        written += 1
                        setMetadataDraft(nil, for: capture.id)
                        draftStore.session(for: capture.id).revision = nil
                        ratingVersions.removeValue(forKey: capture.id)
                    }
                } catch {
                    let failure = error as? MetadataProjectionWriteFailure
                    let reason = failure?.underlyingError ?? error
                    let uncertain = failure?.publication == .uncertain
                    if reason is CancellationError, !uncertain { break }
                    publicationUncertain = uncertain
                    let detail = uncertain ? " Verify the file before writing again." : ""
                    let message = "\(file.url.lastPathComponent). \(reason.localizedDescription)\(detail)"
                    setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: uncertain),
                                              for: capture.id, file: file.url)
                    firstFailure = message
                    recordJobLog(jobID: progress.jobID, workflow: .embedMetadata, severity: .error,
                                 step: "Embed \(request.format.rawValue)", message: message, affectedPath: file.url.path)
                    break
                }
                if var current = metadataEmbeddingProgress {
                    current.processed += 1
                    current.verified = written + unchanged
                    metadataEmbeddingProgress = current
                }
            }
            if (written > 0 || firstFailure != nil), tab.lease === lease, tabs.contains(where: { $0 === tab }) {
                scan(tab)
                // A folder scan already in progress can schedule the current scan when it finishes.
                await tab.scanTask?.value
                await tab.scanTask?.value
            }
            let failed = firstFailure == nil ? 0 : 1
            let untouched = ids.count - written - unchanged - failed
            let stopped = untouched > 0
            let noun = request.format.rawValue + (written == 1 ? "" : "s")
            let failureText = publicationUncertain ? "couldn’t be verified" : "couldn’t be updated"
            let summary = "\(written) \(noun) updated, \(unchanged) unchanged, \(failed) \(failureText)."
                + (untouched > 0 ? " \(untouched) not attempted." : "")
            finishMetadataReviewAction(history, succeeded: firstFailure == nil && !stopped)
            let result = stopped ? "Embedding stopped. " + summary : summary
            let message = firstFailure.map { "\($0)\n\(result)" } ?? result
            showJobOutcome(JobStatus(id: progress.jobID, workflow: .embedMetadata,
                                     phase: failed > 0 ? .needsAttention : (stopped ? .stopped : .done),
                                     progress: .init(completed: written + unchanged, total: progress.total),
                                     destination: progress.destination, message: message))
        }
        focusedMetadataWrites[taskID] = task
        return task
    }

    private func embedSavedMetadata(
        from capture: PhotoCapture, in file: PhotoFile, tab: ReviewTab, lease: FolderLease,
        recordingChanges: MetadataChangeRecorder? = nil
    ) async throws -> PhotoFile {
        try await scheduleMetadataImageWrite(file, capture: capture, in: tab, lease: lease) { writer, staged in
            try await writer.embedSavedMetadata(to: file, capture: capture, recordingChanges: recordingChanges, willExchange: staged)
        }
    }

    private func scheduleMetadataImageWrite(
        _ file: PhotoFile, capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        operation: @escaping @Sendable (XMPStore, @escaping @Sendable (StagedMetadataEmbedding) -> Void) async throws -> PhotoFile
    ) async throws -> PhotoFile {
        let write = metadataImageWriteQueue.submit(priority: .batch) {
            try await self.performMetadataImageWrite(file, capture: capture, in: tab, lease: lease, operation: operation)
        }
        let id = write.id
        manualMetadataImageWriteID = id
        defer { manualMetadataImageWriteID = nil }
        return try await withTaskCancellationHandler {
            try await write.value()
        } onCancel: {
            Task { @MainActor in self.metadataImageWriteQueue.cancel(id) }
        }
    }

    private func retireVerifiedMetadataReceipts(
        for capture: PhotoCapture, from original: PhotoFile, to updated: PhotoFile,
        in lease: FolderLease, at version: XMPVersion, requiresReceipt: Bool
    ) async throws -> Bool {
        guard try await metadata.read(capture.sidecar).version == version else { return false }
        let journal = metadataEmbeddingJournal
        let receipts = try await journal.records(in: lease.url).filter {
            $0.captureID == capture.id && $0.remaining.contains { $0.image.url == original.url }
        }
        guard !receipts.isEmpty else { return !requiresReceipt }
        let result = try await Task.detached(priority: .utility) {
            var retainedUnverifiedReceipt = false
            var retired: [UUID] = []
            for var receipt in receipts {
                if receipt.imageOnly == true {
                    retainedUnverifiedReceipt = true
                    continue
                }
                guard let target = receipt.remaining.first(where: { $0.image.url == original.url }),
                      target.sidecarVersion == version || (receipt.uncertain.isEmpty
                          && receipt.expectedImages == capture.files.filter { $0.kind.isImage }) else {
                    retainedUnverifiedReceipt = true
                    continue
                }
                receipt.remaining.removeAll { $0.image.url == original.url }
                receipt.uncertain.remove(original.url)
                if let index = receipt.expectedImages.firstIndex(of: original) {
                    receipt.expectedImages[index] = updated
                }
                try journal.save(receipt)
                if receipt.remaining.isEmpty { retired.append(receipt.id) }
            }
            return (retainedUnverifiedReceipt, retired)
        }.value
        for id in result.1 {
            interruptedMetadataEmbeddings.removeValue(forKey: id)
            showMetadataJobOutcome(JobStatus(id: id, workflow: .saveMetadata, phase: .done,
                                             destination: updated.url.path, message: "Current saved metadata embedded and verified."))
        }
        return !result.0
    }

    private func performMetadataImageWrite(
        _ file: PhotoFile, capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        operation: @escaping @Sendable (XMPStore, @escaping @Sendable (StagedMetadataEmbedding) -> Void) async throws -> PhotoFile
    ) async throws -> PhotoFile {
        let sourceFiles = capture.files.filter { $0.kind.isImage && $0 != file }
        let refresh = MetadataEmbeddingRefresh()
        metadataEmbeddingRefresh = refresh
        defer {
            let deferredTabs = metadataEmbeddingRefresh?.deferredTabs ?? []
            metadataEmbeddingRefresh = nil
            for tab in tabs where deferredTabs.contains(tab.id) { scan(tab) }
        }
        let updated = try await operation(embeddingMetadataWriter) { [staged = refresh.staged] candidate in
            staged.withLock { $0 = candidate }
        }
        if updated == file {
            // A no-op can return before checking the image when there are no saved fields to embed.
            let isCurrent = await Task.detached(priority: .utility) {
                file.isCurrent() && sourceFiles.allSatisfy { $0.isCurrent() }
            }.value
            guard isCurrent else { throw XMPStoreError.sourceChanged }
        }
        if let staged = refresh.staged.withLock({ $0 }) {
            media.promoteCachedRenditions(from: staged, to: updated)
            if staged.representsExchange(from: file, to: updated) {
                retainArrangementAfterEmbedding(original: file, published: updated, capture: capture, in: tab, lease: lease)
                publishMetadataImageRevision(updated, replacing: file, for: capture.id)
            }
        }
        return updated
    }

    func commitCaptureMetadata(
        _ plan: CaptureMetadataWritePlan, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        superseding old: PendingMetadataEmbedding? = nil, writtenDraftValue: XMPMetadata? = nil,
        recordingChanges: MetadataChangeRecorder? = nil
    ) async throws -> (result: CaptureMetadataSidecarResult, pending: PendingMetadataEmbedding?) {
        let id = UUID()
        let folder = lease.url
        let images = capture.files.filter { $0.kind.isImage }
        let journal = metadataEmbeddingJournal
        let previousVersion = plan.expectedVersion
        let superseded = old.map { ($0.supersededReceipts ?? []).union([$0.id]) }
        switch plan.mode {
        case .verifyImageOnly:
            let verified = try await metadata.readVerifiedImageOnlySave(plan, capture: capture, original: capture)
            return (verified, nil)
        case .embedImages(let projections):
            let record = PendingMetadataEmbedding(id: id, folder: folder, captureID: capture.id,
                                                  previousSidecarVersion: previousVersion,
                                                  expectedImages: images, remaining: projections,
                                                  supersededReceipts: superseded, imageOnly: true,
                                                  editorialDraft: writtenDraftValue.map { .init(source: capture.primary, writtenValue: $0) })
            try await Task.detached(priority: .utility) { try journal.save(record) }.value
            let outcome = await embedAcceptedMetadata(record, for: capture, in: tab, lease: lease,
                                                      jobID: id, workflow: .saveMetadata, recordingChanges: recordingChanges)
            if let problem = outcome.problem {
                throw ImageOnlyMetadataWriteFailure(
                    problem: problem, publicationPossible: outcome.capture != capture
                        || metadataEmbeddingIssues[capture.id]?.values.contains(where: \.publicationUncertain) == true
                )
            }
            do {
                let verified = try await metadata.readVerifiedImageOnlySave(plan, capture: outcome.capture, original: capture)
                try await finishImageOnlyDraftReceipt(record, for: outcome.capture)
                return (verified, nil)
            } catch {
                throw ImageOnlyMetadataWriteFailure(problem: error.localizedDescription, publicationPossible: outcome.capture != capture)
            }
        case .sidecar:
            break
        }
        let pending: @Sendable ([CaptureMetadataProjection]) -> PendingMetadataEmbedding = { projections in
            PendingMetadataEmbedding(id: id, folder: folder, captureID: capture.id,
                                     previousSidecarVersion: previousVersion,
                                     expectedImages: images, remaining: projections,
                                     supersededReceipts: superseded)
        }
        do {
            let commit = try await metadata.applyCaptureSidecar(plan, recordingChanges: recordingChanges, beforeSidecarPublish: { projections in
                try journal.save(pending(projections))
            })
            if let sidecar = commit.sidecarFile, sidecar != commit.previousSidecar {
                let update: (PhotoCapture) -> PhotoCapture = {
                    $0.publishingSidecar(sidecar, replacing: commit.previousSidecar)
                }
                for tab in tabs { tab.publishMetadataCapture(capture.id, updating: update) }
                advanceHandoffMetadataCapture(capture.id, updating: update)
            }
            return (commit, commit.projections.isEmpty ? nil : pending(commit.projections))
        } catch {
            let failure = error as? XMPSidecarWriteFailure
            if failure?.publication == .notPublished {
                _ = await Task.detached(priority: .utility) { try? journal.discard(id) }.value
            } else if let intended = failure?.intendedVersion {
                interruptedSidecarWrites[capture.id] = InterruptedSidecarWrite(id: id, folder: folder, capture: capture,
                                                                              intendedVersion: intended, writtenDraftValue: writtenDraftValue)
                cancelMetadataAutosave(for: capture.id)
                marksStore.setError(InterruptedSidecarWrite.message, for: capture.id)
                reportMetadataSaveIssue(InterruptedSidecarWrite.message, at: capture.sidecar, jobID: id)
            }
            throw error
        }
    }

    func embedAcceptedMetadata(
        _ record: PendingMetadataEmbedding?, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        jobID: UUID, workflow: JobLogWorkflow, recordingChanges: MetadataChangeRecorder? = nil
    ) async -> MetadataProjectionOutcome {
        guard let record else { return MetadataProjectionOutcome(capture: capture, problem: nil) }
        let write = enqueueMetadataEmbedding(record, for: capture, in: tab, lease: lease,
                                             jobID: jobID, workflow: workflow, recordingChanges: recordingChanges)
        return await metadataEmbeddingResult(write, for: capture)
    }

    func enqueueMetadataEmbedding(
        _ record: PendingMetadataEmbedding, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        jobID: UUID, workflow: JobLogWorkflow, priority: MetadataImageWriteQueue.Priority = .interactive,
        recordingChanges: MetadataChangeRecorder? = nil
    ) -> MetadataImageWrite<MetadataProjectionOutcome> {
        metadataImageWriteQueue.submit(priority: priority) {
            await self.embedRecordedMetadata(record, for: capture, in: tab, lease: lease,
                                             jobID: jobID, workflow: workflow, recordingChanges: recordingChanges)
        }
    }

    func metadataEmbeddingResult(
        _ write: MetadataImageWrite<MetadataProjectionOutcome>, for capture: PhotoCapture
    ) async -> MetadataProjectionOutcome {
        do {
            return try await write.value()
        } catch {
            return MetadataProjectionOutcome(capture: capture, problem: error.localizedDescription)
        }
    }

    private func embedRecordedMetadata(
        _ original: PendingMetadataEmbedding, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        jobID: UUID, workflow: JobLogWorkflow, recordingChanges: MetadataChangeRecorder? = nil
    ) async -> MetadataProjectionOutcome {
        var current = capture
        var record = original
        record.lastFailure = nil
        var firstProblem: String?
        var usedSidecarFallback = false
        let imageOnly = record.imageOnly == true
        do {
            let journal = metadataEmbeddingJournal
            let superseded = original.supersededReceipts ?? []
            if !superseded.isEmpty {
                try await Task.detached(priority: .utility) {
                    for id in superseded { try journal.discard(id) }
                }.value
            }
        } catch {
            var message = "Could not retire a replaced embedding receipt. \(error.localizedDescription)"
            record.lastFailure = message
            let checkpoint = record
            let journal = metadataEmbeddingJournal
            do {
                try await Task.detached(priority: .utility) { try journal.save(checkpoint) }.value
            } catch {
                message += " Could not record this failure. \(error.localizedDescription)"
            }
            interruptedMetadataEmbeddings[record.id] = InterruptedMetadataEmbedding(record: record, canRetry: record.uncertain.isEmpty)
            for projection in record.remaining {
                setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: record.uncertain.contains(projection.image.url)),
                                          for: capture.id, file: projection.image.url)
            }
            return MetadataProjectionOutcome(capture: current, problem: message)
        }
        await prepareArrangementForEmbedding(in: tab, lease: lease)
        for projection in original.remaining {
            let file = projection.image
            let latest = current
            let intendedVersion = OSAllocatedUnfairLock(initialState: Optional<XMPVersion>.none)
            do {
                try Task.checkCancellation()
                guard !record.uncertain.contains(file.url),
                      metadataEmbeddingIssues[capture.id]?[file.url]?.publicationUncertain != true else {
                    record.uncertain.insert(file.url)
                    throw XMPStoreError.conflict
                }
                if !imageOnly, sidecarOnlyJPEGRevisions[file.url] == file.revision {
                    usedSidecarFallback = true
                } else {
                    let beforeExchange: (@Sendable (XMPVersion) throws -> Void)?
                    if imageOnly {
                        let previousRecord = record
                        let journal = metadataEmbeddingJournal
                        beforeExchange = { version in
                            var staged = previousRecord
                            staged.intendedImageVersions = [file.url: version]
                            try journal.save(staged)
                            intendedVersion.withLock { $0 = version }
                        }
                    } else {
                        beforeExchange = nil
                    }
                    let updated = try await performMetadataImageWrite(file, capture: latest, in: tab, lease: lease) { writer, staged in
                        try await writer.applyCaptureProjection(projection, capture: latest,
                                                                recordingChanges: recordingChanges, willExchange: staged,
                                                                recordIntendedImageVersion: beforeExchange)
                    }
                    current = latest.replacingFile(file, with: updated)
                    record.expectedImages = current.files.filter { $0.kind.isImage }
                }
                setMetadataEmbeddingIssue(nil, for: capture.id, file: file.url)
                record.remaining.removeAll { $0.image.url == file.url }
                record.intendedImageVersions = nil
            } catch {
                if let intended = intendedVersion.withLock({ $0 }) { record.intendedImageVersions = [file.url: intended] }
                let failure = error as? MetadataProjectionWriteFailure
                let reason = failure?.underlyingError ?? error
                let storeError = reason as? XMPStoreError
                if !imageOnly, failure?.publication != .uncertain, storeError?.usesMetadataSidecarFallback == true {
                    usedSidecarFallback = true
                    if storeError?.canCacheJPEGEmbeddingRejection == true { sidecarOnlyJPEGRevisions[file.url] = file.revision }
                    setMetadataEmbeddingIssue(nil, for: capture.id, file: file.url)
                    record.remaining.removeAll { $0.image.url == file.url }
                    let detail = storeError == .unsupportedJPEG
                        ? "Metadata saved in the XMP sidecar because this JPEG layout cannot be embedded safely."
                        : "\(reason.localizedDescription) Metadata saved in the XMP sidecar."
                    recordJobLog(jobID: jobID, workflow: workflow, step: "Saved in XMP", message: detail,
                                 affectedPath: file.url.path)
                } else {
                    if failure?.publication == .uncertain { record.uncertain.insert(file.url) }
                    let uncertain = record.uncertain.contains(file.url)
                    let phase = uncertain ? "Verify manually" : "Embedding failed"
                    let context = imageOnly ? "" : "XMP sidecar saved. "
                    let detail = "\(context)\(reason.localizedDescription)"
                    let message = "\(file.url.lastPathComponent). \(detail)"
                    record.lastFailure = detail
                    setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: uncertain),
                                              for: capture.id, file: file.url)
                    firstProblem = message
                    logMetadataProjectionIssue(message, file: file.url, jobID: jobID, workflow: workflow, step: phase)
                }
            }
            do {
                let journal = metadataEmbeddingJournal
                let checkpoint = record
                if record.editorialDraft == nil || !record.remaining.isEmpty {
                    try await Task.detached(priority: .utility) { try journal.save(checkpoint) }.value
                }
            } catch {
                let message = "Could not record the embedding result. \(error.localizedDescription)"
                record.uncertain.insert(file.url)
                setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: true), for: capture.id, file: file.url)
                firstProblem = message
                logMetadataProjectionIssue(message, file: file.url, jobID: jobID, workflow: workflow)
            }
            if firstProblem != nil { break }
        }
        if firstProblem != nil {
            interruptedMetadataEmbeddings[record.id] = InterruptedMetadataEmbedding(record: record, canRetry: record.uncertain.isEmpty)
            for target in record.remaining where metadataEmbeddingIssues[capture.id]?[target.image.url] == nil {
                let context = imageOnly ? "" : "XMP sidecar saved. "
                let message = "\(target.image.url.lastPathComponent). \(context)Embedding was not attempted."
                setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: false),
                                          for: capture.id, file: target.image.url)
            }
        } else {
            interruptedMetadataEmbeddings.removeValue(forKey: record.id)
        }
        return MetadataProjectionOutcome(capture: current, problem: firstProblem, usedSidecarFallback: usedSidecarFallback)
    }

    func metadataEmbeddingIssue(for capture: PhotoCapture, format: MetadataEmbeddingFormat) -> MetadataEmbeddingIssue? {
        guard let file = format.member(of: capture) else { return nil }
        return metadataEmbeddingIssues[capture.id]?[file.url]
    }

    private func setMetadataEmbeddingIssue(
        _ issue: MetadataEmbeddingIssue?, for id: String, file: URL, resolvesUncertainty: Bool = false
    ) {
        let previous = metadataEmbeddingIssues[id]?[file]
        guard previous != issue,
              previous?.publicationUncertain != true || issue?.publicationUncertain == true || resolvesUncertainty else { return }
        metadataEmbeddingIssues[id, default: [:]][file] = issue
        if metadataEmbeddingIssues[id]?.isEmpty == true { metadataEmbeddingIssues.removeValue(forKey: id) }
    }

    func recoverMetadataEmbeddings(in tab: ReviewTab) {
        guard !isQuitting, tab.canWrite, transferReservations != nil,
              !metadataRecoveryTabs.contains(tab.id), metadataRecoveryTasks[tab.id] == nil else { return }
        let lease = tab.lease
        let recovery = Task {
            defer { endMetadataRecovery(in: tab.id) }
            do {
                let inspection = try await metadataEmbeddingJournal.inspect(in: lease.url)
                guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                metadataRecoveryTabs.insert(tab.id)
                for problem in inspection.problems {
                    reportMetadataSaveIssue("Couldn’t read an embedding record. \(problem.message)", at: problem.file)
                }
                let records = inspection.records
                var byCapture = Dictionary(grouping: records, by: \.captureID)
                var verifiedReceipts = Set<UUID>()
                var resumableReceipts = Set<UUID>()
                for record in records {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                    guard let target = record.remaining.first, !marksStore.entry(for: record.captureID).isPending else { continue }
                    guard let capture = tab.byID[record.captureID] else {
                        if record.imageOnly == true {
                            reportInterruptedMetadataEmbedding(record, message: "Reconnect the original capture to check the interrupted write.",
                                                               canRetry: false)
                        }
                        continue
                    }
                    let version: XMPVersion
                    do {
                        version = try await metadata.read(target.sidecar).version
                    } catch {
                        reportInterruptedMetadataEmbedding(record, message: error.localizedDescription, canRetry: false)
                        continue
                    }
                    if record.imageOnly == true {
                        await recoverImageOnlyEmbedding(record, capture: capture, sidecarVersion: version)
                        continue
                    }
                    let images = capture.files.filter { $0.kind.isImage }
                    if record.uncertain.isEmpty, record.expectedImages == images,
                       target.sidecar == capture.sidecar, version != target.sidecarVersion,
                       var latest = byCapture[record.captureID]?.first(where: { candidate in
                           candidate.imageOnly != true && candidate.uncertain.isEmpty
                               && candidate.expectedImages == images && !candidate.remaining.isEmpty
                               && candidate.remaining.allSatisfy {
                                   $0.sidecar == capture.sidecar && $0.sidecarVersion == version && images.contains($0.image)
                               }
                               && record.remaining.allSatisfy { earlier in
                                   earlier.sidecar == capture.sidecar && candidate.remaining.contains {
                                       $0.image == earlier.image && $0.recipe.supersedes(earlier.recipe)
                                   }
                               }
                       }) {
                        // Independent saves can leave older receipts without a supersession link.
                        // Unchanged originals and a receipt for the current sidecar prove that the
                        // older intent can yield to that save. Persist the link before hiding it,
                        // so retry retires the obsolete receipt without replaying its old metadata.
                        latest.supersededReceipts = (latest.supersededReceipts ?? []).union([record.id])
                        let checkpoint = latest
                        let journal = metadataEmbeddingJournal
                        try await Task.detached(priority: .utility) { try journal.save(checkpoint) }.value
                        byCapture[record.captureID] = byCapture[record.captureID]?.map {
                            $0.id == latest.id ? latest : $0
                        }
                        continue
                    }
                    if record.uncertain.isEmpty,
                       byCapture[record.captureID]?.contains(where: {
                           $0.remaining.first?.sidecarVersion == version && $0.supersededReceipts?.contains(record.id) == true
                       }) == true { continue }
                    if record.uncertain.isEmpty, version != target.sidecarVersion,
                       version == record.previousSidecarVersion {
                        // The receipt was created before the sidecar publication, which did not finish.
                        continue
                    }
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease,
                          !marksStore.entry(for: record.captureID).isPending, !isQuitting else { continue }
                    let canRetry = record.uncertain.isEmpty && version == target.sidecarVersion
                        && images == record.expectedImages
                    let requiresVerification = byCapture[record.captureID]?.contains {
                        !$0.uncertain.isEmpty || $0.expectedImages != images
                    } == true
                    var verificationProblem: String?
                    if canRetry, !requiresVerification {
                        var applied = true
                        do {
                            for projection in record.remaining where applied {
                                applied = try await metadata.isCaptureProjectionApplied(projection, capture: capture)
                            }
                        } catch {
                            applied = false
                            // The normal writer can finish these saves using its sidecar fallback.
                            // Other read failures need their actual reason shown before another write.
                            if (error as? XMPStoreError)?.usesMetadataSidecarFallback != true {
                                verificationProblem = error.localizedDescription
                            }
                        }
                        if applied {
                            verifiedReceipts.insert(record.id)
                            continue
                        }
                        if record.lastFailure == nil, verificationProblem == nil, inspection.problems.isEmpty {
                            resumableReceipts.insert(record.id)
                            continue
                        }
                    }
                    let message: String
                    if requiresVerification {
                        let instruction = record.uncertain.isEmpty && images != record.expectedImages
                            ? "The image files changed since this save. Verify them before writing again."
                            : "A previous image write could not be verified. Check the sidecar and image before writing again."
                        message = record.lastFailure.map { "\($0) \(instruction)" } ?? instruction
                    } else if canRetry {
                        message = record.lastFailure ?? verificationProblem.map { "XMP sidecar saved. Could not verify embedded metadata. \($0)" }
                            ?? "XMP sidecar saved. Embedding is pending. Retry embedding to finish the save."
                    } else {
                        message = "The XMP sidecar changed after this save. Use Metadata → Embed Saved Metadata to write the current saved values."
                    }
                    reportInterruptedMetadataEmbedding(
                        record, message: message, canRetry: canRetry && !requiresVerification,
                        publicationUncertain: requiresVerification
                    )
                }
                for id in verifiedReceipts {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting,
                          let record = byCapture.values.joined().first(where: { $0.id == id }) else { continue }
                    // Finish after inspection so links discovered later in the pass are
                    // retired with the verified receipt, regardless of directory order.
                    let completed = (record.supersededReceipts ?? []).union([id])
                    let journal = metadataEmbeddingJournal
                    try await Task.detached(priority: .utility) {
                        for receipt in completed { try journal.discard(receipt) }
                    }.value
                    for receipt in completed {
                        interruptedMetadataEmbeddings.removeValue(forKey: receipt)
                        showMetadataJobOutcome(JobStatus(id: receipt, workflow: .saveMetadata, phase: .done,
                                                         destination: record.remaining.first?.image.url.path,
                                                         message: "Saved metadata was already embedded and has been verified."))
                    }
                    for projection in record.remaining {
                        setMetadataEmbeddingIssue(nil, for: record.captureID, file: projection.image.url)
                    }
                }
                // Finish inspection before changing images: another record for the same capture
                // may establish uncertainty or supersession later in the directory listing.
                for id in resumableReceipts {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                    await resumeRecoveredMetadataEmbedding(id, in: tab, lease: lease)
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: lease.url)
            }
        }
        beginMetadataRecovery(recovery, in: tab.id)
    }

    private func resumeRecoveredMetadataEmbedding(_ jobID: UUID, in tab: ReviewTab, lease: FolderLease) async {
        do {
            guard let record = try await metadataEmbeddingJournal.record(jobID, in: lease.url),
                  record.lastFailure == nil, record.imageOnly != true, record.uncertain.isEmpty,
                  let target = record.remaining.first, let capture = tab.byID[record.captureID],
                  tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting,
                  tab.canWrite, tab.canReviewPhotos, !capture.hasAmbiguousCompanions,
                  transferBlock(for: capture) == nil, sidecarWriteProblem(for: capture) == nil,
                  marksStore.beginWrite(capture.id).inserted else { return }
            let id = capture.id
            metadataWriteGeneration[id, default: 0] += 1
            beginReviewMetadataWrite()
            defer {
                finishFocusedMetadataWrite(id, in: tab)
                endReviewMetadataWrite()
                withExtendedLifetime(lease) {}
            }
            let siblings = try await metadataEmbeddingJournal.records(in: lease.url).filter { $0.captureID == id }
            guard siblings.contains(where: { $0.id == jobID }) else { return }
            let related = (record.supersededReceipts ?? []).union([jobID])
            guard siblings.allSatisfy({ related.contains($0.id) }) else {
                reportInterruptedMetadataEmbedding(record, message: "XMP sidecar saved. Review the other pending saves before retrying embedding.",
                                                   canRetry: true)
                return
            }
            let version = try await metadata.read(target.sidecar).version
            let images = capture.files.filter { $0.kind.isImage }
            guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting,
                  tab.byID[id] == capture, tab.canWrite, tab.canReviewPhotos,
                  transferBlock(for: capture) == nil, sidecarWriteProblem(for: capture) == nil,
                  images == record.expectedImages,
                  record.remaining.allSatisfy({ $0.sidecar == capture.sidecar && $0.sidecarVersion == version && images.contains($0.image) }),
                  siblings.allSatisfy({ $0.uncertain.isEmpty && $0.expectedImages == images }) else {
                reportInterruptedMetadataEmbedding(record, message: "The sidecar or image files changed. Verify them before writing again.",
                                                   canRetry: false)
                return
            }
            recordJobLog(jobID: jobID, workflow: .saveMetadata, step: "Resuming embedding",
                         message: "Finishing the interrupted save using the unchanged sidecar and images.",
                         affectedPath: target.image.url.path)
            let outcome = await embedAcceptedMetadata(record, for: capture, in: tab, lease: lease,
                                                      jobID: jobID, workflow: .saveMetadata)
            if let problem = outcome.problem {
                cancelMetadataAutosave(for: id)
                reportMetadataSaveIssue(problem, at: target.image.url, jobID: jobID)
            } else {
                let message = outcome.usedSidecarFallback
                    ? "Metadata saved in the XMP sidecar. This image cannot be embedded safely."
                    : "Interrupted metadata save completed and verified."
                for receipt in (record.supersededReceipts ?? []).union([jobID]) {
                    interruptedMetadataEmbeddings.removeValue(forKey: receipt)
                    showMetadataJobOutcome(JobStatus(id: receipt, workflow: .saveMetadata, phase: .done,
                                                     destination: target.image.url.path, message: message))
                }
            }
        } catch {
            reportMetadataSaveIssue("Could not resume the interrupted metadata save. \(error.localizedDescription)",
                                    at: lease.url, jobID: jobID)
        }
    }

    private func recoverImageOnlyEmbedding(
        _ original: PendingMetadataEmbedding, capture: PhotoCapture, sidecarVersion: XMPVersion
    ) async {
        var record = original
        let images = capture.files.filter { $0.kind.isImage }
        do {
            guard sidecarVersion == record.previousSidecarVersion, images.count == record.expectedImages.count else {
                throw XMPStoreError.sourceChanged
            }
            for (index, previous) in record.expectedImages.enumerated() {
                guard let file = images.first(where: { $0.url == previous.url }) else { throw XMPStoreError.sourceChanged }
                if file == previous {
                    record.uncertain.remove(file.url)
                    continue
                }
                guard let expected = record.intendedImageVersions?[file.url],
                      let projection = record.remaining.first(where: { $0.image == previous }) else {
                    throw XMPStoreError.sourceChanged
                }
                try await metadata.verifyInterruptedImageProjection(projection, published: file, expected: expected, in: capture)
                record.expectedImages[index] = file
                record.remaining.removeAll { $0.image.url == file.url }
                record.uncertain.remove(file.url)
            }
            guard record.uncertain.isEmpty, try await metadata.read(capture.sidecar).version == sidecarVersion else {
                throw XMPStoreError.conflict
            }
            record.intendedImageVersions = nil
            let journal = metadataEmbeddingJournal
            let checkpoint = record
            if record.remaining.isEmpty { try await finishImageOnlyDraftReceipt(record, for: capture) }
            try await Task.detached(priority: .utility) { try journal.save(checkpoint) }.value
            if record.remaining.isEmpty {
                interruptedMetadataEmbeddings.removeValue(forKey: record.id)
                for target in original.remaining {
                    setMetadataEmbeddingIssue(nil, for: capture.id, file: target.image.url, resolvesUncertainty: true)
                }
                showMetadataJobOutcome(JobStatus(id: record.id, workflow: .saveMetadata, phase: .done,
                                                 destination: capture.primary.url.path, message: "Embedded metadata verified."))
            } else {
                reportInterruptedMetadataEmbedding(record, message: "Embedding stopped before all files were verified. Retry the remaining files.",
                                                   canRetry: true)
            }
        } catch {
            reportInterruptedMetadataEmbedding(original, message: "The interrupted image write could not be verified. \(error.localizedDescription)",
                                               canRetry: false)
        }
    }

    private func finishImageOnlyDraftReceipt(_ record: PendingMetadataEmbedding, for capture: PhotoCapture) async throws {
        guard let editorial = record.editorialDraft else { return }
        let id = capture.id
        if let draft = draftStore.session(for: id).draft, draft.isDirty, draft.source == editorial.source || draft.source == capture.primary {
            let review = try await metadata.readReviewMetadata(for: capture)
            guard review.snapshot.version == record.previousSidecarVersion, review.sidecarWriteError == nil else {
                throw XMPStoreError.conflict
            }
            restoreVerifiedImageOnlyDraft(editorial, for: capture, review: review)
        }
        if let checkpoint = flushMetadataDrafts(), !(await checkpoint.value) {
            throw CocoaError(.fileWriteUnknown)
        }
        let journal = metadataEmbeddingJournal
        try await Task.detached(priority: .utility) { try journal.discard(record.id) }.value
    }

    func canRetryMetadataEmbedding(_ jobID: UUID) -> Bool {
        retrySource(forMetadataEmbedding: jobID) != nil
    }

    private func retrySource(forMetadataEmbedding jobID: UUID) -> (ReviewTab, PhotoCapture)? {
        guard !isQuitting, let interrupted = interruptedMetadataEmbeddings[jobID], interrupted.canRetry else { return nil }
        let record = interrupted.record
        guard !marksStore.entry(for: record.captureID).isPending,
              record.imageOnly == true || draftStore.session(for: record.captureID).draft?.isDirty != true,
              editorialPastes[record.captureID] == nil else { return nil }
        for tab in tabs where tab.lease.url.standardizedFileURL == record.folder.standardizedFileURL {
            if let capture = tab.byID[record.captureID],
               !tab.isLoading, canWriteMetadata(for: capture, in: tab, recoveringImageOnlyWrite: record.imageOnly == true),
               !selectionMetadataWriteInProgress(for: capture),
               record.imageOnly == true || selectionHandoffBlock(for: capture) == nil {
                return (tab, capture)
            }
        }
        return nil
    }

    @discardableResult
    func retryMetadataEmbedding(_ jobID: UUID) -> Task<Void, Never>? {
        guard let (tab, capture) = retrySource(forMetadataEmbedding: jobID) else { return nil }
        let id = capture.id
        let lease = tab.lease
        marksStore.beginWrite(id)
        metadataWriteGeneration[id, default: 0] += 1
        beginReviewMetadataWrite()
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                focusedMetadataWrites.removeValue(forKey: id)
                finishFocusedMetadataWrite(id, in: tab)
                endReviewMetadataWrite()
            }
            do {
                guard let record = try await metadataEmbeddingJournal.record(jobID, in: lease.url),
                      let target = record.remaining.first else {
                    interruptedMetadataEmbeddings.removeValue(forKey: jobID)
                    reportMetadataSaveIssue("The embedding record is no longer available.", at: capture.sidecar, jobID: jobID)
                    return
                }
                let version = try await metadata.read(target.sidecar).version
                guard tab.lease === lease, tabs.contains(where: { $0 === tab }),
                      canWriteMetadata(for: capture, in: tab, recoveringImageOnlyWrite: record.imageOnly == true),
                      tab.byID[id] == capture else {
                    reportMetadataSaveIssue("Reconnect or refresh the original folder and try again.", at: target.image.url, jobID: jobID)
                    return
                }
                guard record.uncertain.isEmpty, record.captureID == capture.id, target.sidecar == capture.sidecar,
                      version == target.sidecarVersion,
                      capture.files.filter({ $0.kind.isImage }) == record.expectedImages else {
                    reportInterruptedMetadataEmbedding(
                        record, message: "The sidecar or image files changed. Verify them before writing again.", canRetry: false
                    )
                    return
                }
                let outcome = await embedAcceptedMetadata(record, for: capture, in: tab, lease: lease,
                                                          jobID: jobID, workflow: .saveMetadata)
                if let problem = outcome.problem {
                    reportMetadataSaveIssue(problem, at: target.image.url, jobID: jobID)
                } else {
                    if record.imageOnly == true {
                        try await finishImageOnlyDraftReceipt(record, for: outcome.capture)
                        marksStore.removeError(for: id)
                        refreshMetadataAfterImageOnlyRecovery(outcome.capture, review: try await metadata.readReviewMetadata(for: outcome.capture))
                    }
                    let message = outcome.usedSidecarFallback
                        ? "The XMP sidecar is saved. This JPEG layout cannot be embedded safely."
                        : "Embedding verified."
                    showMetadataJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .done,
                                                     destination: target.image.url.path, message: message))
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar, jobID: jobID)
            }
        }
        focusedMetadataWrites[id] = task
        return task
    }

    func reportInterruptedMetadataEmbedding(
        _ record: PendingMetadataEmbedding, message: String, canRetry: Bool,
        publicationUncertain: Bool? = nil
    ) {
        let uncertain = publicationUncertain ?? !canRetry
        interruptedMetadataEmbeddings[record.id] = InterruptedMetadataEmbedding(
            record: record, canRetry: canRetry, canEmbedSavedMetadata: !canRetry && !uncertain
        )
        for projection in record.remaining {
            setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: uncertain),
                                      for: record.captureID, file: projection.image.url)
        }
        if let target = record.remaining.first {
            reportMetadataSaveIssue("\(target.image.url.lastPathComponent). \(message)", at: target.image.url, jobID: record.id)
        }
    }

    func reportMetadataSaveIssue(_ message: String, at file: URL, jobID: UUID = UUID()) {
        showMetadataJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .needsAttention,
                                         destination: file.path, message: message))
    }

    func logUnsupportedMetadataTargets(
        for capture: PhotoCapture, policy: MetadataWritePolicy, jobID: UUID, workflow: JobLogWorkflow
    ) {
        guard policy.writesSidecar, policy.embedsRAW, capture.primary.kind == .raw,
              MetadataEmbeddingFormat(image: capture.primary) == nil else { return }
        recordJobLog(jobID: jobID, workflow: workflow, severity: .warning, step: "Embedding skipped",
                     message: "This RAW format uses the XMP sidecar.", affectedPath: capture.primary.url.path)
    }

    private func logMetadataProjectionIssue(
        _ message: String, file: URL, jobID: UUID, workflow: JobLogWorkflow, step: String = "Embedding failed"
    ) {
        recordJobLog(jobID: jobID, workflow: workflow, severity: .error, step: step,
                     message: message, affectedPath: file.path)
    }

    func retainingStagedMetadataFile(in captures: [PhotoCapture], for tab: ReviewTab) -> [PhotoCapture]? {
        guard let staged = metadataEmbeddingRefresh?.staged.withLock({ $0 }) else { return nil }
        for index in captures.indices {
            let capture = captures[index]
            guard let previous = tab.byID[capture.id],
                  let prior = staged.retainingOriginal(in: capture, from: previous) else { continue }
            // Keep the last published member visible while all other changes enter the review normally.
            metadataEmbeddingRefresh?.deferredTabs.insert(tab.id)
            var visible = captures
            visible[index] = prior
            return visible
        }
        return nil
    }

    func cancelMetadataEmbedding(for tab: ReviewTab) {
        if let progress = metadataEmbeddingProgress, progress.tabID == tab.id {
            focusedMetadataWrites[progress.taskID]?.cancel()
            if let id = manualMetadataImageWriteID { metadataImageWriteQueue.cancel(id) }
        }
        if metadataEmbeddingRequest?.tabID == tab.id { metadataEmbeddingRequest = nil }
    }

    func stopMetadataEmbedding(jobID: UUID) {
        guard let progress = metadataEmbeddingProgress, progress.jobID == jobID, progress.jobStatus.canStop else { return }
        metadataEmbeddingProgress?.stopRequested = true
        recordJobLog(jobID: jobID, workflow: .embedMetadata, step: "Stop requested",
                     message: "Will stop after the current file is verified.", affectedPath: progress.destination)
    }

    private func canEmbedMetadata(for capture: PhotoCapture, in tab: ReviewTab) -> Bool {
        canWriteMetadata(for: capture, in: tab) && !marksStore.entry(for: capture.id).isPending
            && draftStore.session(for: capture.id).draft?.isDirty != true && editorialPastes[capture.id] == nil
            && selectionHandoffBlock(for: capture) == nil
            && metadataEmbeddingIssues[capture.id]?.values.contains(where: \.publicationUncertain) != true
    }
}
