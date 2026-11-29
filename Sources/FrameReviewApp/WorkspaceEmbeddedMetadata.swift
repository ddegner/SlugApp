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
}

struct MetadataProjectionOutcome: Sendable {
    let capture: PhotoCapture
    let problem: String?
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
        metadataPending.formUnion(ids)
        for id in ids { metadataWriteGeneration[id, default: 0] += 1 }
        metadataEmbeddingProgress = progress
        startMetadataJobProgress(progress.jobID)
        recordJobLog(jobID: progress.jobID, workflow: .embedMetadata, step: "Started",
                     message: "Embedding saved metadata in \(progress.total) \(request.format.rawValue) files.",
                     affectedPath: progress.destination)
        metadataEmbeddingRequest = nil
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataEmbeddingProgress = nil
                stopMetadataJobProgress(progress.jobID)
                focusedMetadataWrites.removeValue(forKey: taskID)
                metadataPending.subtract(ids)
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
                    let savedVersion = priorIssue == nil ? nil : try await metadata.read(capture.sidecar).version
                    let updated = try await embedSavedMetadata(from: capture, in: file, tab: tab, lease: lease)
                    if let priorIssue, let savedVersion,
                       try await retireVerifiedMetadataReceipts(
                           for: capture, from: file, to: updated, in: lease, at: savedVersion,
                           requiresReceipt: priorIssue.publicationUncertain
                       ) {
                        setMetadataEmbeddingIssue(nil, for: capture.id, file: file.url, resolvesUncertainty: true)
                    }
                    if updated == file {
                        unchanged += 1
                    } else {
                        written += 1
                        setMetadataDraft(nil, for: capture.id)
                        draftVersions.removeValue(forKey: capture.id)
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
        from capture: PhotoCapture, in file: PhotoFile, tab: ReviewTab, lease: FolderLease
    ) async throws -> PhotoFile {
        try await scheduleMetadataImageWrite(file, capture: capture, in: tab, lease: lease) { writer, staged in
            try await writer.embedSavedMetadata(to: file, capture: capture, willExchange: staged)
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
                guard let target = receipt.remaining.first(where: { $0.image.url == original.url }),
                      target.sidecarVersion == version else {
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
            dismissJobOutcome(id)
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
        _ plan: CaptureMetadataWritePlan, for capture: PhotoCapture, lease: FolderLease,
        superseding old: PendingMetadataEmbedding? = nil, writtenDraftValue: XMPMetadata? = nil
    ) async throws -> (result: CaptureMetadataSidecarResult, pending: PendingMetadataEmbedding?) {
        let id = UUID()
        let folder = lease.url
        let images = capture.files.filter { $0.kind.isImage }
        let journal = metadataEmbeddingJournal
        let previousVersion = plan.expectedVersion
        let superseded = old.map { ($0.supersededReceipts ?? []).union([$0.id]) }
        let pending: @Sendable ([CaptureMetadataProjection]) -> PendingMetadataEmbedding = { projections in
            PendingMetadataEmbedding(id: id, folder: folder, captureID: capture.id,
                                     previousSidecarVersion: previousVersion,
                                     expectedImages: images, remaining: projections,
                                     supersededReceipts: superseded)
        }
        do {
            let commit = try await metadata.applyCaptureSidecar(plan, beforeSidecarPublish: { projections in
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
                metadataErrors[capture.id] = InterruptedSidecarWrite.message
                reportMetadataSaveIssue(InterruptedSidecarWrite.message, at: capture.sidecar, jobID: id)
            }
            throw error
        }
    }

    func embedAcceptedMetadata(
        _ record: PendingMetadataEmbedding?, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        jobID: UUID, workflow: JobLogWorkflow
    ) async -> MetadataProjectionOutcome {
        guard let record else { return MetadataProjectionOutcome(capture: capture, problem: nil) }
        let write = enqueueMetadataEmbedding(record, for: capture, in: tab, lease: lease,
                                             jobID: jobID, workflow: workflow)
        return await metadataEmbeddingResult(write, for: capture)
    }

    func enqueueMetadataEmbedding(
        _ record: PendingMetadataEmbedding, for capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease,
        jobID: UUID, workflow: JobLogWorkflow, priority: MetadataImageWriteQueue.Priority = .interactive
    ) -> MetadataImageWrite<MetadataProjectionOutcome> {
        metadataImageWriteQueue.submit(priority: priority) {
            await self.embedRecordedMetadata(record, for: capture, in: tab, lease: lease,
                                             jobID: jobID, workflow: workflow)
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
        jobID: UUID, workflow: JobLogWorkflow
    ) async -> MetadataProjectionOutcome {
        var current = capture
        var record = original
        var firstProblem: String?
        do {
            let journal = metadataEmbeddingJournal
            let superseded = original.supersededReceipts ?? []
            if !superseded.isEmpty {
                try await Task.detached(priority: .utility) {
                    for id in superseded { try journal.discard(id) }
                }.value
            }
        } catch {
            let message = "Could not retire a replaced embedding receipt. \(error.localizedDescription)"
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
            do {
                try Task.checkCancellation()
                guard !record.uncertain.contains(file.url),
                      metadataEmbeddingIssues[capture.id]?[file.url]?.publicationUncertain != true else {
                    record.uncertain.insert(file.url)
                    throw XMPStoreError.conflict
                }
                let updated = try await performMetadataImageWrite(file, capture: latest, in: tab, lease: lease) { writer, staged in
                    try await writer.applyCaptureProjection(projection, capture: latest, willExchange: staged)
                }
                current = latest.replacingFile(file, with: updated)
                setMetadataEmbeddingIssue(nil, for: capture.id, file: file.url)
                record.remaining.removeAll { $0.image.url == file.url }
                record.expectedImages = current.files.filter { $0.kind.isImage }
            } catch {
                let failure = error as? MetadataProjectionWriteFailure
                let reason = failure?.underlyingError ?? error
                if failure?.publication == .uncertain { record.uncertain.insert(file.url) }
                let uncertain = record.uncertain.contains(file.url)
                let phase = uncertain ? "Verify manually" : "Embedding failed"
                let message = "\(file.url.lastPathComponent). XMP sidecar saved. \(reason.localizedDescription)"
                setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: uncertain),
                                          for: capture.id, file: file.url)
                firstProblem = message
                logMetadataProjectionIssue(message, file: file.url, jobID: jobID, workflow: workflow, step: phase)
            }
            do {
                let journal = metadataEmbeddingJournal
                let checkpoint = record
                try await Task.detached(priority: .utility) { try journal.save(checkpoint) }.value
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
                let message = "\(target.image.url.lastPathComponent). XMP sidecar saved. Embedding was not attempted."
                setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: false),
                                          for: capture.id, file: target.image.url)
            }
        } else {
            interruptedMetadataEmbeddings.removeValue(forKey: record.id)
        }
        return MetadataProjectionOutcome(capture: current, problem: firstProblem)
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
        metadataRecoveryTasks[tab.id] = Task {
            defer { metadataRecoveryTasks.removeValue(forKey: tab.id) }
            do {
                let inspection = try await metadataEmbeddingJournal.inspect(in: lease.url)
                guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                metadataRecoveryTabs.insert(tab.id)
                for problem in inspection.problems {
                    reportMetadataSaveIssue("Couldn’t read an embedding record. \(problem.message)", at: problem.file)
                }
                let records = inspection.records
                let byCapture = Dictionary(grouping: records, by: \.captureID)
                for record in records {
                    guard tabs.contains(where: { $0 === tab }), tab.lease === lease, !isQuitting else { return }
                    guard let target = record.remaining.first, let capture = tab.byID[record.captureID],
                          !metadataPending.contains(record.captureID) else { continue }
                    let version: XMPVersion
                    do {
                        version = try await metadata.read(target.sidecar).version
                    } catch {
                        reportInterruptedMetadataEmbedding(record, message: error.localizedDescription, canRetry: false)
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
                          !metadataPending.contains(record.captureID), !isQuitting else { continue }
                    let canRetry = record.uncertain.isEmpty && version == target.sidecarVersion
                        && capture.files.filter { $0.kind.isImage } == record.expectedImages
                    reportInterruptedMetadataEmbedding(
                        record, message: canRetry
                            ? "XMP sidecar saved. Embedding stopped before all files were verified."
                            : "Embedding was interrupted. Verify the sidecar and image files before writing again.",
                        canRetry: canRetry
                    )
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: lease.url)
            }
        }
    }

    func canRetryMetadataEmbedding(_ jobID: UUID) -> Bool {
        retrySource(forMetadataEmbedding: jobID) != nil
    }

    private func retrySource(forMetadataEmbedding jobID: UUID) -> (ReviewTab, PhotoCapture)? {
        guard !isQuitting, let interrupted = interruptedMetadataEmbeddings[jobID], interrupted.canRetry else { return nil }
        let record = interrupted.record
        guard !metadataPending.contains(record.captureID), drafts[record.captureID]?.isDirty != true,
              editorialPastes[record.captureID] == nil else { return nil }
        for tab in tabs where tab.lease.url.standardizedFileURL == record.folder.standardizedFileURL {
            if let capture = tab.byID[record.captureID], !tab.isLoading, canWriteMetadata(for: capture, in: tab),
               selectionHandoffBlock(for: capture) == nil {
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
        metadataPending.insert(id)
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
                guard tab.lease === lease, tabs.contains(where: { $0 === tab }), canWriteMetadata(for: capture, in: tab),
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
                    showMetadataJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .done,
                                                     destination: target.image.url.path, message: "Embedding verified."))
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar, jobID: jobID)
            }
        }
        focusedMetadataWrites[id] = task
        return task
    }

    func reportInterruptedMetadataEmbedding(
        _ record: PendingMetadataEmbedding, message: String, canRetry: Bool
    ) {
        interruptedMetadataEmbeddings[record.id] = InterruptedMetadataEmbedding(record: record, canRetry: canRetry)
        for projection in record.remaining {
            setMetadataEmbeddingIssue(.init(message: message, publicationUncertain: !canRetry),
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
        guard policy.embedsRAW, capture.primary.kind == .raw,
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
        canWriteMetadata(for: capture, in: tab) && !metadataPending.contains(capture.id)
            && drafts[capture.id]?.isDirty != true && editorialPastes[capture.id] == nil
            && selectionHandoffBlock(for: capture) == nil
            && metadataEmbeddingIssues[capture.id]?.values.contains(where: \.publicationUncertain) != true
    }
}
